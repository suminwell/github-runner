param([ValidateSet('status','start','stop','restart','logs','config','runner','uninstall','help','install-command','library')][string]$Command = 'help')
$CommandOptions = @($args)
. (Join-Path $PSScriptRoot 'service.ps1') -Mode Library -Root (Split-Path $PSScriptRoot -Parent)
function Show-Usage {
    @'
ghr status: 获取runner状态
ghr start: 启动runner
ghr stop: 停止runner
ghr restart: 重启runner
ghr logs [-f]: 查询日志，-f是跟踪最新日志
ghr config [--data-dir]: 显示jobs、runners和logs的父目录
ghr config --data-dir <PATH>: 设置jobs、runners和logs的父目录，路径必须是已存在的空目录，重启后生效
ghr runner: 显示每个组织的runner个数及本机上限（CPU核数的一半）
ghr runner -a|--add: 每个组织增加一个runner，无需重启，超过上限时报错
ghr runner -s|--sub: 每个组织减少一个runner，最少保留1个，多出的runner空闲后移除
ghr uninstall: 卸载runner
'@
}
function Assert-Administrator {
    $principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw 'Use an Administrator PowerShell window.' }
}
function Protect-AdminFile([string]$Path) {
    # Administrator commands trust settings.json; LocalService (job identity) may only read it.
    $item = Get-Item -LiteralPath $Path
    $acl = $item.GetAccessControl('Access')
    $acl.SetAccessRuleProtection($true, $true)
    $item.SetAccessControl($acl)
    $acl = $item.GetAccessControl('Access')
    $service = New-Object Security.Principal.SecurityIdentifier('S-1-5-19')
    $acl.PurgeAccessRules($service)
    $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($service, 'ReadAndExecute', 'Allow')))
    $item.SetAccessControl($acl)
}
function Get-CommandText {
    return "@echo off`r`nsetlocal`r`nset LOCAL_RUNNER_ROOT=`r`n`"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe`" -NoProfile -ExecutionPolicy Bypass -File `"%~dp0ghr.ps1`" %* & exit /b`r`n"
}
function Install-Command {
    $bin = Join-Path $script:Root 'bin'
    New-Item -ItemType Directory -Path $bin -Force | Out-Null
    $launcher = Join-Path $bin 'ghr.cmd'
    if ((Test-Path $launcher) -and (Get-Content -Raw -LiteralPath $launcher) -cne (Get-CommandText)) { throw 'Another command owns ghr.cmd.' }
    Write-AtomicText $launcher (Get-CommandText)
    $userPath = [Environment]::GetEnvironmentVariable('Path','User')
    $present = @($userPath -split ';' | Where-Object { [Environment]::ExpandEnvironmentVariables($_).TrimEnd('\') -eq $bin.TrimEnd('\') }).Count -gt 0
    $added = $script:Settings.command_path_added -eq $true
    if (-not $present) {
        [Environment]::SetEnvironmentVariable('Path', ($bin + ';' + $userPath).TrimEnd(';'), 'User')
        $added = $true
    }
    if (-not @($env:Path -split ';' | Where-Object { $_.TrimEnd('\') -eq $bin.TrimEnd('\') }).Count) { $env:Path = "$bin;$env:Path" }
    $script:Settings | Add-Member -NotePropertyName command_path_added -NotePropertyValue $added -Force
    Write-Json (Join-Path $script:Root 'conf\settings.json') $script:Settings
    Protect-AdminFile (Join-Path $script:Root 'conf\settings.json')
}
# Progress for commands that can take a while (start, stop, restart, uninstall).
function Write-Step([string]$Message) { Write-Host "==> $Message" }
function Get-OwnedTask {
    $task = Get-ScheduledTask -TaskName "LocalGitHubRunner-$($script:Settings.arch)" -ErrorAction SilentlyContinue
    if ($task -and (@($task.Actions).Count -ne 1 -or @($task.Actions)[0].Arguments.IndexOf(('"' + (Join-Path $script:Root 'bin\service.ps1') + '"'), [StringComparison]::OrdinalIgnoreCase) -lt 0)) { throw 'Another installation owns this task name.' }
    return $task
}
function Stop-Installation {
    Assert-Administrator
    $task = Get-OwnedTask
    if ($task) {
        Write-Step "Stopping scheduled task $($task.TaskName)"
        Disable-ScheduledTask -TaskName $task.TaskName | Out-Null
        Stop-ScheduledTask -TaskName $task.TaskName
    }
    Write-AtomicText (Join-Path $script:Root 'conf\stopped') 'stopped'
    Write-Step 'Stopping the manager and runner processes'
    Stop-Record (Join-Path $script:Root 'conf\manager.json')
    Stop-StateProcesses (Join-Path $script:Root 'conf')
    Write-Host 'Runner stopped; automatic startup disabled. Run ghr start to resume.'
}
function Start-Installation {
    Assert-Administrator
    if ($null -ne (Get-RecordedProcess (Join-Path $script:Root 'conf\manager.json'))) { Write-Host 'Runner already running. Use ghr restart to apply configuration.'; return }
    $task = Get-OwnedTask
    if (-not $task) { throw 'Scheduled task missing; re-run the installer.' }
    Remove-Item (Join-Path $script:Root 'conf\stopped') -Force -ErrorAction SilentlyContinue
    Write-Step "Starting scheduled task $($task.TaskName)"
    try { Enable-ScheduledTask -TaskName $task.TaskName | Out-Null; Start-ScheduledTask -TaskName $task.TaskName }
    catch { Write-AtomicText (Join-Path $script:Root 'conf\stopped') 'stopped'; throw }
    Write-Host 'Runner started; automatic startup enabled.'
}
function Show-Status {
    $manager = Get-RecordedProcess (Join-Path $script:Root 'conf\manager.json')
    # Three tables: the installation overview, the organizations and their runners, then the counts.
    $items = New-Object Collections.Generic.List[object]; $notes = @()
    $items.Add(@('Platform', "windows / $($script:Settings.arch)"))
    if ($manager) { $items.Add(@('Manager', "running (PID $($manager.Id))")) }
    elseif (Test-Path (Join-Path $script:Root 'conf\stopped')) { $items.Add(@('Manager', 'stopped (run ghr start to resume)')) }
    else { $items.Add(@('Manager', 'stopped')) }
    $items.Add(@('Sleep prevention', (Get-SleepPrevention ([bool]$manager))))
    $items.Add(@('Runners per organization', "$(Get-RunnerCount)"))
    $items.Add(@('Install directory', $script:Root))
    $items.Add(@('Runners directory', $script:RunnersDir))
    $items.Add(@('Job home', "$(Join-Path $script:RunnersDir '.home') (profile, temp, Gradle, Android and NuGet caches)"))
    $work = $script:WorkDir; $directoryState = 'configured; not started yet'
    $active = Join-Path $script:Root 'conf\active-work-dir'
    if ((Test-Path $active) -and (Get-Item -LiteralPath $active).Length -gt 0) {
        $work = (Get-Content -Raw -Encoding UTF8 -LiteralPath $active).TrimEnd("`r","`n")
        $directoryState = if ($manager) { 'active' } else { 'last run; manager stopped' }
    }
    $items.Add(@('Work directory', "$work ($directoryState)"))
    $items.Add(@('Jobs directory', (Join-Path $work 'jobs')))
    $items.Add(@('Logs directory', (Join-Path $work 'logs')))
    $items.Add(@('Configured work directory', $script:WorkDir))
    if ($work -ne $script:WorkDir) {
        $items.Add(@('Configuration', "pending; next start uses $(Join-Path $script:WorkDir 'jobs') and $(Join-Path $script:WorkDir 'logs')"))
        $notes += 'Run ghr restart (or stop then start) to apply the pending directory change.'
    } else { $items.Add(@('Configuration', 'no pending directory change')) }
    Write-Host 'GitHub Runner status'; Write-Host ''
    Write-Host ('{0,-26} {1}' -f 'ITEM','VALUE')
    foreach ($item in $items) { Write-Host ('{0,-26} {1}' -f $item[0],$item[1]) }
    $items.Clear()
    $state = Get-State; $failed = $false
    $online = 0; $offline = 0; $missing = 0; $unknown = 0; $jobs = 0; $listening = 0; $restarting = 0
    $otherCount = 0; $otherOnline = 0; $otherOffline = 0; $otherJobs = 0
    # Explicit columns preserve full runner names even when PowerShell's host is narrow.
    # A tree: each organization, then its runners (this installation's first). Line characters
    # are built from code points, since Windows PowerShell reads BOM-less scripts as ANSI.
    $rowFormat = '{0} {1,-32} {2,-9} {3,-5} {4,-11} {5}'
    $line = [string][char]0x2500 * 2
    $middle = [string][char]0x251C + $line; $last = [string][char]0x2514 + $line
    Write-Host ''; Write-Host ('{0,-36} {1,-9} {2,-5} {3,-11} {4}' -f 'ORGANIZATION / RUNNER','GITHUB','BUSY','LOCAL','PID')
    $organizations = @($state.Keys | Group-Object { $_.Split('.')[0] } | ForEach-Object {
        $keys = @($_.Group | Sort-Object { if ($_.Contains('.')) { [int]$_.Split('.')[1] } else { 1 } })
        [pscustomobject]@{ keys=$keys; login=$state[$keys[0]].login }
    } | Sort-Object login)
    foreach ($organization in $organizations) {
        $localIds = @($organization.keys | ForEach-Object { $state[$_].runner_id })
        $remote = $null; $others = @(); $reason = $null
        try {
            $remote = @(Get-RemoteRunners $organization.login)
            # Every other runner of the organization: other machines, platforms or manual runners.
            $others = @($remote | Where-Object { $localIds -notcontains $_.id } | Sort-Object { "$($_.name)".ToLowerInvariant() })
        } catch {
            $remote = $null; $failed = $true
            $reason = "$($_.Exception.Message)" -replace '^Native command failed \(exit \d+\): ',''
        }
        $remaining = $organization.keys.Count + $others.Count
        # The reason tells a permission problem (HTTP 403) from a passing network error.
        if ($reason) { Write-Host "$($organization.login)  (GitHub query failed: $reason)" } else { Write-Host $organization.login }
        foreach ($id in $organization.keys) {
            $entry = $state[$id]; $remoteStatus = 'unknown'; $busy = '?'; $name = $entry.runner_name
            $listener = Get-RecordedProcess (Join-Path $script:Root "conf\children\$id.json")
            $worker = Get-RecordedProcess (Join-Path $script:Root "conf\workers\$id.json")
            $localStatus = 'stopped'; $localPid = '-'
            if ($listener) { $localStatus = 'running'; $localPid = $listener.Id; $listening++ }
            elseif ($worker) { $localStatus = 'restarting'; $localPid = $worker.Id; $restarting++ }
            elseif ($entry.active -eq $false -or (Test-Path (Join-Path $script:Root "conf\paused\$id"))) { $localStatus = 'paused' }
            if ($null -ne $remote) {
                $runner = @($remote | Where-Object id -eq $entry.runner_id) | Select-Object -First 1
                $remoteStatus = 'missing'; $busy = '-'
                if ($runner) {
                    if ($runner.name) { $name = $runner.name }
                    $remoteStatus = $runner.status
                    $busy = if ($null -eq $runner.busy) { '?' } else { "$($runner.busy)".ToLowerInvariant() }
                }
            }
            switch ($remoteStatus) {
                'online' { $online++ }; 'offline' { $offline++ }; 'missing' { $missing++ }
                default { $remoteStatus = 'unknown'; $busy = '?'; $unknown++; $failed = $true }
            }
            if ($busy -eq 'true') { $jobs++ }
            $remaining--
            $branch = if ($remaining) { $middle } else { $last }
            Write-Host ($rowFormat -f $branch,$name,$remoteStatus,$busy,$localStatus,$localPid)
        }
        foreach ($other in $others) {
            $remaining--
            $branch = if ($remaining) { $middle } else { $last }
            $otherStatus = if ($other.status) { $other.status } else { 'unknown' }
            $otherBusy = if ($null -eq $other.busy) { '?' } else { "$($other.busy)".ToLowerInvariant() }
            $otherCount++
            if ($otherStatus -eq 'online') { $otherOnline++ } elseif ($otherStatus -eq 'offline') { $otherOffline++ }
            if ($otherBusy -eq 'true') { $otherJobs++ }
            Write-Host ($rowFormat -f $branch,$other.name,$otherStatus,$otherBusy,'other','-')
        }
    }
    if (-not $state.Count) { Write-Host 'No runners registered yet. Use ghr logs to check discovery and registration.' }
    $items.Add(@('Organizations', "$($organizations.Count)"))
    $items.Add(@('Runners', "$($state.Count)"))
    $items.Add(@('GitHub', "$online online, $offline offline, $missing missing, $unknown unknown; $jobs busy"))
    if ($otherCount) { $items.Add(@('Other runners', "$otherCount ($otherOnline online, $otherOffline offline); $otherJobs busy")) }
    $items.Add(@('Local', "$listening running, $restarting restarting, $($state.Count - $listening - $restarting) stopped/paused"))
    if ($restarting) { $notes += 'restarting: runner worker is alive; listener is not running yet.' }
    Write-Host ''; Write-Host ('{0,-26} {1}' -f 'SUMMARY','VALUE')
    foreach ($item in $items) { Write-Host ('{0,-26} {1}' -f $item[0],$item[1]) }
    if ($notes.Count -or $failed) { Write-Host '' }
    foreach ($note in $notes) { Write-Host $note }
    if ($failed) { throw 'Some GitHub statuses could not be queried; unknown does not mean offline.' }
}
function Show-Logs([switch]$Track) {
    $active = Join-Path $script:Root 'conf\active-work-dir'
    $work = if (Test-Path $active) { (Get-Content -Raw -Encoding UTF8 $active).Trim() } else { $script:WorkDir }
    $file = Join-Path $work 'logs\service.log'
    if (-not $Track) {
        if (Test-Path $file) { Get-Content -Encoding UTF8 -LiteralPath $file -Tail 200 } else { Write-Host 'No logs yet.' }
        return
    }
    $reader = $null; $identity = $null; $first = $true
    try {
        while ($true) {
            if (Test-Path $file) {
                $info = Get-Item -LiteralPath $file
                if ($null -eq $reader -or $identity -ne $info.CreationTimeUtc.Ticks -or $info.Length -lt $reader.BaseStream.Position) {
                    if ($reader) { $reader.Dispose() }
                    $stream = [IO.File]::Open($file, 'Open', 'Read', ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
                    $reader = New-Object IO.StreamReader($stream, [Text.Encoding]::UTF8, $true)
                    $identity = $info.CreationTimeUtc.Ticks
                    if ($first) {
                        $lines = $reader.ReadToEnd() -split '\r?\n'; $lines | Select-Object -Last 200 | Where-Object { $_ -ne '' }
                        $first = $false
                    }
                }
                while ($null -ne ($line = $reader.ReadLine())) { Write-Output $line }
            }
            Start-Sleep -Milliseconds 200
        }
    } finally { if ($reader) { $reader.Dispose() } }
}
function Grant-WorkDirectory([string]$Directory) {
    New-Item -ItemType Directory -Force -Path $Directory | Out-Null
    $acl = Get-Acl -LiteralPath $Directory
    $sid = New-Object Security.Principal.SecurityIdentifier('S-1-5-19')
    $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($sid, 'Modify', 'ContainerInherit,ObjectInherit', 'None', 'Allow')))
    Set-Acl -LiteralPath $Directory -AclObject $acl
}
# A new data directory must already exist and be empty: switching to a directory that
# holds other files would mix them with runner work data and logs.
function Set-WorkDirectory([string]$Directory) {
    Assert-Administrator
    if (-not [IO.Path]::IsPathRooted($Directory)) { $Directory = Join-Path (Get-Location).ProviderPath $Directory }
    $absolute = [IO.Path]::GetFullPath($Directory)
    if ($absolute.Length -gt [IO.Path]::GetPathRoot($absolute).Length) { $absolute = $absolute.TrimEnd([IO.Path]::DirectorySeparatorChar) }
    if (-not (Test-Path -LiteralPath $absolute -PathType Container)) { throw "Data directory does not exist: $absolute. Create an empty directory first." }
    if ($absolute -eq $script:WorkDir) { throw "Already the data directory: $absolute" }
    if (@(Get-ChildItem -Force -LiteralPath $absolute).Count) { throw "Data directory is not empty: $absolute. Choose an empty directory." }
    foreach ($reserved in @((Join-Path $script:Root 'bin'), (Join-Path $script:Root 'conf'))) {
        if ($absolute -eq $reserved -or ($reserved -ne $script:Root -and $absolute.StartsWith($reserved + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase))) { throw 'Data must be outside the program and state directories.' }
    }
    Grant-WorkDirectory (Join-Path $absolute 'jobs')
    Grant-WorkDirectory (Join-Path $absolute 'runners')
    Grant-WorkDirectory (Join-Path $absolute 'logs')
    Save-Setting 'work_dir' $absolute
    Write-Host "Data directory saved: $absolute"
    Write-Host 'Run ghr restart (or stop then start) to apply. Runners move along; existing jobs and logs stay.'
}
function Save-Setting([string]$Name, $Value) {
    $settings = Read-Json (Join-Path $script:Root 'conf\settings.json')
    $settings | Add-Member -NotePropertyName $Name -NotePropertyValue $Value -Force
    Write-Json (Join-Path $script:Root 'conf\settings.json') $settings
    Protect-AdminFile (Join-Path $script:Root 'conf\settings.json')
}
# ghr runner [-a|--add | -s|--sub]: one runner more or fewer for every organization, from 1
# up to half the CPUs.
function Invoke-RunnerCount([object[]]$Options) {
    $count = Get-RunnerCount; $maximum = Get-MaxRunners
    if (-not $Options.Count) { Write-Output "Runners per organization: $count (maximum ${maximum}: $(Get-CpuCount) CPUs / 2)"; return }
    if ($Options.Count -ne 1 -or "$($Options[0])" -cnotin @('-a','--add','-s','--sub')) { throw 'Usage: ghr runner [-a|--add | -s|--sub]' }
    Assert-Administrator
    $add = "$($Options[0])" -cin @('-a','--add')
    $target = if ($add) { $count + 1 } else { $count - 1 }
    if ($target -lt 1) { throw 'Cannot remove a runner: every organization keeps at least 1.' }
    if ($target -gt $maximum) { throw "Cannot add a runner: $maximum per organization is the maximum on this machine ($(Get-CpuCount) CPUs / 2)." }
    Save-Setting 'runner_count' $target
    Write-Output "Runners per organization: $count -> $target"
    if ($null -eq (Get-RecordedProcess (Join-Path $script:Root 'conf\manager.json'))) { Write-Output 'Applied when the runner starts (ghr start).' }
    elseif ($add) { Write-Output 'The running manager registers the new runners within a few seconds.' }
    else { Write-Output 'The running manager removes the extra runners once they are idle; running jobs finish first.' }
}
# ghr config [--data-dir [<PATH>]]: full option names only.
function Invoke-Config([object[]]$Options) {
    if (-not $Options.Count) { Write-Output ('{0,-10} {1}' -f 'data-dir',$script:WorkDir); return }
    if ($Options.Count -gt 2 -or "$($Options[0])" -cne '--data-dir' -or ($Options.Count -eq 2 -and -not "$($Options[1])")) { throw 'Usage: ghr config [--data-dir [<PATH>]]' }
    if ($Options.Count -eq 1) { Write-Output $script:WorkDir } else { Set-WorkDirectory "$($Options[1])" }
}
function Unregister-UntrackedRunners($State) {
    # Keep official .runner evidence until all cleanup succeeds, so interrupted
    # registration and failed DELETE requests remain retryable without guessing names.
    $raw = Read-Json (Join-Path $script:Root 'conf\organizations.json')
    if ($null -eq $raw -or $raw -isnot [pscustomobject]) { throw 'Invalid registration state; retained installation for repair.' }
    foreach ($id in $State.Keys) {
        $entry = $State[$id]
        if ($id -cnotmatch '^[1-9]' -or -not (Test-RunnerKey $id) -or "$($entry.runner_id)" -notmatch '^[1-9][0-9]*$' -or -not (Test-Organization $entry.login)) { throw 'Invalid registration state; retained installation for repair.' }
    }
    $targets = @{}
    $runners = $script:RunnersDir
    if (-not (Test-Path -LiteralPath $runners)) { return }
    if ((Get-Item -Force -LiteralPath $runners).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Refusing registration recovery through a linked runner directory.' }
    # .home is the jobs' home, not an organization.
    $directories = @(Get-ChildItem -Force -LiteralPath $runners | Where-Object { $_.PSIsContainer -and $_.Name -ne '.home' } | ForEach-Object {
        if ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Refusing registration recovery through a linked organization directory.' }
        Get-ChildItem -Force -LiteralPath $_.FullName | Where-Object PSIsContainer
    })
    foreach ($directory in $directories) {
        $app = Join-Path $directory.FullName 'app'
        $path = Join-Path $app '.runner'
        if (-not (Test-Path -LiteralPath $path)) { continue }
        foreach ($item in @($directory, (Get-Item -Force -LiteralPath $app), (Get-Item -Force -LiteralPath $path))) {
            if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Refusing registration recovery through linked metadata.' }
        }
        $local = Read-Json $path
        if ($null -eq $local -or "$($local.agentId)" -notmatch '^[1-9][0-9]*$') { throw 'Invalid local registration; retained metadata for repair.' }
        # A runner ID is scoped to its organization, which the official URL identifies.
        if (-not (Test-IndexedName $local.agentName)) { throw 'Local runner name does not identify this installation.' }
        if ($local.gitHubUrl -notmatch '^https://github\.com/([A-Za-z0-9][A-Za-z0-9-]{0,38})/?$') { throw 'Local registration does not identify a GitHub organization URL.' }
        $organization = Invoke-GitHubApi "orgs/$($Matches[1])"
        if ("$($organization.id)" -notmatch '^[1-9][0-9]*$' -or -not (Test-Organization $organization.login)) { throw 'Invalid organization identity.' }
        $login = $organization.login
        if (@($State.Keys | Where-Object { $_.Split('.')[0] -eq "$($organization.id)" -and $State[$_].runner_id -eq $local.agentId }).Count) { continue }
        $remote = @(Get-RemoteRunners $login | Where-Object id -eq $local.agentId)
        if (-not $remote.Count) { continue }
        if ($remote.Count -ne 1 -or $remote[0].name -cne $local.agentName) { throw 'Local and remote runner identities disagree; retained metadata for repair.' }
        $targets["$login/$($local.agentId)"] = @{login=$login;runner_id=$local.agentId}
    }
    foreach ($target in $targets.Values) { $null = Invoke-GitHubApi "orgs/$($target.login)/actions/runners/$($target.runner_id)" -Method DELETE }
}
function Unregister-Runners {
    $state = Get-State; $failed = $false
    Write-Step "Unregistering this machine's runners from GitHub"
    Unregister-UntrackedRunners $state
    foreach ($id in @($state.Keys)) {
        $entry = $state[$id]
        try {
            if (-not (Test-RunnerKey $id) -or "$($entry.runner_id)" -notmatch '^\d+$') { throw 'Invalid registration identity.' }
            $organization = Invoke-GitHubApi "organizations/$($id.Split('.')[0])"
            if ("$($organization.id)" -ne $id.Split('.')[0] -or -not (Test-Organization $organization.login)) { throw 'Organization identity mismatch.' }
            $login = $organization.login
            if (@(Get-RemoteRunners $login | Where-Object id -eq $entry.runner_id).Count) {
                $null = Invoke-GitHubApi "orgs/$login/actions/runners/$($entry.runner_id)" -Method DELETE
                Write-Host "    ${login}: unregistered runner $($entry.runner_id)"
            } else { Write-Host "    ${login}: runner $($entry.runner_id) was already gone from GitHub" }
            $state.Remove($id); Save-State $state
        } catch { Write-Warning "Cannot unregister $($entry.login)/$($entry.runner_id); retained state for retry."; $failed = $true }
    }
    if ($failed) { throw 'Uninstall incomplete. State and credentials retained; run ghr uninstall again.' }
}
function Remove-InstallationTree([string]$Directory) {
    if (-not (Test-Path -LiteralPath $Directory)) { return }
    $item = Get-Item -Force -LiteralPath $Directory
    if ($item.PSIsContainer) {
        if (-not ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { Get-ChildItem -Force -LiteralPath $Directory | ForEach-Object { Remove-InstallationTree $_.FullName } }
        [IO.Directory]::Delete($Directory)
    } else { Remove-Item -LiteralPath $Directory -Force }
}
function Get-AwakeTaskName { return "LocalGitHubRunner-$($script:Settings.arch)-Awake" }
function Get-AwakeStore { if ($env:LOCAL_RUNNER_AWAKE_STORE) { return $env:LOCAL_RUNNER_AWAKE_STORE }; return (Join-Path ([Environment]::GetFolderPath('CommonApplicationData')) 'github-runner\awake') }
# Stop the guard, give the lid setting back unless another installation still holds it,
# and delete the guard.
function Remove-AwakeGuard {
    $name = Get-AwakeTaskName; $script = Join-Path (Join-Path (Get-AwakeStore) 'bin') "$name.ps1"
    if (Get-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue) {
        Stop-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue
        Unregister-ScheduledTask -TaskName $name -Confirm:$false
    }
    if (Test-Path -LiteralPath $script) {
        & (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe') -NoProfile -ExecutionPolicy Bypass -File $script -Action Release -Name $name
        if ($LASTEXITCODE -ne 0) { throw 'Could not restore the lid setting; run ghr uninstall again.' }
        Remove-Item -LiteralPath $script -Force
    }
}
function Get-SleepPrevention([bool]$Running) {
    if ($script:Settings.prevent_sleep -eq $false) { return 'off (LOCAL_RUNNER_PREVENT_SLEEP=no)' }
    $name = Get-AwakeTaskName
    $task = try { Get-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue } catch { $null }
    if (-not $task) { return 'not set up; run the installer again' }
    if (Test-Path -LiteralPath (Join-Path (Join-Path (Get-AwakeStore) 'owners') $name)) { return 'on; stays awake with the lid closed' }
    if ($Running) { return 'starting' }
    return 'released while the manager is stopped'
}
function Uninstall-Runner {
    Stop-Installation
    Unregister-Runners
    $task = Get-OwnedTask
    Write-Step 'Removing the scheduled task and sleep prevention'
    if ($task) { Unregister-ScheduledTask -TaskName $task.TaskName -Confirm:$false }
    Remove-AwakeGuard
    $bin = Join-Path $script:Root 'bin'; $launcher = Join-Path $bin 'ghr.cmd'
    if ((Test-Path $launcher) -and (Get-Content -Raw -LiteralPath $launcher) -cne (Get-CommandText)) { throw 'Command ownership changed; refusing removal.' }
    if ($script:Settings.command_path_added) {
        $userPath = [Environment]::GetEnvironmentVariable('Path','User')
        $remaining = @($userPath -split ';' | Where-Object { [Environment]::ExpandEnvironmentVariables($_).TrimEnd('\') -ne $bin.TrimEnd('\') }) -join ';'
        [Environment]::SetEnvironmentVariable('Path', $remaining, 'User')
    }
    # Everything the installation created goes: jobs, runners and logs in every work directory
    # it used (and a pending one), then the program and configuration directories. A
    # directory left empty is removed as well; one holding anything else stays.
    $works = @($script:WorkDir, (Read-Json (Join-Path $script:Root 'conf\settings.json')).work_dir)
    foreach ($record in @('work-dirs','active-work-dir')) {
        $path = Join-Path (Join-Path $script:Root 'conf') $record
        if (Test-Path -LiteralPath $path) { $works = @(Get-Content -Encoding UTF8 -LiteralPath $path | ForEach-Object { $_.Trim() }) + $works }
    }
    $works = @($works | Where-Object { $_ } | Select-Object -Unique)
    Write-Step 'Removing jobs, runners, logs and the installation directory'
    foreach ($work in $works) { foreach ($part in @('jobs','runners','logs')) { Remove-InstallationTree (Join-Path $work $part) } }
    Remove-InstallationTree $bin
    Remove-InstallationTree (Join-Path $script:Root 'conf')
    foreach ($directory in $works + @($script:Root)) {
        if ((Test-Path -LiteralPath $directory) -and -not @(Get-ChildItem -Force -LiteralPath $directory).Count) { Remove-Item -LiteralPath $directory -Force }
    }
    Write-Host 'Runner uninstalled; its jobs, runners, logs and installation directory were removed.'
}
if ($Command -ne 'library') {
    # A failure prints its reason and exits 1, without PowerShell's error record.
    try {
        Initialize-Manager -Control
        if ($Command -in @('config','runner')) { }
        elseif ($Command -eq 'logs') {
            if ($CommandOptions.Count -gt 1 -or ($CommandOptions.Count -eq 1 -and $CommandOptions[0] -ne '-f')) { throw 'Usage: ghr logs [-f]' }
        } elseif ($CommandOptions.Count) { throw 'Invalid arguments. Run ghr help.' }
        switch ($Command) {
            'status' { Show-Status }
            'start' { Start-Installation }
            'stop' { Stop-Installation }
            'restart' { Stop-Installation; Start-Installation }
            'logs' { Show-Logs -Track:($CommandOptions.Count -eq 1) }
            'config' { Invoke-Config $CommandOptions }
            'runner' { Invoke-RunnerCount $CommandOptions }
            'uninstall' { Uninstall-Runner }
            'install-command' { Install-Command; Grant-WorkDirectory $script:JobsDir; Grant-WorkDirectory (Join-Path $script:WorkDir 'runners'); Grant-WorkDirectory $script:LogDir }
            'help' { Show-Usage }
        }
    } catch {
        [Console]::Error.WriteLine("ghr ${Command}: $($_.Exception.Message)")
        exit 1
    }
}

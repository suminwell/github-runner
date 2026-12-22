param(
    [ValidateSet('Serve','Worker','Prepare','Stop','Once','Library')][string]$Mode = 'Serve',
    [string]$OrgId,
    [string]$Root = $(if ($env:LOCAL_RUNNER_ROOT) { $env:LOCAL_RUNNER_ROOT } else { Split-Path $PSScriptRoot -Parent })
)
$ErrorActionPreference = 'Stop'
$script:Root = $Root
$script:Secrets = @('GH_TOKEN','GITHUB_TOKEN','GH_ENTERPRISE_TOKEN','GITHUB_ENTERPRISE_TOKEN','GH_CONFIG_DIR')
$script:PowerShell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
function Write-AtomicText([string]$Path, [string]$Text) {
    $temporary = "$Path.$([Guid]::NewGuid().ToString('N')).tmp"
    # Data reaches the disk before the swap, so a power loss leaves the old or the new file.
    $bytes = (New-Object Text.UTF8Encoding($false)).GetBytes($Text)
    $stream = [IO.File]::Open($temporary, 'CreateNew', 'Write')
    try { $stream.Write($bytes, 0, $bytes.Length); $stream.Flush($true) } finally { $stream.Dispose() }
    if (Test-Path -LiteralPath $Path) { [IO.File]::Replace($temporary, $Path, [NullString]::Value) }
    else { [IO.File]::Move($temporary, $Path) }
}
function Write-Json([string]$Path, $Value) { Write-AtomicText $Path ($Value | ConvertTo-Json -Depth 30) }
function Read-Json([string]$Path) {
    try {
        if (Test-Path -LiteralPath $Path) { return (Get-Content -Raw -Encoding UTF8 -LiteralPath $Path | ConvertFrom-Json) }
    } catch [System.Management.Automation.ItemNotFoundException], [System.IO.FileNotFoundException] {
        # Concurrent replacement/removal can invalidate the existence check; a file caught
        # mid-replacement surfaces as FileNotFoundException rather than ItemNotFound.
        # Missing records have always meant absent; retain other read/JSON errors.
        return $null
    }
    return $null
}
function Write-Log([string]$Message) {
    $path = Join-Path $script:LogDir 'service.log'
    if ((Test-Path $path) -and (Get-Item $path).Length -gt 5MB) {
        foreach ($number in @(2,1)) { if (Test-Path "$path.$number") { Move-Item "$path.$number" "$path.$($number+1)" -Force } }
        Move-Item $path "$path.1" -Force
    }
    # Windows PowerShell Add-Content can deny a concurrent log reader's access.
    $stream = [IO.File]::Open($path, 'Append', 'Write', ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
    $writer = New-Object IO.StreamWriter($stream, (New-Object Text.UTF8Encoding($false)))
    try { $writer.WriteLine("$([DateTime]::UtcNow.ToString('o')) $Message") } finally { $writer.Dispose() }
}
function Get-State {
    $state = @{}
    $raw = Read-Json (Join-Path $script:Root 'conf\organizations.json')
    if ($null -ne $raw) { foreach ($property in $raw.PSObject.Properties) { $state[$property.Name] = $property.Value } }
    return $state
}
function Save-State($State) { Write-Json (Join-Path $script:Root 'conf\organizations.json') $State }
function Initialize-Manager([switch]$Control) {
    $script:Settings = Read-Json (Join-Path $script:Root 'conf\settings.json')
    if ($script:Settings.arch -notin @('x64','arm64')) { throw 'Unsupported architecture.' }
    $script:Prefix = 'local-windows-' + $script:Settings.arch
    $script:WorkDir = if ($script:Settings.work_dir) { $script:Settings.work_dir } else { $script:Root }
    $script:JobsDir = Join-Path $script:WorkDir 'jobs'; $script:LogDir = Join-Path $script:WorkDir 'logs'
    # The runner programs live in the work directory the manager last ran with; a pending
    # ghr config --data-dir change moves them when the manager next starts.
    $script:RunnersDir = Join-Path $script:WorkDir 'runners'
    $activeWork = Join-Path $script:Root 'conf\active-work-dir'
    if ((Test-Path -LiteralPath $activeWork) -and (Get-Item -LiteralPath $activeWork).Length -gt 0) { $script:RunnersDir = Join-Path (Get-Content -Raw -Encoding UTF8 -LiteralPath $activeWork).Trim() 'runners' }
    if (-not $Control) { New-Item -ItemType Directory -Force -Path $script:LogDir | Out-Null }
    # Administrator commands run this binary, so it must come from read-only bin\, not writable conf\.
    $script:Gh = Join-Path $script:Root 'bin\tools\gh.exe'
    $script:PollSeconds = [Math]::Max(10, $(if ($script:Settings.poll_seconds) { $script:Settings.poll_seconds } else { 300 }))
    $script:RestartSeconds = [Math]::Max(1, $(if ($script:Settings.restart_seconds) { $script:Settings.restart_seconds } else { 30 }))
    foreach ($directory in @('bin\.cache','conf\workers','conf\children','conf\paused','conf\retry','conf\backoff')) {
        New-Item -ItemType Directory -Force -Path (Join-Path $script:Root $directory) | Out-Null
    }
    # A crash or a full disk can leave the state empty or cut short. It starts over, and
    # reconciliation adopts each runner registered here that GitHub still reports.
    $statePath = Join-Path $script:Root 'conf\organizations.json'
    if (-not (Test-Path -LiteralPath $statePath)) { Save-State @{} }
    else {
        $valid = $false
        try { $valid = (Get-Content -Raw -Encoding UTF8 -LiteralPath $statePath | ConvertFrom-Json) -is [Management.Automation.PSCustomObject] } catch { }
        if (-not $valid) {
            Move-Item -LiteralPath $statePath -Destination "$statePath.damaged" -Force
            Save-State @{}
            if ($Control) { Write-Warning 'Runner state was damaged; kept it as organizations.json.damaged and started over.' }
            else { Write-Log 'Runner state was damaged; kept it as organizations.json.damaged; runners are adopted again from their local registrations' }
        }
    }
}
function Quote-Argument([string]$Value) {
    $escaped = [regex]::Replace($Value, '(\\*)"', '$1$1\"')
    $escaped = [regex]::Replace($escaped, '(\\+)$', '$1$1')
    return '"' + $escaped + '"'
}
function New-ProcessInfo([string]$Executable, [string[]]$Arguments, [string]$Directory = $script:Root) {
    $info = New-Object Diagnostics.ProcessStartInfo
    $info.FileName = $Executable
    $info.Arguments = (($Arguments | ForEach-Object { Quote-Argument $_ }) -join ' ')
    $info.UseShellExecute = $false; $info.CreateNoWindow = $true; $info.WorkingDirectory = $Directory
    foreach ($name in $script:Secrets) { $info.EnvironmentVariables.Remove($name) }
    return $info
}
function Invoke-Native([string]$Executable, [string[]]$Arguments, [int]$Timeout = 90, [switch]$Authentication, [string]$Directory = $script:Root, [string[]]$Redact = @()) {
    $info = New-ProcessInfo $Executable $Arguments $Directory
    if ($Authentication) {
        $info.EnvironmentVariables['GH_TOKEN'] = (Get-Content -Raw -Encoding UTF8 -LiteralPath (Join-Path $script:Root 'conf\github-token')).Trim()
        $Redact += $info.EnvironmentVariables['GH_TOKEN']
        $info.EnvironmentVariables['GH_HOST'] = 'github.com'
        $info.EnvironmentVariables['GH_PROMPT_DISABLED'] = '1'
    }
    $info.RedirectStandardOutput = $true; $info.RedirectStandardError = $true
    $process = [Diagnostics.Process]::Start($info)
    $timer = [Diagnostics.Stopwatch]::StartNew()
    try {
        $output = $process.StandardOutput.ReadToEndAsync(); $errors = $process.StandardError.ReadToEndAsync()
        $exited = $process.WaitForExit($Timeout * 1000)
        $remaining = [int][Math]::Max(0, $Timeout * 1000 - $timer.ElapsedMilliseconds)
        # A descendant may inherit the output handles after the executable exits.
        # Bound pipe draining by the same deadline instead of waiting for EOF forever.
        if (-not $exited -or -not [Threading.Tasks.Task]::WaitAll([Threading.Tasks.Task[]]@($output,$errors), $remaining)) {
            if (-not $process.HasExited) { Stop-ProcessTree $process.Id }
            if ($exited) { throw 'Native command timed out. Output streams remained open after the process exited.' }
            throw 'Native command timed out.'
        }
        $code = $process.ExitCode
        $text = $output.GetAwaiter().GetResult(); $errorText = $errors.GetAwaiter().GetResult()
    } finally {
        $process.StandardOutput.Dispose(); $process.StandardError.Dispose()
        $process.Dispose()
    }
    if ($code -ne 0) {
        # Keep the last diagnostic line so the log says why; never echo secrets. It comes from
        # stderr: gh prints an empty result ("[]") on stdout when a paginated request fails.
        $detail = @("$errorText" -split '\r?\n' | Where-Object { $_.Trim() }) | Select-Object -Last 1
        if (-not $detail) { $detail = @("$text" -split '\r?\n' | Where-Object { $_.Trim() }) | Select-Object -Last 1 }
        foreach ($secret in $Redact) { if ($secret) { $detail = "$detail".Replace($secret, '***') } }
        if ($detail) { $detail = "$detail".Trim(); if ($detail.Length -gt 300) { $detail = $detail.Substring(0, 300) } }
        throw "Native command failed (exit $code): $detail"
    }
    return $text
}
# A dropped connection or a GitHub gateway error, common on unstable routes to GitHub.
$script:TransientGitHubError = ': EOF$|unexpected EOF|connection reset|TLS handshake timeout|i/o timeout|deadline exceeded|HTTP 50[234]'
function Invoke-GitHubApi([string]$Endpoint, [string]$Method = 'GET', [switch]$Paginate) {
    $arguments = @('api','--hostname','github.com',$Endpoint,'--method',$Method)
    if ($Paginate) { $arguments += @('--paginate','--slurp') }
    # Reads are retried after a transient failure. A write is sent once: it may already
    # have reached GitHub.
    for ($attempt = 1; ; $attempt++) {
        try { $text = Invoke-Native $script:Gh $arguments -Timeout 120 -Authentication; break }
        catch {
            if ($Method -ne 'GET' -or $attempt -ge 3 -or "$($_.Exception.Message)" -notmatch $script:TransientGitHubError) { throw }
            Start-Sleep -Seconds (2 * $attempt)
        }
    }
    if ($text.Trim()) { return ,($text | ConvertFrom-Json) }
    return $null
}
function Test-Organization([string]$Login) { return $Login -cmatch '^[A-Za-z0-9][A-Za-z0-9-]{0,38}$' }
# Each organization runs runner_count runners. Runner N of an organization is keyed by the
# organization ID (N = 1) or <ID>.N in the state; its program lives in
# runners\<login>\<runner name>\app and its jobs in jobs\<login>\<runner name>, both in the
# work directory.
function Test-RunnerKey([string]$Key) { return $Key -cmatch '^\d+(\.([2-9]|[1-9]\d+))?$' }
function Get-RunnerHome([string]$Login, [string]$Name) { return (Join-Path (Join-Path $script:RunnersDir $Login) $Name) }
function Get-RunnerJobs([string]$Login, [string]$Name) { return (Join-Path (Join-Path $script:JobsDir $Login) $Name) }
# At most half the logical CPUs (at least 1), so an organization's runners leave room for
# each other; a count saved on a larger machine is capped here. LOCAL_RUNNER_CPU_COUNT
# stands in for the machine in tests.
function Get-CpuCount {
    if ($env:LOCAL_RUNNER_CPU_COUNT -match '^[1-9][0-9]*$') { return [int]$env:LOCAL_RUNNER_CPU_COUNT }
    return [Environment]::ProcessorCount
}
function Get-MaxRunners { return [int][Math]::Max(1, [Math]::Floor((Get-CpuCount) / 2)) }
function Get-RunnerCount {
    $settings = Read-Json (Join-Path $script:Root 'conf\settings.json')
    $count = $settings.runner_count
    if ($count -is [ValueType] -and $count -ge 1) { return [int][Math]::Min((Get-MaxRunners), [Math]::Floor([double]$count)) }
    return 1
}
# taskkill reports a tree member that exits while it works ("could not be terminated") on
# stderr. Windows PowerShell turns redirected native stderr into a terminating error under
# ErrorActionPreference Stop, which aborted ghr stop and the manager; the tree is gone either way.
function Stop-ProcessTree([int]$ProcessId) {
    $previous = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try { & taskkill.exe /PID $ProcessId /T /F 2>$null | Out-Null } finally { $ErrorActionPreference = $previous }
}
function Record-Process([string]$Path, $Process) {
    try { Write-Json $Path @{ process_id=$Process.Id; started=$Process.StartTime.ToUniversalTime().Ticks } } catch { }
}
function Get-RecordedProcess([string]$Path) {
    $record = Read-Json $Path
    if ($null -eq $record) { return $null }
    try { $process = [Diagnostics.Process]::GetProcessById([int]$record.process_id) } catch { return $null }
    try { if (-not $process.HasExited -and $process.StartTime.ToUniversalTime().Ticks -eq [long]$record.started) { return $process }; return $null }
    catch { }
    if (Test-ListedStart $process.Id ([long]$record.started)) { return $process }
    return $null
}
# A non-elevated ghr status cannot open the task's LocalService processes, but Windows
# still lists their creation time (to the microsecond) to every account.
function Test-ListedStart([int]$ProcessId, [long]$Started) {
    try {
        $listed = Get-CimInstance Win32_Process -Filter "ProcessId=$ProcessId" -ErrorAction Stop
        return ($null -ne $listed.CreationDate -and [Math]::Abs($listed.CreationDate.ToUniversalTime().Ticks - $Started) -lt 10000)
    } catch { return $false }
}
function Test-StoppableProcess([int]$ProcessId) {
    # PID records are writable by LocalService (the job identity); an Administrator command
    # must not be steered into killing another account's process.
    if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) { return $true }
    $process = Get-CimInstance Win32_Process -Filter "ProcessId=$ProcessId" -ErrorAction SilentlyContinue
    if ($null -eq $process) { return $false }
    $owner = Invoke-CimMethod -InputObject $process -MethodName GetOwnerSid -ErrorAction SilentlyContinue
    if ($null -eq $owner -or -not $owner.Sid) { return $false }
    # The installed task always uses LocalService. Including the administrator who
    # invokes ghr would let a job forge records targeting that administrator's apps.
    return ($owner.Sid -eq 'S-1-5-19')
}
function Stop-Record([string]$Path) {
    $process = Get-RecordedProcess $Path
    if ($null -ne $process -and $process.Id -ne $PID -and (Test-StoppableProcess $process.Id)) { Stop-ProcessTree $process.Id }
    Remove-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
}
function Open-ServiceLock([string]$Path, [int]$Seconds = 15) {
    # A manager that was just terminated can hold the lock for a moment.
    $deadline = [DateTime]::UtcNow.AddSeconds($Seconds)
    while ($true) {
        try { return [IO.File]::Open($Path, 'OpenOrCreate', 'ReadWrite', 'None') }
        catch [IO.IOException] { if ([DateTime]::UtcNow -ge $deadline) { throw } ; Start-Sleep -Milliseconds 250 }
    }
}
function Stop-StateProcesses([string]$Directory) {
    $lock = Open-ServiceLock (Join-Path $Directory 'service.lock')
    try {
        foreach ($folder in @('workers','children')) { Get-ChildItem (Join-Path $Directory $folder) -Filter *.json -ErrorAction SilentlyContinue | ForEach-Object { Stop-Record $_.FullName } }
    } finally { $lock.Dispose() }
}
function Stop-Worker([string]$Id) {
    Stop-Record (Join-Path $script:Root "conf\workers\$Id.json")
    Stop-Record (Join-Path $script:Root "conf\children\$Id.json")
}
function Write-RunnerWrapper([string]$Directory) {
    New-Item -ItemType Directory -Force -Path $Directory | Out-Null
    Copy-Item -LiteralPath (Join-Path $script:Root 'bin\runner.ps1') -Destination (Join-Path $Directory 'runner.ps1') -Force
    Write-AtomicText (Join-Path $Directory 'listener.ps1') "Set-Location (Join-Path `$PSScriptRoot 'app')`n& .\run.cmd`nexit `$LASTEXITCODE`n"
}
function Start-Worker([string]$Id, [string]$Login) {
    $entry = (Get-State)[$Id]
    if ($entry.active -eq $false -or -not (Test-IndexedName $entry.runner_name) -or (Test-Path (Join-Path $script:Root 'conf\stopped'))) { return }
    if (Test-Path (Join-Path $script:Root "conf\paused\$Id")) { return }
    $name = $entry.runner_name; $directory = Get-RunnerHome $Login $name
    if (-not (Test-Path (Join-Path $directory 'app\.runner'))) { return }
    $record = Join-Path $script:Root "conf\workers\$Id.json"
    if ($null -ne (Get-RecordedProcess $record)) { return }
    $retry = Read-Json (Join-Path $script:Root "conf\retry\$Id.json")
    if ($null -ne $retry -and [DateTime]::UtcNow.Ticks -lt [long]$retry.after) { return }
    Stop-Worker $Id
    Set-RunnerWorkspace $Login $name
    Write-RunnerWrapper $directory
    $info = New-ProcessInfo $script:PowerShell @('-NoProfile','-NonInteractive','-ExecutionPolicy','Bypass','-File',(Join-Path $directory 'runner.ps1'),'-Root',$script:Root,'-OrgId',$Id)
    $process = [Diagnostics.Process]::Start($info)
    Record-Process $record $process
    Write-Json (Join-Path $script:Root "conf\retry\$Id.json") @{ after=[DateTime]::UtcNow.AddSeconds($script:RestartSeconds).Ticks }
    Write-Log "Started $name for $Login (pid $($process.Id))"
}
function Ensure-Workers {
    $state = Get-State
    foreach ($id in @($state.Keys)) { if ((Test-RunnerKey $id) -and (Test-Organization $state[$id].login)) { Start-Worker $id $state[$id].login } }
}
function Ensure-Package {
    $script:Package = Join-Path $script:Root 'bin\.cache\package'
    $complete = Join-Path $script:Package '.complete'
    if ((Test-Path $complete) -and (Get-Item $complete).LastWriteTimeUtc -gt [DateTime]::UtcNow.AddDays(-1)) { return }
    $release = Invoke-GitHubApi 'repos/actions/runner/releases/latest'
    $version = $release.tag_name.TrimStart('v')
    $name = "actions-runner-win-$($script:Settings.arch)-$version.zip"
    $asset = @($release.assets | Where-Object name -eq $name)[0]
    if ($asset.digest -notmatch '^sha256:[a-fA-F0-9]{64}$') { throw 'Runner release has no SHA-256 digest.' }
    $temporary = Join-Path $script:Root ('bin\.cache\download-' + [Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $temporary | Out-Null
    try {
        $archive = Join-Path $temporary 'runner.zip'
        Invoke-WebRequest -UseBasicParsing -TimeoutSec 600 $asset.browser_download_url -OutFile $archive
        if ((Get-FileHash $archive -Algorithm SHA256).Hash.ToLowerInvariant() -ne $asset.digest.Substring(7).ToLowerInvariant()) { throw 'Runner SHA-256 mismatch.' }
        $unpacked = Join-Path $temporary 'package'
        Expand-Archive -LiteralPath $archive -DestinationPath $unpacked
        Write-AtomicText (Join-Path $unpacked '.complete') $version
        if (Test-Path $script:Package) { Remove-Item $script:Package -Recurse -Force }
        Move-Item -LiteralPath $unpacked -Destination $script:Package
    } finally { Remove-Item -LiteralPath $temporary -Recurse -Force }
    Write-Log "Downloaded official Runner $version"
}
function Set-RunnerWorkspace([string]$Login, [string]$Name) {
    if (-not (Test-Organization $Login) -or -not (Test-IndexedName $Name)) { throw 'Invalid runner.' }
    $work = Get-RunnerJobs $Login $Name
    New-Item -ItemType Directory -Force -Path $work | Out-Null
    $configuration = Join-Path (Get-RunnerHome $Login $Name) 'app\.runner'
    $runner = Read-Json $configuration
    $runner | Add-Member -NotePropertyName workFolder -NotePropertyValue $work -Force
    Write-Json $configuration $runner
}
function Register-Runner([string]$Login, [string]$Name) {
    Ensure-Package
    $directory = Join-Path (Get-RunnerHome $Login $Name) 'app'
    if (-not (Test-Path (Join-Path $directory 'run.cmd'))) {
        if (Test-Path "$directory.staging") { Remove-Item "$directory.staging" -Recurse -Force }
        New-Item -ItemType Directory -Force -Path (Split-Path $directory -Parent) | Out-Null
        Copy-Item $script:Package "$directory.staging" -Recurse
        if (Test-Path $directory) { Remove-Item $directory -Recurse -Force }
        Move-Item "$directory.staging" $directory
    }
    $work = Get-RunnerJobs $Login $Name
    New-Item -ItemType Directory -Force -Path $work | Out-Null
    $token = (Invoke-GitHubApi "orgs/$Login/actions/runners/registration-token" -Method POST).token
    $wrapper = Join-Path $directory 'configure.ps1'
    Write-AtomicText $wrapper "& (Join-Path `$PSScriptRoot 'config.cmd') @args`nexit `$LASTEXITCODE`n"
    $arguments = @('-NoProfile','-NonInteractive','-ExecutionPolicy','Bypass','-File',$wrapper,'--unattended','--url',"https://github.com/$Login",'--token',$token,'--name',$Name,'--labels',"$script:Prefix,$Name",'--work',$work)
    $null = Invoke-Native $script:PowerShell $arguments -Timeout 180 -Directory $directory -Redact @($token)
    return (Read-Json (Join-Path $directory '.runner')).agentId
}
function Get-RemoteRunners([string]$Login) {
    $pages = Invoke-GitHubApi "orgs/$Login/actions/runners?per_page=100" -Paginate
    return @($pages | ForEach-Object { $_.runners })
}
function Test-IndexedName([string]$Name) { return $Name -cmatch ('^' + [regex]::Escape($script:Prefix) + '-[1-9][0-9]*$') }
function Get-NextName($Remote) {
    $maximum = 0L
    foreach ($runner in @($Remote)) {
        if ($runner.name -match ('^' + [regex]::Escape($script:Prefix) + '-([1-9][0-9]*)$')) {
            $index = [long]$Matches[1]
            if ($index -ge 9007199254740991) { throw 'Runner index exhausted.' }
            $maximum = [Math]::Max($maximum, $index)
        }
    }
    return "$script:Prefix-$($maximum+1)"
}
# A registration that finished before the state was saved: a local runner directory that
# no state entry claims and whose ID and name GitHub still reports.
function Find-UnclaimedRegistration([string]$Login, $Remote, $State) {
    $parent = Join-Path $script:RunnersDir $Login
    foreach ($directory in @(Get-ChildItem -Directory -LiteralPath $parent -ErrorAction SilentlyContinue)) {
        if (-not (Test-IndexedName $directory.Name)) { continue }
        if (@($State.Values | Where-Object { $_.login -ceq $Login -and $_.runner_name -ceq $directory.Name }).Count) { continue }
        $local = Read-Json (Join-Path $directory.FullName 'app\.runner')
        if ($null -eq $local) { continue }
        $owned = @($Remote | Where-Object { $_.id -eq $local.agentId -and $_.name -ceq $directory.Name }) | Select-Object -First 1
        if ($null -ne $owned) { return @{login=$Login;runner_id=$owned.id;runner_name=$owned.name} }
    }
    return $null
}
# A program directory of this organization that no state entry claims and whose name
# GitHub does not report, so a runner registered again keeps its number and program.
function Find-UnclaimedDirectory([string]$Login, $Remote, $State) {
    $parent = Join-Path $script:RunnersDir $Login
    foreach ($directory in @(Get-ChildItem -Directory -LiteralPath $parent -ErrorAction SilentlyContinue | Sort-Object Name)) {
        if (-not (Test-IndexedName $directory.Name) -or -not (Test-Path -LiteralPath (Join-Path $directory.FullName 'app\run.cmd'))) { continue }
        if (@($State.Values | Where-Object { $_.login -ceq $Login -and $_.runner_name -ceq $directory.Name }).Count) { continue }
        if (@($Remote | Where-Object name -eq $directory.Name).Count) { continue }
        return $directory.Name
    }
    return $null
}
function Reconcile-Organization([string]$Id, [string]$Login) {
    if (-not (Test-RunnerKey $Id) -or -not (Test-Organization $Login)) { throw 'Invalid organization.' }
    $remote = @(Get-RemoteRunners $Login)
    $state = Get-State; $entry = $state[$Id]
    # Recover ownership when registration succeeded before state was saved.
    if ($null -eq $entry) { $entry = Find-UnclaimedRegistration $Login $remote $state }
    $preferred = if ($null -ne $entry) { $entry.runner_name } else { Find-UnclaimedDirectory $Login $remote $state }
    $local = if ($null -ne $entry -and (Test-IndexedName $preferred)) { Read-Json (Join-Path (Get-RunnerHome $entry.login $preferred) 'app\.runner') } else { $null }
    $registered = @($remote | Where-Object { $null -ne $entry -and $_.id -eq $entry.runner_id }) | Select-Object -First 1
    if ($null -ne $registered -and (Test-IndexedName $registered.name)) { $preferred = $registered.name }
    $pause = Join-Path $script:Root "conf\paused\$Id"
    if ($null -ne $entry -and ($entry.login -cne $Login -or $null -eq $registered -or $local.agentId -ne $entry.runner_id -or -not (Test-IndexedName $registered.name))) {
        if ($null -ne $registered -and $registered.busy) { return }
        Write-AtomicText $pause 'paused'; Stop-Worker $Id
        if ($null -ne $registered) {
            $null = Invoke-GitHubApi "orgs/$Login/actions/runners/$($registered.id)" -Method DELETE
            $remote = @($remote | Where-Object id -ne $registered.id)
        }
        # A renamed organization keeps its program directory; old jobs stay in place.
        if ($entry.login -cne $Login -and (Test-Organization $entry.login) -and (Test-IndexedName $preferred)) {
            $oldDirectory = Get-RunnerHome $entry.login $preferred; $newDirectory = Get-RunnerHome $Login $preferred
            if ((Test-Path -LiteralPath $oldDirectory) -and -not (Test-Path -LiteralPath $newDirectory)) {
                New-Item -ItemType Directory -Force -Path (Split-Path $newDirectory -Parent) | Out-Null
                Move-Item -LiteralPath $oldDirectory -Destination $newDirectory
                $oldParent = Split-Path $oldDirectory -Parent
                if (-not @(Get-ChildItem -Force -LiteralPath $oldParent).Count) { Remove-Item -LiteralPath $oldParent }
                Write-Log "Moved runner directory $($entry.login)\$preferred to $Login\$preferred"
            }
        }
        $registered = $null
    }
    if ($null -ne $registered) { $runnerId = $registered.id; $name = $registered.name }
    else {
        $runnerId = $null
        for ($attempt = 0; $attempt -lt 5; $attempt++) {
            $name = if ((Test-IndexedName $preferred) -and -not @($remote | Where-Object name -eq $preferred).Count) { $preferred } else { Get-NextName $remote }
            $directory = Get-RunnerHome $Login $name
            # A new number reuses the previous program directory instead of copying the Runner again.
            if ($name -cne $preferred -and (Test-IndexedName $preferred)) {
                $previousDirectory = Get-RunnerHome $Login $preferred
                if ((Test-Path -LiteralPath $previousDirectory) -and -not (Test-Path -LiteralPath $directory)) { Move-Item -LiteralPath $previousDirectory -Destination $directory }
            }
            foreach ($file in @('.runner','.credentials','.credentials_rsaparams')) { Remove-Item (Join-Path $directory "app\$file") -Force -ErrorAction SilentlyContinue }
            try { $runnerId = Register-Runner $Login $name; break }
            catch {
                # Refresh after a collision; never replace another machine's runner.
                $failure = $_
                $remote = @(Get-RemoteRunners $Login)
                $local = Read-Json (Join-Path $directory 'app\.runner')
                if (@($remote | Where-Object { $null -ne $local -and $_.id -eq $local.agentId -and $_.name -ceq $name }).Count) { $runnerId = $local.agentId; break }
                if (-not @($remote | Where-Object name -eq $name).Count) { throw $failure }
                # The name belongs to another machine now; this directory never registered.
                Remove-Item -LiteralPath $directory -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
    }
    if ("$runnerId" -notmatch '^\d+$') { throw 'Invalid registration ID.' }
    $state = Get-State
    $state[$Id] = @{ login=$Login; runner_id=$runnerId; runner_name=$name }
    Save-State $state
    Remove-Item $pause -Force -ErrorAction SilentlyContinue
}
# A runner beyond runner_count leaves once it is idle, so a running job is never cut off;
# its registration, program directory and jobs directory are removed.
function Remove-ExtraRunner([string]$Key, [string]$Login) {
    if (-not (Test-RunnerKey $Key) -or -not $Key.Contains('.') -or -not (Test-Organization $Login)) { throw 'Invalid runner.' }
    $state = Get-State; $entry = $state[$Key]
    if ("$($entry.runner_id)" -notmatch '^\d+$') { throw 'Invalid registration ID.' }
    $registered = @(Get-RemoteRunners $Login | Where-Object id -eq $entry.runner_id) | Select-Object -First 1
    if ($null -ne $registered -and $registered.busy) { return }
    Write-AtomicText (Join-Path $script:Root "conf\paused\$Key") 'paused'; Stop-Worker $Key
    if ($null -ne $registered) { $null = Invoke-GitHubApi "orgs/$Login/actions/runners/$($registered.id)" -Method DELETE }
    if (Test-IndexedName $entry.runner_name) {
        $directories = @((Get-RunnerHome $Login $entry.runner_name), (Get-RunnerJobs $Login $entry.runner_name))
        if ((Test-Organization $entry.login) -and $entry.login -cne $Login) { $directories += Get-RunnerHome $entry.login $entry.runner_name }
        foreach ($directory in $directories) { if (Test-Path -LiteralPath $directory) { Remove-Item -LiteralPath $directory -Recurse -Force } }
    }
    $state = Get-State; $state.Remove($Key); Save-State $state
    foreach ($file in @("conf\paused\$Key", "conf\retry\$Key.json")) { Remove-Item -LiteralPath (Join-Path $script:Root $file) -Force -ErrorAction SilentlyContinue }
    Write-Log "Removed $($entry.runner_name) from $Login (runner count lowered)"
}
# Register, start and retire this organization's runners to match runner_count.
function Reconcile-Runners([string]$Id, [string]$Login, [int]$Count) {
    for ($slot = 1; $slot -le $Count; $slot++) {
        $key = if ($slot -eq 1) { $Id } else { "$Id.$slot" }
        Reconcile-Organization $key $Login
        # Start each runner now; with many organizations and a slow network, waiting
        # for the whole pass would leave registered runners offline for minutes.
        if ($script:Supervising) {
            try { Start-Worker $key $Login } catch { Write-Log "Organization ${Login}: runner start failed: $($_.Exception.Message)" }
        }
    }
    foreach ($key in @((Get-State).Keys | Where-Object { $_.StartsWith("$Id.") -and [int]$_.Split('.')[1] -gt $Count })) { Remove-ExtraRunner $key $Login }
}
function Invoke-Reconcile {
    # API failure must not be interpreted as an empty membership list.
    $pages = Invoke-GitHubApi 'user/memberships/orgs?state=active&per_page=100' -Paginate
    $desired = @{}
    foreach ($page in @($pages)) {
        foreach ($member in @($page)) {
            if ($member.state -ne 'active') { continue }
            $login = $member.organization.login
            if (@($script:Settings.organizations).Count -and $login -notin $script:Settings.organizations) { continue }
            $desired["$($member.organization.id)"] = $login
        }
    }
    $runnerCount = Get-RunnerCount
    foreach ($id in @($desired.Keys)) {
        $backoff = Join-Path $script:Root "conf\backoff\$id.json"
        $previous = Read-Json $backoff
        if ($null -ne $previous -and [DateTime]::UtcNow.Ticks -lt [long]$previous.after) { continue }
        try {
            Reconcile-Runners $id $desired[$id] $runnerCount
            if ($null -ne $previous) { Remove-Item -LiteralPath $backoff -Force; Write-Log "Organization $($desired[$id]): reconciliation recovered" }
        } catch {
            # Organizations without runner permission (or with persistent errors) back off
            # exponentially from poll_seconds to one hour instead of failing every poll.
            $count = if ($null -ne $previous) { [int]$previous.count + 1 } else { 1 }
            $delay = [Math]::Min(3600, $script:PollSeconds * [Math]::Pow(2, [Math]::Min($count - 1, 12)))
            Write-Json $backoff @{ after=[DateTime]::UtcNow.AddSeconds($delay).Ticks; count=$count }
            Write-Log "Organization $($desired[$id]): $($_.Exception.Message) (attempt $count; next retry in $([int]$delay)s)"
        }
    }
    $state = Get-State
    foreach ($id in @($state.Keys)) {
        $organizationId = $id.Split('.')[0]
        if (-not $desired.ContainsKey($organizationId)) {
            # Already deactivated: nothing to stop and nothing new to log.
            if ($state[$id].active -eq $false) { continue }
            Remove-Item -LiteralPath (Join-Path $script:Root "conf\backoff\$organizationId.json") -Force -ErrorAction SilentlyContinue
            Stop-Worker $id
            $state[$id] | Add-Member -NotePropertyName active -NotePropertyValue $false -Force
            Save-State $state
            Write-Log "Stopped organization $id; local data retained"
        }
    }
}
# A ghr config --data-dir change takes the registered runners along. If they cannot move,
# reconciliation registers them again in the new directory under the same numbers.
function Move-Runners {
    $target = Join-Path $script:WorkDir 'runners'
    # ghr config --data-dir prepares an empty runners directory there.
    if ($script:RunnersDir -ne $target -and (Test-Path -LiteralPath $script:RunnersDir) -and (Test-Path -LiteralPath $target) -and -not @(Get-ChildItem -Force -LiteralPath $target).Count) { Remove-Item -LiteralPath $target }
    if ($script:RunnersDir -ne $target -and (Test-Path -LiteralPath $script:RunnersDir) -and -not (Test-Path -LiteralPath $target)) {
        try { Move-Item -LiteralPath $script:RunnersDir -Destination $target; Write-Log "Moved runners from $script:RunnersDir to $target" }
        catch { Write-Log "Cannot move $script:RunnersDir to ${target}; the runners register again there: $($_.Exception.Message)" }
    }
    $script:RunnersDir = $target
}
# Jobs run as LocalService, whose profile is on the system drive. Their home, application
# data and temporary files stay with the runners instead, since build caches (Gradle,
# Android SDKs, npm, NuGet) grow to many gigabytes. Java and .NET ask Windows for the
# profile instead of reading these variables, hence the Gradle, Android and NuGet ones.
function Set-JobHome {
    $jobHome = Join-Path $script:RunnersDir '.home'
    $roaming = Join-Path $jobHome 'AppData\Roaming'; $local = Join-Path $jobHome 'AppData\Local'; $temporary = Join-Path $local 'Temp'
    New-Item -ItemType Directory -Force -Path $roaming, $temporary | Out-Null
    $env:USERPROFILE = $jobHome; $env:HOME = $jobHome; $env:APPDATA = $roaming; $env:LOCALAPPDATA = $local
    $env:TEMP = $temporary; $env:TMP = $temporary
    $env:GRADLE_USER_HOME = Join-Path $jobHome '.gradle'; $env:ANDROID_USER_HOME = Join-Path $jobHome '.android'
    $env:NUGET_PACKAGES = Join-Path $jobHome '.nuget\packages'
    $env:PATH = Get-JobPath $script:Root $env:PATH
}
# Job tools from install.ps1 (Node.js, gh.exe, MinGW-w64 gcc) come first on the jobs' PATH,
# as on GitHub-hosted runners; entries already present are not repeated.
function Get-JobPath([string]$Root, [string]$Path) {
    $tools = Join-Path $Root 'bin\tools'
    $first = @((Join-Path $tools 'node'), $tools, (Join-Path $tools 'mingw64\bin'))
    $rest = @($Path -split ';' | Where-Object { $_ -and $first -notcontains $_.TrimEnd('\') })
    return (@($first) + $rest) -join ';'
}
function Invoke-Supervisor {
    if (Test-Path (Join-Path $script:Root 'conf\stopped')) { return }
    $lock = [IO.File]::Open((Join-Path $script:Root 'conf\service.lock'), 'OpenOrCreate', 'ReadWrite', 'None')
    try {
        Record-Process (Join-Path $script:Root 'conf\manager.json') ([Diagnostics.Process]::GetCurrentProcess())
        Move-Runners
        Set-JobHome
        Write-AtomicText (Join-Path $script:Root 'conf\active-work-dir') $script:WorkDir
        # Every work directory used is remembered, so uninstall can clean all of them.
        $history = Join-Path $script:Root 'conf\work-dirs'
        if (-not (Test-Path -LiteralPath $history) -or @(Get-Content -Encoding UTF8 -LiteralPath $history) -notcontains $script:WorkDir) { Add-Content -Encoding UTF8 -LiteralPath $history -Value $script:WorkDir }
        foreach ($folder in @('workers','children')) { Get-ChildItem (Join-Path $script:Root "conf\$folder") -Filter *.json | ForEach-Object { Stop-Record $_.FullName } }
        Write-Log "Started PowerShell supervisor $script:Prefix"
        $script:Supervising = $true
        $next = [DateTime]::MinValue; $applied = $null
        while (-not (Test-Path (Join-Path $script:Root 'conf\stopped'))) {
            Ensure-Workers
            # ghr runner --add/--sub takes effect without waiting for the next poll.
            $count = try { Get-RunnerCount } catch { $applied }
            if ([DateTime]::UtcNow -ge $next -or $count -ne $applied) {
                $applied = $count
                try { Invoke-Reconcile } catch { Write-Log "Discovery failed; retaining current runners: $($_.Exception.Message)" }
                $next = [DateTime]::UtcNow.AddSeconds($script:PollSeconds)
            }
            Ensure-Workers
            Start-Sleep -Seconds 5
        }
    } finally {
        foreach ($folder in @('workers','children')) { Get-ChildItem (Join-Path $script:Root "conf\$folder") -Filter *.json | ForEach-Object { Stop-Record $_.FullName } }
        $lock.Dispose()
        Remove-Item (Join-Path $script:Root 'conf\manager.json') -Force -ErrorAction SilentlyContinue
    }
}
if ($Mode -eq 'Stop') {
    # Needs only the PID records, so the installer can stop the processes with this new
    # script instead of executing the installed copy.
    Stop-StateProcesses (Join-Path $script:Root 'conf')
} elseif ($Mode -ne 'Library') {
    Initialize-Manager
    switch ($Mode) {
        'Serve' { Invoke-Supervisor }
        'Worker' { & (Join-Path $script:Root 'bin\runner.ps1') -Root $script:Root -OrgId $OrgId }
        'Prepare' { Ensure-Package }
        'Once' { Invoke-Reconcile }
    }
}

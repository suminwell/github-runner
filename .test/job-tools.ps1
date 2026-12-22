$ErrorActionPreference = 'Stop'
# Windows job tools: the Node.js build pinned in node-shasums.txt and the pinned MinGW-w64
# gcc go to bin\tools, verified by SHA-256, and service.ps1 lists them first on the jobs'
# PATH. Downloads are replaced by a recorder; nothing outside the fixture changes.
$repo = Split-Path $PSScriptRoot -Parent
$fixture = Join-Path ([IO.Path]::GetTempPath()) ('runner-job-tools-' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $fixture | Out-Null
$success = $false
function Assert($Condition, [string]$Message) { if (-not $Condition) { throw "Assertion failed: $Message" } }
function Import-ScriptFunction([string]$Path, [string[]]$Names) {
    $tokens = $null; $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tokens, [ref]$errors)
    Assert ($errors.Count -eq 0) "syntax of $Path"
    foreach ($name in $Names) {
        $definition = $ast.Find({param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name}, $false)
        Assert ($null -ne $definition) "function $name in $Path"
        . ([scriptblock]::Create($definition.Extent.Text))
    }
}
try {
    . Import-ScriptFunction (Join-Path $repo 'windows/install.ps1') @('Get-ToolRegion','Install-VerifiedArchive','Test-ToolPin','Install-JobNode','Install-JobToolchain')
    . Import-ScriptFunction (Join-Path $repo 'windows/service.ps1') @('Get-JobPath')
    $script:ToolPinFile = '.local-github-runner-pin'
    function Write-Step([string]$Message) {}
    $script:downloads = New-Object System.Collections.Generic.List[string]
    $script:served = $null
    function Invoke-WebRequest {
        param([Parameter(Position = 0)][string]$Uri, [switch]$UseBasicParsing, [int]$TimeoutSec, [string]$OutFile, [string]$Method)
        if (-not $OutFile) { throw "unexpected request $Uri" }
        $script:downloads.Add($Uri); Copy-Item -LiteralPath $script:served -Destination $OutFile
    }
    # A zip whose single top folder holds File (a path below it), like the real archives.
    function New-ToolArchive([string]$Top, [string]$File) {
        $staging = Join-Path $fixture ('archive-' + [Guid]::NewGuid().ToString('N'))
        $path = Join-Path (Join-Path $staging $Top) $File
        New-Item -ItemType Directory -Path (Split-Path $path -Parent) -Force | Out-Null
        Set-Content -LiteralPath $path -Value 'stand-in' -Encoding ASCII
        $zip = "$staging.zip"
        Compress-Archive -Path (Join-Path $staging $Top) -DestinationPath $zip
        return $zip
    }
    function Get-Sha256([string]$Path) { return (Get-FileHash $Path -Algorithm SHA256).Hash.ToLowerInvariant() }

    $bin = Join-Path $fixture 'install\bin'
    New-Item -ItemType Directory -Path (Join-Path $bin 'tools') -Force | Out-Null
    $version = 'v22.24.0'
    $script:served = New-ToolArchive "node-$version-win-x64" 'node.exe'
    $x64 = Get-Sha256 $script:served
    $pins = Join-Path $bin 'node-shasums.txt'
    Set-Content -LiteralPath $pins -Encoding ASCII -Value @("$x64  node-$version-win-x64.zip", (('0' * 64) + "  node-$version-win-arm64.zip"))
    $node = Join-Path $bin 'tools\node'

    # Pinned download, archive folder in place, pin recorded.
    $env:LOCAL_RUNNER_REGION = 'global'
    Install-JobNode $bin 'x64'
    Assert ($script:downloads[0] -eq "https://nodejs.org/dist/$version/node-$version-win-x64.zip") 'official Node.js URL'
    Assert (Test-Path -LiteralPath (Join-Path $node 'node.exe')) 'node.exe installed'
    Assert ((Get-Content -LiteralPath (Join-Path $node $script:ToolPinFile)) -eq $x64) 'pin recorded'
    # The same pin is kept without a download.
    $script:downloads.Clear(); Install-JobNode $bin 'x64'
    Assert ($script:downloads.Count -eq 0) 'installed pin skips the download'
    # Mainland China downloads the same bytes from npmmirror.
    $env:LOCAL_RUNNER_REGION = 'cn'
    Remove-Item -LiteralPath (Join-Path $node $script:ToolPinFile) -Force
    Install-JobNode $bin 'x64'
    Assert ($script:downloads[0] -eq "https://npmmirror.com/mirrors/node/$version/node-$version-win-x64.zip") 'npmmirror URL'
    $env:LOCAL_RUNNER_REGION = 'global'
    # A changed archive is refused and leaves the installed build alone.
    Set-Content -LiteralPath (Join-Path $node $script:ToolPinFile) -Value 'previous' -Encoding ASCII
    Add-Content -LiteralPath $script:served -Value 'tampered'
    $failed = $false; try { Install-JobNode $bin 'x64' } catch { $failed = $_.Exception.Message -like 'SHA-256 mismatch*' }
    Assert $failed 'tampered archive refused'
    Assert ((Get-Content -LiteralPath (Join-Path $node $script:ToolPinFile)) -eq 'previous') 'installed build kept'
    # Arm64 uses its own pin; a missing pin is an error, never an unverified download.
    $script:downloads.Clear(); $failed = $false
    try { Install-JobNode $bin 'arm64' } catch { $failed = $true }
    Assert ($failed -and $script:downloads[0] -like "*/node-$version-win-arm64.zip") 'arm64 pin used'
    Set-Content -LiteralPath $pins -Encoding ASCII -Value "$x64  node-$version-win-x64.zip"
    $script:downloads.Clear(); $failed = $false
    try { Install-JobNode $bin 'arm64' } catch { $failed = $_.Exception.Message -like '*pin is missing*' }
    Assert ($failed -and $script:downloads.Count -eq 0) 'missing pin refused before any download'

    # MinGW-w64: the pinned archive's mingw64 folder; nothing on Arm.
    $script:served = New-ToolArchive 'mingw64' 'bin\gcc.exe'
    $script:MinGwUrl = 'https://example.invalid/mingw.zip'; $script:MinGwSha256 = Get-Sha256 $script:served
    $script:downloads.Clear(); Install-JobToolchain $bin 'x64'
    Assert ($script:downloads[0] -eq $script:MinGwUrl) 'MinGW URL'
    Assert (Test-Path -LiteralPath (Join-Path $bin 'tools\mingw64\bin\gcc.exe')) 'gcc.exe installed'
    $script:downloads.Clear(); Install-JobToolchain $bin 'x64'; Install-JobToolchain $bin 'arm64'
    Assert ($script:downloads.Count -eq 0) 'MinGW kept, none on Arm'

    # The jobs' PATH: tools first, existing entries not repeated.
    $root = Join-Path $fixture 'install'; $tools = Join-Path $root 'bin\tools'
    $expected = @((Join-Path $tools 'node'), $tools, (Join-Path $tools 'mingw64\bin'), 'C:\Windows\system32', 'C:\Git\cmd') -join ';'
    Assert ((Get-JobPath $root 'C:\Windows\system32;C:\Git\cmd') -eq $expected) 'tools ahead of PATH'
    Assert ((Get-JobPath $root (Get-JobPath $root 'C:\Windows\system32;C:\Git\cmd')) -eq $expected) 'tools not repeated'

    # On Windows, an installed tool inherits the installation's ACL, so LocalService can run it.
    if ($env:OS -eq 'Windows_NT') {
        $installRoot = Join-Path $fixture 'acl'
        $aclBin = Join-Path $installRoot 'bin'
        New-Item -ItemType Directory -Path (Join-Path $aclBin 'tools') -Force | Out-Null
        $acl = New-Object Security.AccessControl.DirectorySecurity
        $acl.SetAccessRuleProtection($true, $false)
        foreach ($sid in @('S-1-5-18','S-1-5-32-544',[Security.Principal.WindowsIdentity]::GetCurrent().User.Value)) {
            $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule((New-Object Security.Principal.SecurityIdentifier($sid)), 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow')))
        }
        $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule((New-Object Security.Principal.SecurityIdentifier('S-1-5-19')), 'ReadAndExecute', 'ContainerInherit,ObjectInherit', 'None', 'Allow')))
        Set-Acl -LiteralPath $installRoot -AclObject $acl
        $script:served = New-ToolArchive "node-$version-win-x64" 'node.exe'
        Set-Content -LiteralPath (Join-Path $aclBin 'node-shasums.txt') -Encoding ASCII -Value "$(Get-Sha256 $script:served)  node-$version-win-x64.zip"
        Install-JobNode $aclBin 'x64'
        $rules = (Get-Acl -LiteralPath (Join-Path $aclBin 'tools\node\node.exe')).Access | Where-Object {
            $_.IdentityReference.Translate([Security.Principal.SecurityIdentifier]).Value -eq 'S-1-5-19' -and ($_.FileSystemRights -band [Security.AccessControl.FileSystemRights]::ReadAndExecute) -eq [Security.AccessControl.FileSystemRights]::ReadAndExecute
        }
        Assert (@($rules).Count -gt 0) 'LocalService can read and run node.exe'
    }
    $success = $true
    Write-Output 'PASS Windows job tools: pinned Node.js, MinGW-w64 gcc, PATH order and ACL'
} finally {
    $env:LOCAL_RUNNER_REGION = $null
    if ($success) { Remove-Item -LiteralPath $fixture -Recurse -Force -ErrorAction SilentlyContinue }
    else { Write-Output "Retained fixture: $fixture" }
}

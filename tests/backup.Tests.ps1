#requires -Version 5.1
# Exercises the pipeline with a simulated 1C process and in-memory Astra storage.
$ErrorActionPreference = 'Stop'
$project = Split-Path -Parent $PSScriptRoot
$work = Join-Path ([IO.Path]::GetTempPath()) "Backup 1C test $([guid]::NewGuid())"
[void][IO.Directory]::CreateDirectory($work)
$test = @{}
$test.config = [pscustomobject]@{
    TempBackupFolder = $work; InfoBase = (Join-Path $work 'Base one')
    InfoBase2 = (Join-Path $work 'Base two'); SecureCredentialPath = $work
    AddressSFTP = 'astra.example.test'; PortSFTP = 22; FolderSFTP = '/backup'
    NumberOfCopy = 1; ArchiveNamespace = 'test01'; '1cv8exe' = (Join-Path $work '1C program.exe')
    KnownHostsFile = (Join-Path $work 'known_hosts')
}
$test.repo = @{}
$test.dumpCalls = 0
$test.uploadCalls = 0
$test.failDump = $false
$test.failUpload = $false
$test.failOnce = $false
$test.closed = 0
$test.events = @()

function Assert-BackupTest {
    param([bool]$Condition, [string]$Message)
    if (!$Condition) { throw $Message }
}

function Get-ItemProperty {
    param([string]$LiteralPath)
    return $test.config
}
function Import-Clixml {
    param([string]$LiteralPath)
    return $credential
}
function Import-Module {
    param([string]$Name, [switch]$PassThru)
    [pscustomobject]@{ Version = [version]'3.2.4' }
}
function Get-Command {
    [CmdletBinding()]
    param([string[]]$Name, [string]$Module)
    if ($Module -and $Name[0] -eq 'New-SFTPSession') {
        return [pscustomobject]@{ Parameters = @{ KnownHost = $true; ErrorOnUntrusted = $true } }
    }
    Microsoft.PowerShell.Core\Get-Command -Name $Name -ErrorAction SilentlyContinue
}
function Get-SSHOpenSSHKnownHost {
    param([string]$LocalFile)
    return 'pinned'
}
function New-SFTPSession {
    param($ComputerName, $Port, $Credential, $ConnectionTimeout, $OperationTimeout, $KnownHost,
        [switch]$ErrorOnUntrusted)
    Assert-BackupTest ($ComputerName -eq 'astra.example.test' -and $ErrorOnUntrusted -and
        $KnownHost -eq 'pinned') 'Connection must use the name and explicit host pin.'
    return 'session'
}
function Remove-SFTPSession {
    param($SFTPSession)
    $test.closed++
}
function Test-SFTPPath {
    param($SFTPSession, $Path)
    return $test.repo.ContainsKey($Path)
}
function Set-SFTPItem {
    param($SFTPSession, $Path, $Destination, [switch]$Force)
    $test.uploadCalls++
    Assert-BackupTest ($Path.EndsWith('.zip.partial')) 'Unexpected upload source.'
    $remote = "$Destination/$([IO.Path]::GetFileName($Path))"
    $test.repo[$remote] = 1
    if ($test.failUpload -or $test.failOnce) {
        $test.failOnce = $false
        throw 'Simulated disconnect'
    }
    $test.repo[$remote] = (Get-Item -LiteralPath $Path).Length
}
function Move-SFTPItem {
    param($SFTPSession, $Path, $Destination)
    $test.repo[$Destination] = $test.repo[$Path]
    $test.repo.Remove($Path)
}
function Get-SFTPPathAttribute {
    param($SFTPSession, $Path)
    return [pscustomobject]@{ IsRegularFile = $true; Size = $test.repo[$Path] }
}
function Get-SFTPChildItem {
    param($SFTPSession, $Path)
    foreach ($key in $test.repo.Keys) {
        [pscustomobject]@{ IsDirectory = $false; IsSymbolicLink = $false; FullName = $key
            Name = ($key -split '/')[-1] }
    }
}
function Remove-SFTPItem {
    param($SFTPSession, $Path)
    $test.repo.Remove($Path)
}
function Start-Sleep {}
function Write-EventLog {
    param($LogName, $Source, $EntryType, $EventId, $Message)
    $test.events += $EventId
}
function Start-Process {
    param($FilePath, $ArgumentList, [switch]$PassThru, $WindowStyle)
    $test.dumpCalls++
    $failure = $test.failDump -and $ArgumentList -match 'Base two"'
    Assert-BackupTest ($FilePath -eq $test.config.'1cv8exe' -and
        $ArgumentList -match '/F"[^"]+Base (one|two)"' -and
        $ArgumentList -match '/P"fake secret"') 'Incorrect quoting for 1C.'
    Assert-BackupTest ($ArgumentList -match '/DumpIB"([^"]+)" /Out"([^"]+)"') 'Invalid output arguments.'
    $dump, $log = $Matches[1], $Matches[2]
    if ($failure) { [IO.File]::WriteAllText($log, 'could not obtain exclusive access') }
    else {
        [IO.File]::WriteAllText($dump, 'test dump content')
        [IO.File]::WriteAllText($log, 'ok')
    }
    $process = [pscustomobject]@{ ExitCode = [int]$failure }
    Add-Member -InputObject $process -MemberType ScriptMethod -Name WaitForExit -Value { return $true }
    Add-Member -InputObject $process -MemberType ScriptMethod -Name Dispose -Value {}
    return $process
}

try {
    foreach ($base in @($test.config.InfoBase, $test.config.InfoBase2)) {
        [void][IO.Directory]::CreateDirectory($base)
        [IO.File]::WriteAllText((Join-Path $base '1Cv8.1CD'), 'test')
    }
    [IO.File]::WriteAllText($test.config.'1cv8exe', 'fake')
    [IO.File]::WriteAllText($test.config.KnownHostsFile, 'fake')
    $credential = [pscredential]::new('test user', (ConvertTo-SecureString 'fake secret' -AsPlainText -Force))

    # Substitute just the TCP probe. All SFTP operations and 1C launch are mocked above.
    $source = Get-Content -LiteralPath (Join-Path $project 'backup.ps1') -Raw
    $source = $source.Replace('$runId = [guid]', "function Test-AstraPort { return 'ready' }" + [Environment]::NewLine + '$runId = [guid]')
    $scriptPath = Join-Path $work 'backup.ps1'
    Set-Content -LiteralPath $scriptPath -Value $source -Encoding UTF8
    Copy-Item -LiteralPath (Join-Path $project 'backup-common.ps1') -Destination $work
    & $scriptPath -ValidateOnly
    Assert-BackupTest ($LASTEXITCODE -eq 0 -and !$test.dumpCalls) 'Validation performed a dump or failed.'
    $held = [IO.File]::Open((Join-Path $work 'backup.lock'), 'Open', 'ReadWrite', 'None')
    try {
        & $scriptPath
        Assert-BackupTest ($LASTEXITCODE -eq 2 -and !$test.dumpCalls) 'Concurrent invocation was not rejected.'
    } finally { $held.Dispose() }
    $old = '/backup/test01-base1-20000101T000000Z-00000000000000000000000000000000.zip'
    $legacy = '/backup/2020-01-01_backup.zip'
    $test.repo[$old] = 3
    $test.repo[$legacy] = 3

    $test.failDump = $true
    & $scriptPath
    Assert-BackupTest ($LASTEXITCODE -eq 1 -and $test.dumpCalls -eq 2 -and $test.repo.ContainsKey($old)) 'Dump failure lost an old archive or skipped a base.'
    $statePath = Join-Path $work 'state.json'
    $state = Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json
    Assert-BackupTest ($state.Status -eq 'error' -and $state.Bases[1].Error -like '*exclusive*' -and
        (Test-Path -LiteralPath $state.Bases[1].DumpLog)) 'Dump failure state or log missing.'

    $test.failDump = $false
    $test.failUpload = $true
    $test.uploadCalls = 0
    & $scriptPath
    Assert-BackupTest ($LASTEXITCODE -eq 1 -and $test.uploadCalls -eq 6 -and $test.dumpCalls -eq 4) 'Upload retry repeated the dump or failed to retry.'
    Assert-BackupTest ($test.repo.ContainsKey($old) -and $test.repo.ContainsKey($legacy) -and
        @(Get-ChildItem -LiteralPath $work -Filter '*.zip.partial').Count -eq 2) 'Failed upload lost a local or old archive.'

    $test.failUpload = $false
    $test.failOnce = $true
    & $scriptPath
    $state = Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json
    Assert-BackupTest ($LASTEXITCODE -eq 0 -and $test.dumpCalls -eq 6 -and
        $state.Status -eq 'confirmed' -and $state.LastSuccessUtc -and $state.Bases[1].Archive) 'Success state missing.'
    Assert-BackupTest (!$test.repo.ContainsKey($old) -and $test.repo.ContainsKey($legacy) -and
        $test.closed -eq 12 -and $test.events.Count -eq 2) 'Rotation, session closure or event count incorrect.'
    Assert-BackupTest (!(Select-String -LiteralPath (Join-Path $work 'backup.log') -Pattern 'fake secret|\s/P"' -Quiet)) 'Password or command line entered the log.'
    Write-Host 'Backup regression checks passed.'
} finally {
    $target = [IO.Path]::GetFullPath($work)
    if ([IO.Path]::GetDirectoryName($target) -eq [IO.Path]::GetTempPath().TrimEnd('\') -and
            [IO.Path]::GetFileName($target) -like 'Backup 1C test *') {
        Remove-Item -LiteralPath $target -Recurse -Force
    }
}

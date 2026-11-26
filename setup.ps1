#requires -Version 5.1
<#
.SYNOPSIS
Updates the backup configuration and registers one password-logon Windows task.
.PARAMETER Settings
Registry overrides. Existing InfoBase, credentials and other settings are reused by default.
Use InfoBase2 with an empty string to clear the optional second path.
.PARAMETER TaskCredential
Windows account and password for Task Scheduler. This account must own the CLIXML credentials.
.PARAMETER HostPublicKeyFile
Public key copied from the Astra console through a trusted channel.
.PARAMETER HostFingerprint
Independently checked SHA256 fingerprint from the Astra console. Required with HostPublicKeyFile.
.PARAMETER StartupDelaySeconds
Delay after the boot trigger. Defaults to 60 seconds.
.PARAMETER EnableAtStartup
Registers the trigger after acceptance. Without this switch the task can run on demand.
.PARAMETER ValidationOnly
Makes the on-demand task run the access checks instead of a backup.
.PARAMETER CredentialFolder
Exports CLIXML as the current Windows user and performs no administrative setup.
#>
[CmdletBinding(DefaultParameterSetName = 'Task')]
param(
    [Parameter(ParameterSetName = 'Task')][hashtable]$Settings = @{},
    [Parameter(Mandatory, ParameterSetName = 'Task')][pscredential]$TaskCredential,
    [Parameter(ParameterSetName = 'Task')][string]$HostPublicKeyFile,
    [Parameter(ParameterSetName = 'Task')][string]$HostFingerprint,
    [Parameter(ParameterSetName = 'Task')][ValidateRange(0, 3600)][int]$StartupDelaySeconds = 60,
    [Parameter(ParameterSetName = 'Task')][switch]$EnableAtStartup,
    [Parameter(ParameterSetName = 'Task')][switch]$ValidationOnly,
    [Parameter(Mandatory, ParameterSetName = 'Credentials')][string]$CredentialFolder
)

$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\backup-common.ps1"

if ($PSCmdlet.ParameterSetName -eq 'Credentials') {
    $folder = (Get-Item -LiteralPath $CredentialFolder).FullName
    Get-Credential -Message '1C credentials' | Export-Clixml -LiteralPath (Join-Path $folder '1c.xml')
    Get-Credential -Message 'Astra SFTP credentials' | Export-Clixml -LiteralPath (Join-Path $folder 'sftp.xml')
    return
}

$principal = [Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
if (!$principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'Run task setup from an elevated Windows PowerShell console.'
}
if ($ValidationOnly -and $EnableAtStartup) { throw 'Validation is on demand.' }

$taskName = 'Backup 1C to Astra'
$existingTask = Get-ScheduledTask | Where-Object { $_.TaskPath -eq '\' -and $_.TaskName -eq $taskName }
if ($existingTask -and $existingTask.State -in @('Running', 'Queued')) { throw 'Wait for the current task to finish.' }

$config = @{}
$allowed = @('1cv8exe', 'InfoBase', 'InfoBase2', 'TempBackupFolder', 'SecureCredentialPath',
    'AddressSFTP', 'PortSFTP', 'FolderSFTP', 'NumberOfCopy', 'ArchiveNamespace', 'KnownHostsFile',
    'WolMac', 'WolBroadcast', 'WolPort', 'WolWaitSeconds', 'DumpTimeoutSeconds')
foreach ($path in @($legacyRegistryPath, $registryPath)) {
    if (!(Test-Path -LiteralPath $path)) { continue }
    $existing = Get-ItemProperty -LiteralPath $path
    foreach ($key in $allowed) {
        $property = $existing.PSObject.Properties[$key]
        if ($property) { $config[$key] = $property.Value }
    }
}
foreach ($key in $Settings.Keys) {
    if ($key -notin $allowed) { throw "Unknown setting $key" }
    $config[$key] = $Settings[$key]
}
foreach ($key in @('1cv8exe', 'InfoBase', 'TempBackupFolder', 'SecureCredentialPath',
        'AddressSFTP', 'PortSFTP', 'FolderSFTP', 'NumberOfCopy', 'ArchiveNamespace', 'KnownHostsFile')) {
    if ([string]::IsNullOrWhiteSpace($config[$key])) { throw "Configure $key." }
}
foreach ($key in @('1cv8exe', 'InfoBase', 'InfoBase2', 'TempBackupFolder', 'SecureCredentialPath', 'KnownHostsFile')) {
    if ($config[$key] -and $config[$key] -notmatch '^(?:[a-zA-Z]:\\|\\\\[^\\]+\\[^\\]+)') {
        throw "Use an absolute local or UNC path for $key."
    }
}
if ($config.TempBackupFolder -notmatch '^[a-zA-Z]:\\') { throw 'TempBackupFolder must be local.' }
if ([Uri]::CheckHostName($config.AddressSFTP) -ne 'Dns' -or $config.AddressSFTP -notlike '*.*' -or
        $config.AddressSFTP -cne $config.AddressSFTP.ToLowerInvariant()) { throw 'Use a lowercase FQDN or .local hostname.' }
if ($config.ArchiveNamespace -cnotmatch '^[a-z0-9][a-z0-9-]{1,39}$' -or $config.FolderSFTP -notlike '/*') {
    throw 'Configure a stable archive namespace and an absolute SFTP folder.'
}
foreach ($range in @(
        @{ Key = 'PortSFTP'; Min = 1; Max = 65535 }, @{ Key = 'NumberOfCopy'; Min = 1; Max = 10000 },
        @{ Key = 'WolPort'; Min = 1; Max = 65535 }, @{ Key = 'WolWaitSeconds'; Min = 1; Max = 1800 },
        @{ Key = 'DumpTimeoutSeconds'; Min = 1; Max = 7200 })) {
    if ($config.ContainsKey($range.Key) -and [int]$config[$range.Key] -notin ($range.Min..$range.Max)) {
        throw "Out-of-range setting $($range.Key)."
    }
}
if ($config['WolMac'] -or $config['WolBroadcast']) {
    $ip = [Net.IPAddress]::None
    if (($config['WolMac'] -replace '[:-]', '') -notmatch '^[a-fA-F0-9]{12}$' -or
            ![Net.IPAddress]::TryParse($config['WolBroadcast'], [ref]$ip) -or
            $ip.AddressFamily -ne [Net.Sockets.AddressFamily]::InterNetwork) {
        throw 'Configure the wired MAC and IPv4 subnet broadcast together.'
    }
}
Get-Item -LiteralPath $config.TempBackupFolder, $config.SecureCredentialPath | Out-Null

if (($HostPublicKeyFile -and !$HostFingerprint) -or ($HostFingerprint -and !$HostPublicKeyFile)) {
    throw 'Supply both the Astra public key file and independently checked fingerprint.'
}
$knownLine = $null
if ($HostPublicKeyFile) {
    $parts = (Get-Content -LiteralPath $HostPublicKeyFile -Raw).Trim() -split '\s+'
    if ($parts.Count -lt 2 -or $parts[0] -notin @('ssh-ed25519', 'ecdsa-sha2-nistp256', 'ssh-rsa')) {
        throw 'Expected an OpenSSH public host key.'
    }
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $hash = $sha.ComputeHash([Convert]::FromBase64String($parts[1]))
        $actual = 'SHA256:' + [Convert]::ToBase64String($hash).TrimEnd('=')
    } finally { $sha.Dispose() }
    if ($actual -cne $HostFingerprint) { throw 'Astra host key fingerprint mismatch.' }
    $knownLine = "$($config.AddressSFTP) $($parts[0]) $($parts[1])"
} else {
    $entries = @(Get-Content -LiteralPath $config.KnownHostsFile | Where-Object { $_.Trim() })
    if ($entries.Count -ne 1 -or $entries[0] -cnotmatch ('^' + [regex]::Escape($config.AddressSFTP) + ' ')) {
        throw 'Provide a verified host key for the configured Astra name.'
    }
}

if (!(Get-Module Posh-SSH -ListAvailable)) { Install-Module Posh-SSH -Scope AllUsers }
$sftp = Import-BackupSftp
Write-Host "Posh-SSH $($sftp.Version)"
if (![Diagnostics.EventLog]::SourceExists($eventSource)) {
    New-EventLog -LogName Application -Source $eventSource
}
if ($knownLine) { Set-Content -LiteralPath $config.KnownHostsFile -Value $knownLine -Encoding ASCII }
if (!(Test-Path -LiteralPath $registryPath)) { New-Item -Path $registryPath | Out-Null }
foreach ($key in $config.Keys) {
    New-ItemProperty -LiteralPath $registryPath -Name $key -Value ([string]$config[$key]) -PropertyType String -Force | Out-Null
}

$engine = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$script = Join-Path $PSScriptRoot 'backup.ps1'
$arguments = '-NoProfile -NonInteractive -File "' + $script + '"'
if ($ValidationOnly) { $arguments += ' -ValidateOnly' }
$action = New-ScheduledTaskAction -Execute $engine -Argument $arguments -WorkingDirectory $PSScriptRoot
$taskOptions = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Hours 6) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
$registration = @{ TaskName = $taskName; TaskPath = '\'; Action = $action; Settings = $taskOptions; Force = $true }
if ($EnableAtStartup) {
    $trigger = New-ScheduledTaskTrigger -AtStartup
    $trigger.Delay = [Xml.XmlConvert]::ToString([TimeSpan]::FromSeconds($StartupDelaySeconds))
    $registration.Trigger = $trigger
}
Register-ScheduledTask @registration -User $TaskCredential.UserName -Password $TaskCredential.GetNetworkCredential().Password

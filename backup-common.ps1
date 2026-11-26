#requires -Version 5.1
Set-StrictMode -Version Latest

$legacyRegistryPath = 'HKLM:\Software\Backup_1C'
$registryPath = 'HKLM:\Software\Backup_1C_Managed'
$eventSource = 'Backup1C'

function Get-BackupSetting {
    param($Settings, [string]$Name, $Default)
    $property = $Settings.PSObject.Properties[$Name]
    if ($null -ne $property) { return $property.Value }
    return $Default
}

function Get-BackupBases {
    param($Settings)
    $bases = @([pscustomobject]@{ Id = 'base1'; Path = [string]$Settings.InfoBase })
    $second = Get-BackupSetting $Settings InfoBase2 ''
    if ($second) { $bases += [pscustomobject]@{ Id = 'base2'; Path = [string]$second } }
    if ($second -and $second.TrimEnd('\') -eq $Settings.InfoBase.TrimEnd('\')) {
        throw 'The configured base paths are identical.'
    }
    return $bases
}

function Import-BackupSftp {
    $module = Import-Module Posh-SSH -PassThru
    $session = Get-Command New-SFTPSession -Module Posh-SSH
    $store = Get-Command Get-SSHOpenSSHTrustedHostStore, Get-SSHOpenSSHKnownHost -ErrorAction SilentlyContinue |
        Select-Object -First 1
    $parameter = @('TrustedHostStore', 'KnownHost') |
        Where-Object { $session.Parameters.ContainsKey($_) } | Select-Object -First 1
    if (!$store -or !$parameter -or !$session.Parameters.ContainsKey('ErrorOnUntrusted')) {
        throw 'The installed Posh-SSH does not support the required host key checks.'
    }
    foreach ($command in @('Set-SFTPItem', 'Move-SFTPItem', 'Get-SFTPPathAttribute',
            'Get-SFTPChildItem', 'Remove-SFTPItem', 'Remove-SFTPSession', 'Test-SFTPPath')) {
        Get-Command $command -Module Posh-SSH | Out-Null
    }
    return @{ Version = $module.Version; Store = $store; Parameter = $parameter }
}

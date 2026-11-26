#requires -Version 5.1
<#
.SYNOPSIS
Runs one backup for each configured 1C database.
.PARAMETER ValidateOnly
Checks local access and authenticates to SFTP without dumping, waking or rotating.
#>
param([switch]$ValidateOnly)

$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\backup-common.ps1"

function Write-BackupLog {
    param([string]$Message)
    $line = '{0:o} {1} {2}' -f [DateTime]::UtcNow, $runId, $Message
    if ($logPath) { Add-Content -LiteralPath $logPath -Value $line -Encoding UTF8 }
    Write-Host $line
}

function Save-BackupState {
    $file = Join-Path $work 'state.json'
    $temporary = "$file.tmp"
    $state | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $temporary -Encoding UTF8
    if ([IO.File]::Exists($file)) { [IO.File]::Replace($temporary, $file, [NullString]::Value) }
    else { [IO.File]::Move($temporary, $file) }
}

function Set-BackupStage {
    param([string]$Stage)
    $record.Stage = $Stage
    Save-BackupState
    Write-BackupLog "$($record.Id) $Stage"
}

function Test-AstraPort {
    $lookup = [Net.Dns]::GetHostAddressesAsync($server)
    try {
        if (!$lookup.Wait(2000) -or !$lookup.Result.Count) { return 'name-resolution' }
    } catch { return 'name-resolution' }
    $tcp = New-Object Net.Sockets.TcpClient
    try {
        $connection = $tcp.ConnectAsync($server, $port)
        if ($connection.Wait(2000) -and $tcp.Connected) { return 'ready' }
    } catch {
        return 'tcp-port'
    } finally {
        $tcp.Dispose()
    }
    return 'tcp-port'
}

function Send-AstraWake {
    $mac = (Get-BackupSetting $settings WolMac '') -replace '[:-]', ''
    if ($mac -notmatch '^[0-9a-fA-F]{12}$') { throw 'Invalid Wake-on-LAN MAC.' }
    $broadcast = [Net.IPAddress]::Parse((Get-BackupSetting $settings WolBroadcast ''))
    if ($broadcast.AddressFamily -ne [Net.Sockets.AddressFamily]::InterNetwork) {
        throw 'Wake-on-LAN broadcast must be IPv4.'
    }
    [byte[]]$address = for ($i = 0; $i -lt 12; $i += 2) {
        [Convert]::ToByte($mac.Substring($i, 2), 16)
    }
    [byte[]]$packet = (@(255) * 6) + ($address * 16)
    $udp = New-Object Net.Sockets.UdpClient
    try {
        $udp.EnableBroadcast = $true
        $endpoint = [Net.IPEndPoint]::new($broadcast, [int](Get-BackupSetting $settings WolPort 9))
        [void]$udp.Send($packet, $packet.Length, $endpoint)
    } finally { $udp.Dispose() }
}

function Open-AstraSession {
    param([switch]$WaitForWake)
    $budget = if ($WaitForWake) { [int](Get-BackupSetting $settings WolWaitSeconds 120) } else { 0 }
    $watch = [Diagnostics.Stopwatch]::StartNew()
    $packets = 0
    $nextPacket = 0
    do {
        $connectivity = Test-AstraPort
        if ($connectivity -eq 'ready') {
            $parameters = @{
                ComputerName = $server; Port = $port; Credential = $sftpCredential
                ErrorOnUntrusted = $true; ConnectionTimeout = 10; OperationTimeout = 60
            }
            $parameters[$sftp.Parameter] = $trustedStore
            try {
                return New-SFTPSession @parameters
            } catch {
                $exception = $_.Exception
                while ($exception.InnerException) { $exception = $exception.InnerException }
                $type = $exception.GetType().Name
                if ($type -in @('SocketException', 'SshOperationTimeoutException', 'SshConnectionException')) {
                    throw "SFTP transport or SSH handshake failed: $type"
                }
                throw "SFTP session failed (authentication, host key or SSH handshake): $type"
            }
        }
        Write-BackupLog "Astra $connectivity"
        if ($watch.Elapsed.TotalSeconds -ge $budget) { break }
        if ((Get-BackupSetting $settings WolMac '') -and $packets -lt 3 -and
                $watch.Elapsed.TotalSeconds -ge $nextPacket) {
            Send-AstraWake
            $packets++
            $nextPacket = $watch.Elapsed.TotalSeconds + 25
            Write-BackupLog "Astra Wake-on-LAN packet $packets"
        }
        $remaining = $budget - $watch.Elapsed.TotalSeconds
        if ($remaining -gt 0) { Start-Sleep -Milliseconds ([int][Math]::Min(5000, $remaining * 1000)) }
    } while ($watch.Elapsed.TotalSeconds -lt $budget)
    throw "Astra unavailable: $connectivity"
}

function Invoke-DatabaseDump {
    param($Base, [string]$Dump, [string]$DumpLog)
    $password = $oneCCredential.GetNetworkCredential().Password
    # Escape a Windows argv value, including quotes and trailing backslashes.
    $arguments = foreach ($part in @($Base.Path, $oneCCredential.UserName, $password, $Dump, $DumpLog)) {
        '"' + (($part -replace '(\\*)"', '$1$1\"') -replace '(\\+)$', '$1$1') + '"'
    }
    $process = $null
    try {
        $process = Start-Process -FilePath $settings.'1cv8exe' -ArgumentList (
            'CONFIG /F{0} /N{1} /P{2} /DumpIB{3} /Out{4} /DisableStartupDialogs /DisableStartupMessages' -f $arguments
        ) -PassThru -WindowStyle Hidden
        if (!$process.WaitForExit([int](Get-BackupSetting $settings DumpTimeoutSeconds 1800) * 1000)) {
            try { $process.Kill() } catch [InvalidOperationException] {
                if (!$process.HasExited) { throw }
            }
            $process.WaitForExit(5000) | Out-Null
            throw '1C dump timeout. See the 1C dump log if available.'
        }
        if ($process.ExitCode -ne 0) { throw "1C exited with code $($process.ExitCode). See the 1C dump log." }
        if (!(Test-Path -LiteralPath $Dump -PathType Leaf) -or (Get-Item -LiteralPath $Dump).Length -eq 0) {
            throw '1C did not produce a nonempty dump. See the 1C dump log.'
        }
    } finally {
        if ($process) { $process.Dispose() }
    }
}

function Publish-BackupZip {
    param([string]$Partial, [string]$Name)
    $directory = $settings.FolderSFTP.TrimEnd('/')
    $remoteTemp = "$directory/$([IO.Path]::GetFileName($Partial))"
    $remoteZip = "$directory/$Name"
    $length = (Get-Item -LiteralPath $Partial).Length
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        $session = $null
        try {
            $session = Open-AstraSession -WaitForWake:($attempt -eq 1)
            # A disconnect after rename can hide a completed publication.
            if (!(Test-SFTPPath -SFTPSession $session -Path $remoteZip)) {
                Set-SFTPItem -SFTPSession $session -Path $Partial -Destination $settings.FolderSFTP -Force | Out-Null
                $uploaded = Get-SFTPPathAttribute -SFTPSession $session -Path $remoteTemp
                if (!$uploaded.IsRegularFile -or $uploaded.Size -ne $length) { throw 'Temporary archive size mismatch.' }
                Move-SFTPItem -SFTPSession $session -Path $remoteTemp -Destination $remoteZip | Out-Null
            }
            $published = Get-SFTPPathAttribute -SFTPSession $session -Path $remoteZip
            if (!$published.IsRegularFile -or $published.Size -ne $length) { throw 'Published archive size mismatch.' }
            return
        } catch {
            Write-BackupLog "$($record.Id) publish attempt=$attempt $($_.Exception.Message)"
            if ($attempt -eq 3 -or $_.Exception.Message -like 'SFTP session failed*' -or
                    ($attempt -eq 1 -and $_.Exception.Message -like 'Astra unavailable*')) { throw }
        } finally {
            if ($session) { Remove-SFTPSession -SFTPSession $session -ErrorAction SilentlyContinue | Out-Null }
        }
        Start-Sleep -Seconds 5
    }
}

function Invoke-BackupRotation {
    $session = Open-AstraSession
    try {
        $items = @(Get-SFTPChildItem -SFTPSession $session -Path $settings.FolderSFTP)
        $regularFiles = @($items | Where-Object { !$_.IsDirectory -and !$_.IsSymbolicLink })
        foreach ($record in $state.Bases) {
            if ($record.Archive -cnotin $regularFiles.Name) {
                throw 'A newly confirmed copy was not visible during rotation.'
            }
        }
        foreach ($base in $bases) {
            $prefix = [regex]::Escape("$namespace-$($base.Id)-")
            $current = ($state.Bases | Where-Object { $_.Id -eq $base.Id }).Archive
            $files = @($regularFiles | Where-Object {
                $_.Name -cne $current -and $_.Name -cmatch "^$prefix\d{8}T\d{6}Z-[0-9a-f]{32}\.zip$"
            } | Sort-Object Name -Descending)
            foreach ($file in ($files | Select-Object -Skip ($keep - 1))) {
                Remove-SFTPItem -SFTPSession $session -Path $file.FullName | Out-Null
                Write-BackupLog "$($base.Id) rotated $($file.Name)"
            }
        }
    } finally { Remove-SFTPSession -SFTPSession $session -ErrorAction SilentlyContinue | Out-Null }
}

$runId = [guid]::NewGuid().ToString('N')
$logPath = $null
$lock = $null
$state = $null
$stage = 'configuration'
try {
    $settings = Get-ItemProperty -LiteralPath $registryPath
    $work = (Get-Item -LiteralPath $settings.TempBackupFolder).FullName
    $stage = 'lock'
    try {
        $lock = [IO.File]::Open((Join-Path $work 'backup.lock'), 'OpenOrCreate', 'ReadWrite', 'None')
    } catch [IO.IOException] {
        if (($_.Exception.HResult -band 0xffff) -eq 32) { exit 2 }
        throw
    }
    $logPath = Join-Path $work 'backup.log'
    $stage = 'configuration'
    $bases = @(Get-BackupBases $settings)
    $server = [string]$settings.AddressSFTP
    $port = [int]$settings.PortSFTP
    $keep = [int]$settings.NumberOfCopy
    $namespace = [string]$settings.ArchiveNamespace
    if ([Uri]::CheckHostName($server) -ne 'Dns' -or $server -notlike '*.*' -or
            $namespace -cnotmatch '^[a-z0-9][a-z0-9-]{1,39}$' -or $keep -lt 1 -or
            $port -lt 1 -or $port -gt 65535 -or $settings.FolderSFTP -notlike '/*') {
        throw 'Invalid hostname, archive namespace, storage limit or SFTP destination.'
    }

    if (!$ValidateOnly) {
        $previous = $null
        $stateFile = Join-Path $work 'state.json'
        if (Test-Path -LiteralPath $stateFile) {
            $previous = (Get-Content -LiteralPath $stateFile -Raw | ConvertFrom-Json).LastSuccessUtc
        }
        $state = @{
            RunId = $runId; Status = 'running'; StartedUtc = [DateTime]::UtcNow.ToString('o')
            FinishedUtc = $null; LastSuccessUtc = $previous; Error = $null
            Bases = @(foreach ($base in $bases) {
                @{ Id = $base.Id; Stage = 'pending'; StartedUtc = $null; FinishedUtc = $null
                   Archive = $null; Verification = $null; Error = $null; DumpLog = $null }
            })
        }
        Save-BackupState
    }

    $stage = 'credentials'
    $secretPath = $settings.SecureCredentialPath
    $oneCCredential = Import-Clixml -LiteralPath (Join-Path $secretPath '1c.xml')
    $sftpCredential = Import-Clixml -LiteralPath (Join-Path $secretPath 'sftp.xml')
    if ($oneCCredential -isnot [pscredential] -or $sftpCredential -isnot [pscredential]) {
        throw 'Invalid CLIXML credentials.'
    }
    $stage = 'module'
    $sftp = Import-BackupSftp
    Write-BackupLog "Posh-SSH $($sftp.Version)"
    $stage = 'host-key-store'
    $knownHosts = (Get-Item -LiteralPath $settings.KnownHostsFile).FullName
    $trustedStore = & $sftp.Store -LocalFile $knownHosts
    $stage = 'local-access'
    if (!(Test-Path -LiteralPath $settings.'1cv8exe' -PathType Leaf)) { throw '1C executable unavailable.' }
    if ($ValidateOnly) {
        foreach ($base in $bases) {
            $database = Join-Path $base.Path '1Cv8.1CD'
            $stream = [IO.File]::Open($database, 'Open', 'Read', ('ReadWrite, Delete'))
            $stream.Dispose()
        }
        $stage = 'sftp-validation'
        $session = Open-AstraSession
        try { Get-SFTPChildItem -SFTPSession $session -Path $settings.FolderSFTP | Out-Null }
        finally { Remove-SFTPSession -SFTPSession $session -ErrorAction SilentlyContinue | Out-Null }
        Write-BackupLog 'Validation successful'
        exit 0
    }

    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $stage = 'databases'
    foreach ($base in $bases) {
        $record = $state.Bases | Where-Object { $_.Id -eq $base.Id }
        $record.StartedUtc = [DateTime]::UtcNow.ToString('o')
        $tag = '{0}-{1}-{2:yyyyMMddTHHmmssZ}-{3}' -f $namespace, $base.Id, [DateTime]::UtcNow, $runId
        $dump = Join-Path $work "$tag.dt"
        $dumpLog = Join-Path $work "$tag.log"
        $partial = Join-Path $work "$tag.zip.partial"
        try {
            $record.DumpLog = $dumpLog
            Set-BackupStage 'dump'
            Get-Item -LiteralPath (Join-Path $base.Path '1Cv8.1CD') | Out-Null
            Invoke-DatabaseDump $base $dump $dumpLog
            Set-BackupStage 'archive'
            $zip = [IO.Compression.ZipFile]::Open($partial, 'Create')
            try {
                [IO.Compression.ZipFileExtensions]::CreateEntryFromFile(
                    $zip, $dump, 'backup.dt', [IO.Compression.CompressionLevel]::Optimal
                ) | Out-Null
            } finally { $zip.Dispose() }

            Set-BackupStage 'publish'
            Publish-BackupZip $partial "$tag.zip"
            $record.Archive = "$tag.zip"
            $record.Verification = 'remote size verified before and after publication'
            $record.Stage = 'confirmed'
            try { Remove-Item -LiteralPath @($dump, $dumpLog, $partial) -ErrorAction Stop }
            catch { Write-BackupLog "$($base.Id) local cleanup incomplete" }
        } catch {
            # Do not write raw process or credential errors to the journal.
            $failure = $_.Exception
            $reason = switch ($record.Stage) {
                'dump' {
                    $dumpFailure = $failure.Message
                    $blocked = (Test-Path -LiteralPath $dumpLog -PathType Leaf) -and
                        (Select-String -LiteralPath $dumpLog -Pattern '\u043c\u043e\u043d\u043e\u043f\u043e\u043b\u044c\u043d|\u0430\u043a\u0442\u0438\u0432\u043d.{0,8}\u0441\u0435\u0430\u043d\u0441|exclusive access|active sessions' -Quiet -ErrorAction SilentlyContinue)
                    if ($blocked) { '1C reported active sessions or failure to obtain exclusive access. See the 1C log.' }
                    elseif ($dumpFailure -match '^1C ') { $dumpFailure }
                    else { 'Database access or process launch failed.' }
                }
                'publish' { $failure.Message }
                default { $failure.GetType().Name }
            }
            $record.Error = $reason
            Write-BackupLog "$($base.Id) $($record.Stage) failed: $reason"
        } finally {
            $record.FinishedUtc = [DateTime]::UtcNow.ToString('o')
            Save-BackupState
        }
    }

    $failures = @($state.Bases | Where-Object { $_.Stage -ne 'confirmed' })
    if ($failures.Count) {
        $stage = ($failures | ForEach-Object { "$($_.Id)/$($_.Stage)" }) -join ', '
        throw 'At least one database failed.'
    }
    $state.LastSuccessUtc = [DateTime]::UtcNow.ToString('o')
    $state.Status = 'confirmed'
    $state.FinishedUtc = $state.LastSuccessUtc
    Save-BackupState
    try { Invoke-BackupRotation }
    catch {
        Write-BackupLog 'Copies confirmed, but rotation failed.'
        try { Write-EventLog -LogName Application -Source $eventSource -EntryType Warning -EventId 101 -Message "Run $runId rotation failed." }
        catch { Write-BackupLog 'Could not record rotation warning in Windows Event Log.' }
    }
    Write-BackupLog 'All copies confirmed'
    exit 0
} catch {
    $reason = if ($stage -eq 'sftp-validation') { $_.Exception.Message } else { $_.Exception.GetType().Name }
    $message = "Run $runId failed at $stage ($reason)."
    try {
        if ($state) {
            $state.Status = 'error'
            $state.Error = $message
            $state.FinishedUtc = [DateTime]::UtcNow.ToString('o')
            Save-BackupState
        }
        Write-BackupLog $message
    } catch { Write-Warning $message }
    try { Write-EventLog -LogName Application -Source $eventSource -EntryType Error -EventId 100 -Message $message }
    catch { Write-Warning 'Could not record failure in Windows Event Log.' }
    exit 1
} finally {
    if ($lock) { $lock.Dispose() }
}

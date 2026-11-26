#requires -Version 5.1
<#
.SYNOPSIS
Measures the synchronous GPO startup wait on a test machine. Does not grant access or start a backup.
.PARAMETER StateFile
Absolute path to the backup state.json.
.PARAMETER TimeoutSeconds
Local observation limit, independent of the Group Policy limit.
#>
param(
    [Parameter(Mandatory)][string]$StateFile,
    [ValidateRange(1, 21600)][int]$TimeoutSeconds = 600
)
$since = [DateTime]::UtcNow
$watch = [Diagnostics.Stopwatch]::StartNew()
while ($watch.Elapsed.TotalSeconds -lt $TimeoutSeconds) {
    try {
        $state = Get-Content -LiteralPath $StateFile -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
        if ([DateTimeOffset]::Parse($state.StartedUtc).UtcDateTime -ge $since) {
            if ($state.Status -eq 'confirmed' -and $state.Bases.Count -gt 0 -and
                    !($state.Bases | Where-Object { $_.Stage -ne 'confirmed' -or !$_.Archive })) {
                Write-Host "Observed confirmed run $($state.RunId)"
                exit 0
            }
            if ($state.Status -eq 'error') {
                Write-Warning "Observed failed run $($state.RunId)"
                exit 1
            }
        }
    } catch { }
    Start-Sleep -Seconds 1
}
Write-Warning 'Timed out without observing a fresh confirmed run.'
exit 3

#requires -Version 5.1
<#
.SYNOPSIS
Preserves the legacy entry point and propagates the backup exit code.
#>
& "$PSScriptRoot\backup.ps1"
exit $LASTEXITCODE

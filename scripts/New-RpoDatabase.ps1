# Fresh databases only. Never reset an existing target.
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Server,
    [Parameter(Mandatory)][ValidatePattern('^(RegistersRpo2_[0-9]{8}|RpoHub_Test_[a-zA-Z0-9_]+)$')][string]$Database
)
$ErrorActionPreference = 'Stop'
$folder = Join-Path $PSScriptRoot '..\database'
$files = foreach ($number in '001','002','003','004','005','007','008','009','010','012','013','015') {
    $script = @(Get-ChildItem -LiteralPath $folder -Filter "$($number)_*.sql" -File)
    if ($script.Count -ne 1) { throw "Expected one schema script for $number" }
    $script[0].FullName
}
& sqlcmd -S $Server -E -b -d master -Q "CREATE DATABASE [$Database]"
if ($LASTEXITCODE) { throw "Cannot create fresh database $Database. No scripts applied." }
foreach ($file in $files) {
    Write-Output "Applying $file to $Database"
    & sqlcmd -S $Server -E -b -I -d $Database -f 65001 -i $file
    if ($LASTEXITCODE) { throw "Schema failed at $file" }
}

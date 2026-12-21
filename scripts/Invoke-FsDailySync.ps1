# Run in a dedicated Windows PowerShell process. Exit 2 means attribution awaits RPO.
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$PublisherDirectory,
    [Parameter(Mandatory)][string]$ArchiveDirectory,
    [Parameter(Mandatory)][string]$LogDirectory,
    [Parameter(Mandatory)]
    [ValidatePattern('^(RegistersRpo2_20261220|RpoHub_Test_[a-zA-Z0-9_]+)$')]
    [string]$Database,
    [string]$LocalFixtureDirectory
)

$ErrorActionPreference = 'Stop'
$directory = [IO.Directory]::CreateDirectory($LogDirectory)
$stamp = [DateTime]::UtcNow.ToString('yyyyMMddTHHmmssfffZ')
$log = Join-Path $directory.FullName "FS-$Database-$stamp-$PID.log"
$code = 1
"Start $stamp catalog=$Database" | Out-File -LiteralPath $log -Encoding utf8 -NoClobber
try {
    $publisher = (Resolve-Path -LiteralPath (Join-Path $PublisherDirectory 'RpoHub.FsPreview.dll')).Path
    $dotnet = (Get-Command dotnet.exe -CommandType Application | Select-Object -First 1).Source
    $arguments = @($publisher, '--sync-fs', $Database, [IO.Path]::GetFullPath($ArchiveDirectory))
    if ($LocalFixtureDirectory) {
        $arguments += (Resolve-Path -LiteralPath $LocalFixtureDirectory).Path
    }
    $ErrorActionPreference = 'Continue'
    & $dotnet @arguments 2>&1 | ForEach-Object {
        "$([DateTime]::UtcNow.ToString('o')) $_"
    } | Out-File -LiteralPath $log -Encoding utf8 -Append -ErrorAction Stop
    $code = $LASTEXITCODE
}
catch {
    "$_" | Out-File -LiteralPath $log -Encoding utf8 -Append
}
finally {
    "End $([DateTime]::UtcNow.ToString('o')) exit=$code" | Out-File -LiteralPath $log -Encoding utf8 -Append
}
Write-Output $log
exit $code

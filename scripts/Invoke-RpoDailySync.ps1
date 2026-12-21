# Run in a dedicated Windows PowerShell process. No task registration or hosted workers.
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$WorkerDirectory,
    [Parameter(Mandatory)][string]$LogDirectory,
    [Parameter(Mandatory)][ValidatePattern('^RegistersRpo2_[0-9]{8}$|^RpoHub_Test_[a-zA-Z0-9_]+$')][string]$Database,
    [Parameter(Mandatory)][ValidatePattern('^[0-9]{4}-[0-9]{2}-[0-9]{2}$')][string]$Snapshot
)
$ErrorActionPreference = 'Stop'
$server = 'lpc:' + $env:COMPUTERNAME
$directory = [IO.Directory]::CreateDirectory($LogDirectory)
$stamp = [DateTime]::UtcNow.ToString('yyyyMMddTHHmmssfffZ')
$log = Join-Path $directory.FullName "$Database-$stamp-$PID.log"
$previous = $env:ConnectionStrings__Registers
$code = 1
"Start $stamp server=$server database=$Database snapshot=$Snapshot target=latest" | Out-File $log -Encoding utf8 -NoClobber
try {
    $assembly = (Resolve-Path -LiteralPath (Join-Path $WorkerDirectory 'RpoHub.Worker.dll')).Path
    $dotnet = (Get-Command dotnet.exe -CommandType Application | Select-Object -First 1).Source
    $env:ConnectionStrings__Registers = "Server=$server;Database=$Database;Integrated Security=True;Encrypt=Optional;Connect Timeout=10"
    Push-Location -LiteralPath $WorkerDirectory
    try {
        # PowerShell 5.1 wraps native stderr as ErrorRecord. Preserve the tool's exit code.
        $ErrorActionPreference = 'Continue'
        & $dotnet $assembly sync $Database $Snapshot latest --remote 2>&1 |
            ForEach-Object { "$_" } | Out-File $log -Encoding utf8 -Append -ErrorAction Stop
        $code = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = 'Stop'
        Pop-Location
    }
}
catch {
    "$_" | Out-File $log -Encoding utf8 -Append
}
finally {
    $env:ConnectionStrings__Registers = $previous
    "End $([DateTime]::UtcNow.ToString('o')) exit=$code" | Out-File $log -Encoding utf8 -Append
}
exit $code

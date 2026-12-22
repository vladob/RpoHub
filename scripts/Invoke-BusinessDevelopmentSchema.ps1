# FS-013. Separate SQL schema and reader-role actions. No Web activation.
[CmdletBinding(SupportsShouldProcess=$true)]
param(
    [Parameter(Mandatory)]
    [ValidateSet('InstallMigration','GrantReaderRole')]
    [string]$Action
)

$ErrorActionPreference = 'Stop'
if ($env:COMPUTERNAME -ne 'SRVHPV') {
    throw 'The business development rollout is pinned to SRVHPV.'
}
$database = 'RegistersRpo2_20261220'
$server = 'lpc:SRVHPV'
$script = if ($Action -eq 'InstallMigration') {
    Join-Path $PSScriptRoot '..\database\014_AddBusinessReadModel.sql'
} else {
    Join-Path $PSScriptRoot 'Grant-BusinessApiReader.sql'
}
if (-not (Test-Path -LiteralPath $script -PathType Leaf)) { throw "Missing release script $script" }
if (-not $PSCmdlet.ShouldProcess("$server / $database", $Action)) { return }

# Both lock acquisition and the exact database guard run in the same sqlcmd session as the payload.
# Fail quickly if an RPO or FS operation owns the write window.
$guard = @"
SET XACT_ABORT ON;
IF CONVERT(sysname,SERVERPROPERTY('ServerName'))<>N'SRVHPV' OR DB_NAME()<>N'RegistersRpo2_20261220'
   OR CONVERT(int,SERVERPROPERTY('ProductMajorVersion'))<16
    THROW 51760,'Unexpected business development server, catalog or SQL Server version.',1;
DECLARE @result int;
EXEC @result=sys.sp_getapplock @Resource='RpoHub:FS:Operational',
    @LockMode='Exclusive',@LockOwner='Session',@LockTimeout=0;
IF @result<0 THROW 51760,'Financial Administration operation is active.',1;
EXEC @result=sys.sp_getapplock @Resource='RpoHub:RPO:Sync',
    @LockMode='Exclusive',@LockOwner='Session',@LockTimeout=0;
IF @result<0 THROW 51760,'RPO synchronization or backfill is active.',1;
IF OBJECT_ID('registry.RpoSeatAddress','U') IS NULL OR OBJECT_ID('etl.vFsAttributionFreshness','V') IS NULL
    THROW 51760,'Expected migrations 010 and operational 011.',1;
EXEC sys.sp_set_session_context @key=N'RpoHub.BusinessDevelopmentDdl', @value=N'RegistersRpo2_20261220', @read_only=1;
SELECT DB_NAME() AS DeploymentCatalog,CONVERT(sysname,SERVERPROPERTY('ServerName')) AS DeploymentServer;
GO
"@
$temp=Join-Path ([IO.Path]::GetTempPath()) ("rpohub-business-dev-" + [Guid]::NewGuid().ToString('N') + '.sql')
try {
    [IO.File]::WriteAllText($temp,$guard+[Environment]::NewLine+[IO.File]::ReadAllText($script),[Text.UTF8Encoding]::new($false))
    & sqlcmd -S $server -E -I -b -f 65001 -d $database -i $temp
    if($LASTEXITCODE) { throw "$Action failed. Review the SQL output before retrying." }
}
finally { Remove-Item -LiteralPath $temp -ErrorAction SilentlyContinue }

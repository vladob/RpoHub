[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidatePattern('^(RegistersRpo2_20261220|RpoHub_Test_[a-zA-Z0-9_]+)$')]
    [string]$Database,
    [ValidateSet('Install','Enable','Disable','Withdraw')]
    [string]$Action = 'Install'
)

$ErrorActionPreference = 'Stop'
$server = 'lpc:' + $env:COMPUTERNAME
if ($Database -eq 'RegistersRpo2_20261220' -and $env:COMPUTERNAME -ne 'SRVHPV') {
    throw 'The operational RPO catalog is allowlisted only on SRVHPV.'
}
$base = @"
SET XACT_ABORT ON;
IF DB_NAME() <> N'$Database' OR CONVERT(int,SERVERPROPERTY('ProductMajorVersion')) < 16
   OR (DB_NAME()='RegistersRpo2_20261220' AND CONVERT(sysname,SERVERPROPERTY('ServerName'))<>N'SRVHPV')
   THROW 51320,'Wrong database or unsupported SQL Server.',1;
DECLARE @result int;
EXEC @result=sys.sp_getapplock @Resource='RpoHub:FS:Operational',
    @LockMode='Exclusive',@LockOwner='Session',@LockTimeout=0;
IF @result<0 THROW 51320,'An FS job or schema operation is active.',1;
"@
$folder = Join-Path $PSScriptRoot '..\database'
if ($Action -eq 'Install') {
    $parts = @(
        $base
        @"
EXEC @result=sys.sp_getapplock @Resource='RpoHub:RPO:Sync',
    @LockMode='Exclusive',@LockOwner='Session',@LockTimeout=0;
IF @result<0 THROW 51320,'RPO synchronization or projection is active.',1;
IF OBJECT_ID('raw.UQ_RawSourceRecord_Observation','UQ') IS NULL
   THROW 51320,'Migration 008 is required.',1;
IF OBJECT_ID('etl.FsOperationalState','U') IS NOT NULL
    EXEC(N'IF EXISTS(SELECT 1 FROM etl.FsOperationalState WHERE Id=1 AND Enabled=1)
       THROW 51320,''Disable the FS publisher before a schema upgrade.'',1;');
EXEC sys.sp_set_session_context @key=N'RpoHub.FsDeploy', @value=N'$Database';
"@
        'GO'
        [IO.File]::ReadAllText((Join-Path $folder '009_AddFsSnapshots.sql'))
        [IO.File]::ReadAllText((Join-Path $folder '011_AddFsAttribution.sql'))
    )
    $migration = Join-Path ([IO.Path]::GetTempPath()) ("rpo-fs-schema-" + [Guid]::NewGuid().ToString('N') + '.sql')
    try {
        [IO.File]::WriteAllLines($migration, $parts, [Text.UTF8Encoding]::new($false))
        & sqlcmd -S $server -E -I -b -d $Database -f 65001 -i $migration
        if ($LASTEXITCODE) { throw "FS migration failed for $Database. Check the SQL output and rerun after resolving it." }
    }
    finally { Remove-Item -LiteralPath $migration -ErrorAction SilentlyContinue }
}
else {
    $enabled = [int]($Action -eq 'Enable')
    $withdraw = [int]($Action -eq 'Withdraw')
    $state = @"
$base
IF OBJECT_ID('etl.PublishFsDecisions','P') IS NULL OR OBJECT_ID('etl.vFsAttributionFreshness','V') IS NULL
   OR OBJECT_ID('etl.FsOperationalState','U') IS NULL
   THROW 51320,'Install and verify the FS schema first.',1;
IF $enabled=1 AND EXISTS(
    SELECT 1 FROM etl.FsMatchRun r
    WHERE r.IsCurrent=1 AND r.RuleVersion='FS-008.1' AND r.Projected<>(
        SELECT COUNT_BIG(*) FROM registry.SubjectIdentifier i
        WHERE i.SourceCode=r.SourceCode
          AND i.IdentifierTypeCode=CASE r.SourceCode WHEN 'FS_DSRDP' THEN 'TAX_ID' ELSE 'VAT_ID' END))
    THROW 51320,'Current projection differs from its run. Restore it or deploy reviewed new rules before enabling.',1;

BEGIN TRANSACTION;
UPDATE etl.FsOperationalState SET Enabled=$enabled WHERE Id=1;
IF @@ROWCOUNT<>1 THROW 51320,'Missing operational control row.',1;
IF $withdraw=1
BEGIN
    EXEC @result=sys.sp_getapplock @Resource='RpoHub:RPO:Sync',
        @LockMode='Shared',@LockOwner='Transaction',@LockTimeout=0;
    IF @result<0 THROW 51320,'RPO synchronization or projection is active.',1;
    IF EXISTS (SELECT 1 FROM registry.SubjectIdentifier
        WHERE ((SourceCode='FS_DSRDP' AND IdentifierTypeCode='TAX_ID')
            OR (SourceCode='FS_DPHS' AND IdentifierTypeCode='VAT_ID'))
          AND (IsVerified=1 OR ValidFrom IS NOT NULL OR ValidTo IS NOT NULL))
        THROW 51320,'Protected FS identifiers require manual review before withdrawal.',1;
    DELETE FROM registry.SubjectIdentifier
    WHERE (SourceCode='FS_DSRDP' AND IdentifierTypeCode='TAX_ID')
       OR (SourceCode='FS_DPHS' AND IdentifierTypeCode='VAT_ID')
    OPTION(MAXDOP 1);
    SELECT @@ROWCOUNT AS Withdrawn;
END;
COMMIT;
SELECT DB_NAME() AS Catalog,Enabled FROM etl.FsOperationalState WHERE Id=1;
"@
    & sqlcmd -S $server -E -I -b -d $Database -Q $state
    if ($LASTEXITCODE) { throw "FS state change failed for $Database." }
}

-- Run only on a restored, disposable RPO-017 pilot, after field parity.
-- Seeds the remaining coverage markers solely to exercise the exact terminal
-- query at scale. The fixture cannot represent completed extraction afterward.
SET NOCOUNT ON;
SET TEXTSIZE 2147483647;
IF DB_NAME() NOT LIKE 'RpoHub[_]Test[_]017[_]Unit[_]%' THROW 51780, 'Use an isolated unit pilot.', 1;
DECLARE @parents bigint=(SELECT COUNT_BIG(*) FROM registry.RpoProjection),
    @pilot bigint=(SELECT COUNT_BIG(*) FROM registry.RpoUnitCoverage),
    @end bigint=(SELECT MAX(ProjectionId) FROM registry.RpoProjection),
    @cursor bigint,@seeded int,@rows int,@done bit,@start datetime2(7),@raw bigint;
IF @parents<2000000 OR @pilot<5000 OR @pilot>=@parents OR NOT EXISTS(
    SELECT 1 FROM etl.RpoUnitProjectionState WHERE Status='Building')
    THROW 51780, 'Expected a partially extracted production-scale copy.', 1;

-- Preserve the measured prefix and rare panel. Seed missing markers in short transactions.
CREATE TABLE #SeedKeys(ProjectionId bigint PRIMARY KEY);
SET @cursor=0;
WHILE @cursor<@end
BEGIN
    TRUNCATE TABLE #SeedKeys;
    INSERT registry.RpoUnitCoverage (ProjectionId,ProjectedRawRecordId)
    OUTPUT inserted.ProjectionId INTO #SeedKeys
    SELECT TOP (50000) p.ProjectionId,p.ProjectedRawRecordId FROM registry.RpoProjection p
    WHERE p.ProjectionId>@cursor AND NOT EXISTS(
        SELECT 1 FROM registry.RpoUnitCoverage c WHERE c.ProjectionId=p.ProjectionId)
    ORDER BY p.ProjectionId;
    SET @seeded=@@ROWCOUNT;
    IF @seeded=0 BREAK;
    SELECT @cursor=MAX(ProjectionId) FROM #SeedKeys;
END;
IF @parents<>(SELECT COUNT_BIG(*) FROM registry.RpoUnitCoverage)
    THROW 51780, 'Wrong coverage fixture size.', 1;
UPDATE etl.RpoUnitProjectionState SET AfterProjectionId=@end WHERE SourceCode='RPO';
SELECT @parents ParentRows,@pilot ExtractedPilotRows,@parents-@pilot TestOnlySeededMarkers;

SELECT @raw=ProjectedRawRecordId FROM registry.RpoUnitCoverage WHERE ProjectionId=@end;
UPDATE registry.RpoUnitCoverage SET ProjectedRawRecordId=-1 WHERE ProjectionId=@end;
SET @start=SYSUTCDATETIME();
BEGIN TRY
    EXEC etl.BackfillRpoUnitChunk @Projected=@rows OUTPUT,@Complete=@done OUTPUT;
    THROW 51781, 'Stale marker escaped terminal validation.', 1;
END TRY
BEGIN CATCH
    IF ERROR_NUMBER()<>51715 THROW;
    IF XACT_STATE()<>0 ROLLBACK;
    SELECT 'Stale marker rejected' Outcome,DATEDIFF_BIG(ms,@start,SYSUTCDATETIME()) ElapsedMs;
END CATCH;
IF NOT EXISTS (SELECT 1 FROM etl.RpoUnitProjectionState WHERE Status='Building' AND AfterProjectionId=@end)
    THROW 51780, 'Failure changed the checkpoint.', 1;

DELETE registry.RpoUnitCoverage WHERE ProjectionId=@end;
SET @start=SYSUTCDATETIME();
BEGIN TRY
    EXEC etl.BackfillRpoUnitChunk @Projected=@rows OUTPUT,@Complete=@done OUTPUT;
    THROW 51782, 'Missing marker escaped terminal validation.', 1;
END TRY
BEGIN CATCH
    IF ERROR_NUMBER()<>51715 THROW;
    IF XACT_STATE()<>0 ROLLBACK;
    SELECT 'Missing marker rejected' Outcome,DATEDIFF_BIG(ms,@start,SYSUTCDATETIME()) ElapsedMs;
END CATCH;
IF NOT EXISTS (SELECT 1 FROM etl.RpoUnitProjectionState WHERE Status='Building' AND AfterProjectionId=@end)
    THROW 51780, 'Failure changed the checkpoint.', 1;

INSERT registry.RpoUnitCoverage (ProjectionId,ProjectedRawRecordId) VALUES (@end,@raw);
SET @start=SYSUTCDATETIME();
SET STATISTICS IO ON;
SET STATISTICS XML ON;
EXEC etl.BackfillRpoUnitChunk @Projected=@rows OUTPUT,@Complete=@done OUTPUT;
SET STATISTICS XML OFF;
SET STATISTICS IO OFF;
IF @rows<>0 OR @done<>1 OR NOT EXISTS (
    SELECT 1 FROM etl.RpoUnitProjectionState WHERE SourceCode='RPO' AND Status='Ready')
    THROW 51780, 'Clean terminal validation did not complete.', 1;
SELECT 'Clean terminal validation passed' Outcome,DATEDIFF_BIG(ms,@start,SYSUTCDATETIME()) ElapsedMs,@rows Projected;

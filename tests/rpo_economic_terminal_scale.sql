-- Run only on a restored, disposable RPO-015 pilot, after field parity.
-- Seeds the remaining coverage markers solely to exercise the exact terminal
-- query at scale. The fixture cannot represent completed extraction afterward.
SET NOCOUNT ON;
SET TEXTSIZE 2147483647;
IF DB_NAME() NOT LIKE 'RpoHub[_]Test[_]015[_]Economic[_]%' THROW 51580, 'Use an isolated economic pilot.', 1;
DECLARE @parents bigint=(SELECT COUNT_BIG(*) FROM registry.RpoProjection),
    @pilot bigint=(SELECT COUNT_BIG(*) FROM registry.RpoEconomicCoverage),
    @end bigint=(SELECT MAX(ProjectionId) FROM registry.RpoProjection),
    @cursor bigint,@seeded int,@rows int,@done bit,@start datetime2(7),@raw bigint;
IF @parents<2000000 OR @pilot<5000 OR @pilot>=@parents OR NOT EXISTS(
    SELECT 1 FROM etl.RpoEconomicProjectionState WHERE Status='Building')
    THROW 51580, 'Expected a partially extracted production-scale copy.', 1;

-- Preserve measured pilot children. Seed markers in short transactions.
SELECT @cursor=MAX(ProjectionId) FROM registry.RpoEconomicCoverage;
WHILE @cursor<@end
BEGIN
    INSERT registry.RpoEconomicCoverage (ProjectionId,ProjectedRawRecordId)
    SELECT TOP (50000) ProjectionId,ProjectedRawRecordId FROM registry.RpoProjection
    WHERE ProjectionId>@cursor ORDER BY ProjectionId;
    SET @seeded=@@ROWCOUNT;
    IF @seeded=0 THROW 51580, 'Coverage seeding stopped early.', 1;
    SELECT @cursor=MAX(ProjectionId) FROM registry.RpoEconomicCoverage;
END;
IF @parents<>(SELECT COUNT_BIG(*) FROM registry.RpoEconomicCoverage)
    THROW 51580, 'Wrong coverage fixture size.', 1;
UPDATE etl.RpoEconomicProjectionState SET AfterProjectionId=@end WHERE SourceCode='RPO';
SELECT @parents ParentRows,@pilot ExtractedPilotRows,@parents-@pilot TestOnlySeededMarkers;

SELECT @raw=ProjectedRawRecordId FROM registry.RpoEconomicCoverage WHERE ProjectionId=@end;
UPDATE registry.RpoEconomicCoverage SET ProjectedRawRecordId=-1 WHERE ProjectionId=@end;
SET @start=SYSUTCDATETIME();
BEGIN TRY
    EXEC etl.BackfillRpoEconomicChunk @Projected=@rows OUTPUT,@Complete=@done OUTPUT;
    THROW 51581, 'Stale marker escaped terminal validation.', 1;
END TRY
BEGIN CATCH
    IF ERROR_NUMBER()<>51515 THROW;
    IF XACT_STATE()<>0 ROLLBACK;
    SELECT 'Stale marker rejected' Outcome,DATEDIFF_BIG(ms,@start,SYSUTCDATETIME()) ElapsedMs;
END CATCH;
IF NOT EXISTS (SELECT 1 FROM etl.RpoEconomicProjectionState WHERE Status='Building' AND AfterProjectionId=@end)
    THROW 51580, 'Failure changed the checkpoint.', 1;

DELETE registry.RpoEconomicCoverage WHERE ProjectionId=@end;
SET @start=SYSUTCDATETIME();
BEGIN TRY
    EXEC etl.BackfillRpoEconomicChunk @Projected=@rows OUTPUT,@Complete=@done OUTPUT;
    THROW 51582, 'Missing marker escaped terminal validation.', 1;
END TRY
BEGIN CATCH
    IF ERROR_NUMBER()<>51515 THROW;
    IF XACT_STATE()<>0 ROLLBACK;
    SELECT 'Missing marker rejected' Outcome,DATEDIFF_BIG(ms,@start,SYSUTCDATETIME()) ElapsedMs;
END CATCH;
IF NOT EXISTS (SELECT 1 FROM etl.RpoEconomicProjectionState WHERE Status='Building' AND AfterProjectionId=@end)
    THROW 51580, 'Failure changed the checkpoint.', 1;

INSERT registry.RpoEconomicCoverage (ProjectionId,ProjectedRawRecordId) VALUES (@end,@raw);
SET @start=SYSUTCDATETIME();
SET STATISTICS IO ON;
SET STATISTICS XML ON;
EXEC etl.BackfillRpoEconomicChunk @Projected=@rows OUTPUT,@Complete=@done OUTPUT;
SET STATISTICS XML OFF;
SET STATISTICS IO OFF;
IF @rows<>0 OR @done<>1 OR NOT EXISTS (
    SELECT 1 FROM etl.RpoEconomicProjectionState WHERE SourceCode='RPO' AND Status='Ready')
    THROW 51580, 'Clean terminal validation did not complete.', 1;
SELECT 'Clean terminal validation passed' Outcome,DATEDIFF_BIG(ms,@start,SYSUTCDATETIME()) ElapsedMs,@rows Projected;

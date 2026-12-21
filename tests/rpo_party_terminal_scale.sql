-- Run only on a restored, disposable RPO-013 pilot, after field parity.
-- Seeds the remaining coverage markers solely to exercise the exact terminal
-- query at scale. The fixture cannot represent completed extraction afterward.
SET NOCOUNT ON;
SET TEXTSIZE 2147483647;
IF DB_NAME() NOT LIKE 'RpoHub[_]Test[_]013[_]Party[_]%' THROW 51380, 'Use an isolated party pilot.', 1;
DECLARE @parents bigint=(SELECT COUNT_BIG(*) FROM registry.RpoProjection),
    @pilot bigint=(SELECT COUNT_BIG(*) FROM registry.RpoPartyCoverage),
    @end bigint=(SELECT MAX(ProjectionId) FROM registry.RpoProjection),
    @cursor bigint,@seeded int,@rows int,@done bit,@start datetime2(7),@raw bigint;
IF @parents<2000000 OR @pilot<5000 OR @pilot>=@parents OR NOT EXISTS(
    SELECT 1 FROM etl.RpoPartyProjectionState WHERE Status='Building')
    THROW 51380, 'Expected a partially extracted production-scale copy.', 1;

-- Preserve measured pilot children. Seed markers in short transactions.
SELECT @cursor=MAX(ProjectionId) FROM registry.RpoPartyCoverage;
WHILE @cursor<@end
BEGIN
    INSERT registry.RpoPartyCoverage (ProjectionId,ProjectedRawRecordId)
    SELECT TOP (50000) ProjectionId,ProjectedRawRecordId FROM registry.RpoProjection
    WHERE ProjectionId>@cursor ORDER BY ProjectionId;
    SET @seeded=@@ROWCOUNT;
    IF @seeded=0 THROW 51380, 'Coverage seeding stopped early.', 1;
    SELECT @cursor=MAX(ProjectionId) FROM registry.RpoPartyCoverage;
END;
IF @parents<>(SELECT COUNT_BIG(*) FROM registry.RpoPartyCoverage)
    THROW 51380, 'Wrong coverage fixture size.', 1;
UPDATE etl.RpoPartyProjectionState SET AfterProjectionId=@end WHERE SourceCode='RPO';
SELECT @parents ParentRows,@pilot ExtractedPilotRows,@parents-@pilot TestOnlySeededMarkers;

SELECT @raw=ProjectedRawRecordId FROM registry.RpoPartyCoverage WHERE ProjectionId=@end;
UPDATE registry.RpoPartyCoverage SET ProjectedRawRecordId=-1 WHERE ProjectionId=@end;
SET @start=SYSUTCDATETIME();
BEGIN TRY
    EXEC etl.BackfillRpoPartyChunk @Projected=@rows OUTPUT,@Complete=@done OUTPUT;
    THROW 51381, 'Stale marker escaped terminal validation.', 1;
END TRY
BEGIN CATCH
    IF ERROR_NUMBER()<>51315 THROW;
    IF XACT_STATE()<>0 ROLLBACK;
    SELECT 'Stale marker rejected' Outcome,DATEDIFF_BIG(ms,@start,SYSUTCDATETIME()) ElapsedMs;
END CATCH;
IF NOT EXISTS (SELECT 1 FROM etl.RpoPartyProjectionState WHERE Status='Building' AND AfterProjectionId=@end)
    THROW 51380, 'Failure changed the checkpoint.', 1;

DELETE registry.RpoPartyCoverage WHERE ProjectionId=@end;
SET @start=SYSUTCDATETIME();
BEGIN TRY
    EXEC etl.BackfillRpoPartyChunk @Projected=@rows OUTPUT,@Complete=@done OUTPUT;
    THROW 51382, 'Missing marker escaped terminal validation.', 1;
END TRY
BEGIN CATCH
    IF ERROR_NUMBER()<>51315 THROW;
    IF XACT_STATE()<>0 ROLLBACK;
    SELECT 'Missing marker rejected' Outcome,DATEDIFF_BIG(ms,@start,SYSUTCDATETIME()) ElapsedMs;
END CATCH;
IF NOT EXISTS (SELECT 1 FROM etl.RpoPartyProjectionState WHERE Status='Building' AND AfterProjectionId=@end)
    THROW 51380, 'Failure changed the checkpoint.', 1;

INSERT registry.RpoPartyCoverage (ProjectionId,ProjectedRawRecordId) VALUES (@end,@raw);
SET @start=SYSUTCDATETIME();
SET STATISTICS IO ON;
SET STATISTICS XML ON;
EXEC etl.BackfillRpoPartyChunk @Projected=@rows OUTPUT,@Complete=@done OUTPUT;
SET STATISTICS XML OFF;
SET STATISTICS IO OFF;
IF @rows<>0 OR @done<>1 OR NOT EXISTS (
    SELECT 1 FROM etl.RpoPartyProjectionState WHERE SourceCode='RPO' AND Status='Ready')
    THROW 51380, 'Clean terminal validation did not complete.', 1;
SELECT 'Clean terminal validation passed' Outcome,DATEDIFF_BIG(ms,@start,SYSUTCDATETIME()) ElapsedMs,@rows Projected;

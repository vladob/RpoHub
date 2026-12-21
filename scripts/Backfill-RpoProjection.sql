-- sqlcmd -b -I -d <db> -v ProjectionDatabase=<db> MaxChunks=20 -i scripts/Backfill-RpoProjection.sql
-- Positive limit for a bounded run. 0 continues to Ready. Rerun to resume.
SET NOCOUNT ON;
IF DB_NAME()<>N'$(ProjectionDatabase)' OR
    (DB_NAME() NOT LIKE 'RegistersRpo2[_]20[0-9][0-9][0-9][0-9][0-9][0-9]' AND DB_NAME() NOT LIKE 'RpoHub[_]Test[_]%')
    THROW 51230, 'Confirm the separate projection database.', 1;
DECLARE @limit int=TRY_CONVERT(int,'$(MaxChunks)'),@chunks int=0,@done bit=0,
        @rows int,@total int=0,@start datetime2=SYSUTCDATETIME();
IF @limit IS NULL OR @limit<0 THROW 51231,'Expected nonnegative MaxChunks.',1;
WHILE @done=0 AND (@limit=0 OR @chunks<@limit)
BEGIN
    EXEC etl.ProjectRpoChunk @ChunkSize=250,@Projected=@rows OUTPUT,@Complete=@done OUTPUT;
    SELECT @chunks+=1,@total+=@rows;
    IF @chunks%100=0 RAISERROR('Committed %d chunks, projected %d entities',10,1,@chunks,@total) WITH NOWAIT;
END;
SELECT DB_NAME() AS DatabaseName,@chunks AS Chunks,@total AS RowsProjectedThisRun,
       DATEDIFF(second,@start,SYSUTCDATETIME()) AS SecondsElapsed,*
FROM etl.RpoProjectionState WHERE SourceCode='RPO';

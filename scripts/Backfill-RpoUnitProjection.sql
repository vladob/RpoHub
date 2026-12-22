-- sqlcmd -b -I -d <db> -v ProjectionDatabase=<db> MaxChunks=20 -i scripts/Backfill-RpoUnitProjection.sql
-- MaxChunks=0 continues until Ready. Rerun after interruption.
SET NOCOUNT ON;
IF DB_NAME()<>N'$(ProjectionDatabase)' OR
   (DB_NAME() NOT LIKE 'RegistersRpo2[_]20[0-9][0-9][0-9][0-9][0-9][0-9]'
    AND DB_NAME() NOT LIKE 'RpoHub[_]Test[_]%')
    THROW 51716, 'Confirm the separate RPO projection database.', 1;
DECLARE @limit int=TRY_CONVERT(int,'$(MaxChunks)'),@chunks int=0,@done bit=0,
    @rows int,@total bigint=0,@start datetime2(7)=SYSUTCDATETIME(),
    @initialLog bigint,@peakLog bigint,@logSize bigint;
IF @limit IS NULL OR @limit<0 THROW 51717, 'Expected nonnegative MaxChunks.', 1;
SELECT @initialLog=used_log_space_in_bytes,@peakLog=used_log_space_in_bytes,@logSize=total_log_size_in_bytes
FROM sys.dm_db_log_space_usage;
WHILE @done=0 AND (@limit=0 OR @chunks<@limit)
BEGIN
    EXEC etl.BackfillRpoUnitChunk @ChunkSize=250,@Projected=@rows OUTPUT,@Complete=@done OUTPUT;
    SELECT @chunks+=1,@total+=@rows;
    SELECT @peakLog=IIF(used_log_space_in_bytes>@peakLog,used_log_space_in_bytes,@peakLog)
    FROM sys.dm_db_log_space_usage;
    IF @chunks%100=0 RAISERROR('Committed %d unit and remaining-root chunks',10,1,@chunks) WITH NOWAIT;
END;
SELECT DB_NAME() DatabaseName,@chunks Chunks,@total ParentsProjected,
    DATEDIFF_BIG(ms,@start,SYSUTCDATETIME()) ElapsedMs,
    @initialLog InitialLogUsedBytes,@peakLog SampledPeakLogUsedBytes,
    total_log_size_in_bytes-@logSize LogFileGrowthBytes
FROM sys.dm_db_log_space_usage;
SELECT * FROM etl.RpoUnitProjectionState WHERE SourceCode='RPO';

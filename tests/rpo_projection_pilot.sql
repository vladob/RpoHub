-- Measurement on a disposable restored copy with migration 010. One bounded
-- slice per invocation. Keep the two-use pilot cursor in this database only.
SET NOCOUNT ON;
IF DB_NAME() NOT LIKE 'RpoHub[_]Test[_]%' THROW 51280, 'Use an isolated database.', 1;
DECLARE @projected int, @done bit=0, @n int=0, @chunks int=0, @peak bigint,
        @before bigint, @file bigint, @writes bigint, @start datetime2, @ms int;
CHECKPOINT;
SELECT @before=used_log_space_in_bytes,@file=total_log_size_in_bytes,@peak=used_log_space_in_bytes
FROM sys.dm_db_log_space_usage;
SELECT @writes=SUM(num_of_bytes_written) FROM sys.dm_io_virtual_file_stats(DB_ID(),NULL) v
JOIN sys.database_files f ON v.file_id=f.file_id WHERE f.type=1;
SET @start=SYSUTCDATETIME();
WHILE @chunks<80 AND @done=0
BEGIN
    EXEC etl.ProjectRpoChunk @ChunkSize=250,@Projected=@projected OUTPUT,@Complete=@done OUTPUT;
    SELECT @chunks+=1,@n+=@projected;
    SELECT @peak=IIF(used_log_space_in_bytes>@peak,used_log_space_in_bytes,@peak) FROM sys.dm_db_log_space_usage;
END;
SET @ms=DATEDIFF(ms,@start,SYSUTCDATETIME());
SELECT @chunks chunks,@n projections,@ms elapsed_ms,1000.0*@n/NULLIF(@ms,0) per_second,
       @before initial_log_used,@peak sampled_high_water_bytes,used_log_space_in_bytes final_log_used,
       total_log_size_in_bytes-@file file_growth_bytes FROM sys.dm_db_log_space_usage;
SELECT SUM(num_of_bytes_written)-@writes physical_log_write_bytes FROM sys.dm_io_virtual_file_stats(DB_ID(),NULL) v
JOIN sys.database_files f ON v.file_id=f.file_id WHERE f.type=1;
SELECT OBJECT_NAME(p.object_id) table_name,
       SUM(IIF(index_id<2,row_count,0)) row_count_total,
       SUM(IIF(index_id<2,in_row_data_page_count+lob_used_page_count+row_overflow_used_page_count,0))*8 data_KiB,
       SUM(used_page_count-IIF(index_id<2,in_row_data_page_count+lob_used_page_count+row_overflow_used_page_count,0))*8 index_and_overhead_KiB,
       SUM(reserved_page_count)*8 reserved_KiB
FROM sys.dm_db_partition_stats p
WHERE (OBJECT_SCHEMA_NAME(p.object_id)='registry' AND OBJECT_NAME(p.object_id) LIKE 'Rpo%')
   OR p.object_id=OBJECT_ID('etl.RpoProjectionState')
GROUP BY p.object_id;
SELECT * FROM etl.RpoProjectionState;
GO

-- Internal pilot only. Never serve a Building projection to consumers.
SET NOCOUNT ON;
IF DB_NAME() NOT LIKE 'RpoHub[_]Test[_]%' THROW 51280, 'Use an isolated database.', 1;
DECLARE @i int=0,@start datetime2(7),@result int,@n int;
SELECT TOP (500) SourceEntityId INTO #Sample FROM registry.RpoProjection ORDER BY ProjectionId DESC;
CREATE UNIQUE CLUSTERED INDEX sample ON #Sample(SourceEntityId);
CREATE TABLE #Timing(Iteration int,Workload varchar(50),Us int,ResultRows int);
WHILE @i<6
BEGIN
    SELECT @i+=1,@start=SYSUTCDATETIME();
    SELECT @n=COUNT(*),@result=CHECKSUM_AGG(BINARY_CHECKSUM(a.MunicipalityCode,a.Street,a.RegNumberText,a.BuildingNumber,c.PostalCode))
    FROM #Sample k
    JOIN registry.SourceRecord s ON s.SourceCode='RPO' AND s.SourceEntityId=k.SourceEntityId AND s.IsCurrent=1
    JOIN registry.RpoProjection p ON p.SourceCode=s.SourceCode AND p.SourceEntityId=s.SourceEntityId
        AND p.ProjectedRawRecordId=s.CurrentRawRecordId AND p.SchemaVersion=1
    JOIN registry.RpoSeatAddress a ON a.ProjectionId=p.ProjectionId
    LEFT JOIN registry.RpoSeatPostalCode c ON c.ProjectionId=a.ProjectionId AND c.AddressOrdinal=a.AddressOrdinal;
    INSERT #Timing VALUES(@i,'500 mapped seat histories',DATEDIFF_BIG(microsecond,@start,SYSUTCDATETIME()),@n);

    SET @start=SYSUTCDATETIME();
    SELECT @n=COUNT(*),@result=CHECKSUM_AGG(BINARY_CHECKSUM(a.MunicipalityCode,a.Street,a.RegNumberText,a.BuildingNumber,c.value))
    FROM #Sample k
    JOIN registry.SourceRecord s ON s.SourceCode='RPO' AND s.SourceEntityId=k.SourceEntityId AND s.IsCurrent=1
    JOIN raw.SourceRecord r ON r.Id=s.CurrentRawRecordId
    CROSS APPLY OPENJSON(r.JsonData,'$.addresses') WITH (
        MunicipalityCode nvarchar(100) '$.municipality.code',Street nvarchar(max) '$.street',
        RegNumberText nvarchar(100) '$.regNumber',BuildingNumber nvarchar(100) '$.buildingNumber',
        Postals nvarchar(max) '$.postalCodes' AS JSON) a
    OUTER APPLY OPENJSON(a.Postals) c;
    INSERT #Timing VALUES(@i,'500 raw seat histories',DATEDIFF_BIG(microsecond,@start,SYSUTCDATETIME()),@n);

    SET @start=SYSUTCDATETIME();
    SELECT @n=COUNT(*),@result=CHECKSUM_AGG(BINARY_CHECKSUM(x.MunicipalityCode,x.Total))
    FROM (SELECT MunicipalityCode,COUNT_BIG(*) Total FROM registry.RpoSeatAddress
          WHERE ValidTo IS NULL AND ValidToInvalid=0 GROUP BY MunicipalityCode) x;
    INSERT #Timing VALUES(@i,'Open seats by municipality',DATEDIFF_BIG(microsecond,@start,SYSUTCDATETIME()),@n);
END;
SELECT Workload,ResultRows,MIN(Us) min_us,AVG(Us) mean_us,MAX(Us) max_us
FROM #Timing WHERE Iteration>1 GROUP BY Workload,ResultRows;

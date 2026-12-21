-- Complete FS snapshots. Publication order is independent of the source list date.
SET XACT_ABORT ON;
SET QUOTED_IDENTIFIER ON;
BEGIN TRANSACTION;

IF OBJECT_ID('raw.UQ_RawSourceRecord_Observation','UQ') IS NULL
    THROW 51009, 'Apply migration 008 first.', 1;

IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id=OBJECT_ID('raw.SourceRecord')
               AND name='UX_RawSourceRecord_FsContent')
    CREATE UNIQUE INDEX UX_RawSourceRecord_FsContent ON raw.SourceRecord(SourceCode, ContentHash)
        WHERE SourceCode IN ('FS_DSRDP','FS_DPHS');

IF EXISTS (SELECT 1 FROM sys.indexes WHERE object_id=OBJECT_ID('raw.SourceRecord')
           AND name='IX_RawSourceRecord_LegalLifecyclePending' AND filter_definition NOT LIKE '%SourceCode%')
    CREATE INDEX IX_RawSourceRecord_LegalLifecyclePending ON raw.SourceRecord(SourceCode, Id)
        INCLUDE (SourceEntityId, NormalizedAtUtc, LegalLifecycleNormalizedAtUtc)
        WHERE SourceCode='RPO' AND LegalLifecycleNormalizedAtUtc IS NULL WITH (DROP_EXISTING=ON);

IF OBJECT_ID('etl.FsPublication','U') IS NULL
BEGIN
    CREATE TABLE etl.FsPublication
    (
        PublicationId bigint IDENTITY PRIMARY KEY,
        SourceCode varchar(30) NOT NULL CHECK (SourceCode IN ('FS_DSRDP','FS_DPHS')),
        ImportFileId uniqueidentifier NOT NULL REFERENCES etl.ImportFile(Id),
        ImportBatchId uniqueidentifier NOT NULL REFERENCES etl.ImportBatch(Id),
        PreviousPublicationId bigint NULL REFERENCES etl.FsPublication(PublicationId),
        SupersedesId bigint NULL REFERENCES etl.FsPublication(PublicationId),
        RevisionNo int NOT NULL CHECK (RevisionNo > 0),
        IsSelected bit NOT NULL,
        AcquiredAtUtc datetime2(3) NOT NULL,
        AcceptedAtUtc datetime2(3) NOT NULL DEFAULT SYSUTCDATETIME(),
        AcquisitionUri nvarchar(2000) NOT NULL,
        ETag varchar(200) NULL,
        SourceModifiedAtUtc datetime2(3) NULL,
        ArchiveSha256 binary(32) NOT NULL,
        XmlSha256 binary(32) NOT NULL,
        SchemaSha256 binary(32) NOT NULL,
        CanonicalVersion smallint NOT NULL,
        ItemCount bigint NOT NULL CHECK (ItemCount > 0),
        DistinctCount bigint NOT NULL,
        NewPayloadCount bigint NOT NULL,
        UNIQUE (ImportBatchId, RevisionNo),
        CHECK (NewPayloadCount BETWEEN 0 AND DistinctCount AND DistinctCount BETWEEN 1 AND ItemCount)
    );
    CREATE UNIQUE INDEX UX_FsPublication_Selected ON etl.FsPublication(ImportBatchId) WHERE IsSelected=1;
    CREATE INDEX IX_FsPublication_File ON etl.FsPublication(ImportFileId, PublicationId);
END;

IF OBJECT_ID('raw.FsMembership','U') IS NULL
BEGIN
    CREATE TABLE raw.FsMembership
    (
        SourceCode varchar(30) NOT NULL CHECK (SourceCode IN ('FS_DSRDP','FS_DPHS')),
        RawRecordId bigint NOT NULL REFERENCES raw.SourceRecord(Id),
        FromPublicationId bigint NOT NULL REFERENCES etl.FsPublication(PublicationId),
        UntilPublicationId bigint NULL REFERENCES etl.FsPublication(PublicationId),
        Quantity int NOT NULL CHECK (Quantity > 0),
        PRIMARY KEY (RawRecordId, FromPublicationId),
        CHECK (UntilPublicationId > FromPublicationId)
    );
    CREATE UNIQUE INDEX UX_FsMembership_Open ON raw.FsMembership(SourceCode,RawRecordId)
        INCLUDE (Quantity,UntilPublicationId) WHERE UntilPublicationId IS NULL;
END;
COMMIT;
GO

CREATE OR ALTER FUNCTION registry.FsObservation(@PublicationId bigint)
RETURNS TABLE AS RETURN
(
    SELECT p.PublicationId, p.SourceCode, p.ImportFileId, b.SnapshotDate, p.RevisionNo,
           m.RawRecordId, m.Quantity, r.ContentHash, r.JsonData,
           r.ImportFileId AS FirstImportFileId, r.SourceEntityId AS FirstOrdinal
    FROM etl.FsPublication p
    JOIN etl.ImportBatch b ON b.Id=p.ImportBatchId
    JOIN raw.FsMembership m ON m.SourceCode=p.SourceCode
        AND m.FromPublicationId<=p.PublicationId
        AND (m.UntilPublicationId IS NULL OR m.UntilPublicationId>p.PublicationId)
    JOIN raw.SourceRecord r ON r.Id=m.RawRecordId AND r.SourceCode=p.SourceCode
    WHERE p.PublicationId=@PublicationId
);
GO

-- The caller holds a feed-specific session lock through staging and publication.
CREATE OR ALTER PROCEDURE etl.ClaimFsFile
    @Source varchar(30), @Date date, @Key nvarchar(1000), @Uri nvarchar(2000),
    @Size bigint, @ETag varchar(200), @Modified datetime2(3), @Replace bigint
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    DECLARE @Resource nvarchar(255)=CONCAT('RpoHub:FS:',@Source);
    IF @Source NOT IN ('FS_DSRDP','FS_DPHS') OR APPLOCK_MODE('public',@Resource,'Session') <> 'Exclusive'
        THROW 51009, 'Missing FS lock or invalid source.', 1;

    DECLARE @Batch uniqueidentifier, @File uniqueidentifier, @Selected bigint, @Replay bigint;
    BEGIN TRANSACTION;
    SELECT @Batch=Id FROM etl.ImportBatch WHERE SourceCode=@Source AND BatchKind='Daily' AND SnapshotDate=@Date;
    SELECT @Selected=PublicationId FROM etl.FsPublication WHERE ImportBatchId=@Batch AND IsSelected=1;
    SELECT @File=Id FROM etl.ImportFile WHERE SourceCode=@Source AND ImportBatchId=@Batch AND RemoteKey=@Key;

    -- An old ZIP without a guard is always a replay. Retrying an accepted correction is also harmless.
    SELECT @Replay=MAX(PublicationId) FROM etl.FsPublication
    WHERE ImportFileId=@File AND (@Replace IS NULL OR SupersedesId=@Replace);

    IF @Replay IS NULL
    BEGIN
        IF (@Selected IS NOT NULL AND @Replace IS NULL) OR
           (@Replace IS NOT NULL AND (@Selected IS NULL OR @Replace<>@Selected))
            THROW 51009, 'Correction requires --replace with the selected publication id.', 1;
        IF EXISTS (SELECT 1 FROM etl.FsPublication WHERE PublicationId=@Selected AND ImportFileId=@File)
            SET @Replay=@Selected;
        ELSE
        BEGIN
            IF @Batch IS NULL
            BEGIN
                SET @Batch=NEWID();
                INSERT etl.ImportBatch(Id,SourceCode,BatchKind,SnapshotDate,Status)
                    VALUES(@Batch,@Source,'Daily',@Date,'Started');
            END;
            IF @File IS NULL
            BEGIN
                SET @File=NEWID();
                INSERT etl.ImportFile(Id,ImportBatchId,SourceCode,RemoteKey,RemoteUri,BatchKind,Status,
                                      SizeBytes,ETag,SourceModifiedAtUtc,AttemptCount,LastAttemptAtUtc)
                VALUES(@File,@Batch,@Source,@Key,@Uri,'Daily','Importing',@Size,@ETag,@Modified,1,SYSUTCDATETIME());
            END
            ELSE
                UPDATE etl.ImportFile SET AttemptCount=AttemptCount+1, LastAttemptAtUtc=SYSUTCDATETIME(),
                    Status=CASE WHEN Status='Imported' THEN Status ELSE 'Importing' END, ErrorMessage=NULL
                WHERE Id=@File;
        END;
    END;
    COMMIT;
    SELECT @File, @Replay, @Selected;
END;
GO

-- #FsRaw(Ordinal bigint PK, ContentHash binary(32), JsonData varchar(max) UTF8) is private to the import.
CREATE OR ALTER PROCEDURE etl.PublishFsFile
    @File uniqueidentifier, @Expected bigint, @Count bigint, @Acquired datetime2(3),
    @Uri nvarchar(2000), @ETag varchar(200), @Modified datetime2(3),
    @Archive binary(32), @Xml binary(32), @Schema binary(32)
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    DECLARE @Source varchar(30), @Batch uniqueidentifier, @Selected bigint, @Previous bigint,
            @Revision int=1, @Publication bigint, @Distinct bigint, @New bigint;
    SELECT @Source=SourceCode, @Batch=ImportBatchId FROM etl.ImportFile
        WHERE Id=@File AND Status IN ('Importing','Imported') AND RIGHT(RemoteKey,68)=LOWER(CONVERT(varchar(64),@Archive,2))+'.zip';
    DECLARE @Resource nvarchar(255)=CONCAT('RpoHub:FS:',@Source);
    IF @Source IS NULL OR @Source NOT IN ('FS_DSRDP','FS_DPHS') OR APPLOCK_MODE('public',@Resource,'Session') <> 'Exclusive'
        THROW 51009, 'Invalid FS claim or lock.', 1;

    IF @Count<=0 OR NOT EXISTS (SELECT COUNT_BIG(*) FROM #FsRaw
        HAVING COUNT_BIG(*)=@Count AND MIN(Ordinal)=1 AND MAX(Ordinal)=@Count)
        THROW 51009, 'Incomplete FS stage.', 1;

    CREATE TABLE #Next (
        ContentHash binary(32) PRIMARY KEY, FirstOrdinal bigint NOT NULL, Quantity int NOT NULL,
        RawRecordId bigint NULL
    );
    INSERT #Next(ContentHash,FirstOrdinal,Quantity)
        SELECT ContentHash,MIN(Ordinal),COUNT(*) FROM #FsRaw GROUP BY ContentHash OPTION(MAXDOP 2);
    SET @Distinct=ROWCOUNT_BIG();

    IF EXISTS (SELECT 1 FROM #FsRaw WHERE HASHBYTES('SHA2_256',CONVERT(varbinary(max),JsonData))<>ContentHash)
        THROW 51009, 'UTF-8 stage hash mismatch.', 1;
    IF @Distinct<>@Count AND EXISTS (
        SELECT 1 FROM #Next n JOIN #FsRaw a ON a.Ordinal=n.FirstOrdinal
        JOIN #FsRaw b ON b.ContentHash=n.ContentHash WHERE n.Quantity>1 AND
        (DATALENGTH(a.JsonData)<>DATALENGTH(b.JsonData) OR
         CONVERT(varbinary(max),a.JsonData)<>CONVERT(varbinary(max),b.JsonData)))
        THROW 51009, 'Distinct staged bytes share an FS hash.', 1;

    UPDATE n SET RawRecordId=r.Id FROM #Next n JOIN raw.SourceRecord r
        ON r.SourceCode=@Source AND r.ContentHash=n.ContentHash OPTION(RECOMPILE,MAXDOP 2);
    IF EXISTS (
        SELECT 1 FROM #Next n JOIN #FsRaw a ON a.Ordinal=n.FirstOrdinal
        JOIN raw.SourceRecord r ON r.Id=n.RawRecordId WHERE
        DATALENGTH(a.JsonData)<>DATALENGTH(r.JsonData) OR
        CONVERT(varbinary(max),a.JsonData)<>CONVERT(varbinary(max),r.JsonData))
        THROW 51009, 'Stored FS payload differs for the same hash.', 1;

    BEGIN TRANSACTION;
    SELECT @Selected=PublicationId,@Revision=RevisionNo+1
        FROM etl.FsPublication WITH (UPDLOCK,HOLDLOCK) WHERE ImportBatchId=@Batch AND IsSelected=1;
    IF ISNULL(@Selected,0)<>ISNULL(@Expected,0)
        THROW 51009, 'FS selection changed.', 1;
    SELECT @Previous=MAX(PublicationId) FROM etl.FsPublication WHERE SourceCode=@Source;

    INSERT raw.SourceRecord(SourceCode,SourceEntityId,JsonData,ContentHash,ImportFileId)
        SELECT @Source,CONVERT(varchar(100),n.FirstOrdinal),s.JsonData,n.ContentHash,@File
        FROM #Next n JOIN #FsRaw s ON s.Ordinal=n.FirstOrdinal WHERE n.RawRecordId IS NULL
        OPTION(RECOMPILE,MAXDOP 2);
    SET @New=ROWCOUNT_BIG();
    IF @New>0
        UPDATE n SET RawRecordId=r.Id FROM #Next n JOIN raw.SourceRecord r
            ON r.SourceCode=@Source AND r.ContentHash=n.ContentHash
            WHERE n.RawRecordId IS NULL OPTION(RECOMPILE,MAXDOP 2);
    IF EXISTS (SELECT 1 FROM #Next WHERE RawRecordId IS NULL)
        THROW 51009, 'Unresolved FS row.', 1;
    CREATE UNIQUE INDEX IX_Next_Raw ON #Next(RawRecordId) INCLUDE(Quantity);

    UPDATE etl.FsPublication SET IsSelected=0 WHERE PublicationId=@Selected;
    INSERT etl.FsPublication(SourceCode,ImportFileId,ImportBatchId,PreviousPublicationId,SupersedesId,
        RevisionNo,IsSelected,AcquiredAtUtc,AcquisitionUri,ETag,SourceModifiedAtUtc,
        ArchiveSha256,XmlSha256,SchemaSha256,CanonicalVersion,ItemCount,DistinctCount,NewPayloadCount)
    VALUES(@Source,@File,@Batch,@Previous,@Selected,@Revision,1,@Acquired,@Uri,@ETag,@Modified,
        @Archive,@Xml,@Schema,1,@Count,@Distinct,@New);
    SET @Publication=SCOPE_IDENTITY();

    UPDATE m SET UntilPublicationId=@Publication FROM raw.FsMembership m
    WHERE m.SourceCode=@Source AND m.UntilPublicationId IS NULL AND NOT EXISTS
        (SELECT 1 FROM #Next n WHERE n.RawRecordId=m.RawRecordId AND n.Quantity=m.Quantity)
        OPTION(RECOMPILE,MAXDOP 2);

    INSERT raw.FsMembership(SourceCode,RawRecordId,FromPublicationId,Quantity)
        SELECT @Source,n.RawRecordId,@Publication,n.Quantity FROM #Next n
        WHERE NOT EXISTS (SELECT 1 FROM raw.FsMembership m WHERE m.SourceCode=@Source
                          AND m.RawRecordId=n.RawRecordId AND m.UntilPublicationId IS NULL)
        OPTION(RECOMPILE,MAXDOP 2);

    IF EXISTS (SELECT 1 FROM #Next n FULL JOIN
        (SELECT RawRecordId,Quantity FROM raw.FsMembership WHERE SourceCode=@Source AND UntilPublicationId IS NULL) m
        ON m.RawRecordId=n.RawRecordId WHERE m.RawRecordId IS NULL OR n.RawRecordId IS NULL OR m.Quantity<>n.Quantity)
        THROW 51009, 'FS membership reconciliation failed.', 1;

    UPDATE etl.ImportFile SET Status='Imported',[RowCount]=@Count,ImportedAtUtc=SYSUTCDATETIME()
        WHERE Id=@File AND Status='Importing';
    UPDATE etl.ImportBatch SET Status='Completed',CompletedAtUtc=SYSUTCDATETIME()
        WHERE Id=@Batch AND Status<>'Completed';
    COMMIT;
    SELECT @Publication;
END;
GO

-- Root statutory bodies and stakeholders. Requires migration 010.
-- The trigger maintains the extension with the existing projection transaction.
SET XACT_ABORT ON;
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
IF OBJECT_ID('etl.ProjectRpoChunk','P') IS NULL OR OBJECT_ID('registry.RpoProjection','U') IS NULL
    THROW 51300, 'Install RPO projection migration 010 first.', 1;
BEGIN TRANSACTION;

IF OBJECT_ID('registry.RpoPartyCoverage','U') IS NULL
CREATE TABLE registry.RpoPartyCoverage (
    ProjectionId bigint NOT NULL,
    ProjectedRawRecordId bigint NOT NULL,
    CONSTRAINT PK_RpoPartyCoverage PRIMARY KEY (ProjectionId),
    CONSTRAINT FK_RpoPartyCoverage_Projection FOREIGN KEY (ProjectionId)
        REFERENCES registry.RpoProjection(ProjectionId) ON DELETE CASCADE
);

IF OBJECT_ID('registry.RpoPartyOccurrence','U') IS NULL
CREATE TABLE registry.RpoPartyOccurrence (
    PartyOccurrenceId bigint IDENTITY NOT NULL,
    ProjectionId bigint NOT NULL,
    RoleKind tinyint NOT NULL, -- 1 statutory body, 2 stakeholder
    Ordinal int NOT NULL,
    ValidFrom date NULL,
    ValidFromInvalid bit NOT NULL,
    ValidTo date NULL,
    ValidToInvalid bit NOT NULL,
    EstablishedOn date NULL,
    EstablishedOnInvalid bit NOT NULL,
    TerminatedOn date NULL,
    TerminatedOnInvalid bit NOT NULL,
    RelationshipTypeCode nvarchar(max) NULL,
    RelationshipTypeListCode nvarchar(max) NULL,
    RelationshipTypeLabel nvarchar(max) NULL,
    MemberFunctionCode nvarchar(max) NULL,
    MemberFunctionListCode nvarchar(max) NULL,
    MemberFunctionLabel nvarchar(max) NULL,
    RelatedIdentifier nvarchar(max) NULL,
    FullName nvarchar(max) NULL,
    HasPersonName bit NOT NULL,
    FormattedPersonName nvarchar(max) NULL,
    CONSTRAINT PK_RpoPartyOccurrence PRIMARY KEY (PartyOccurrenceId),
    CONSTRAINT UQ_RpoPartyOccurrence_ParentRoleOrdinal UNIQUE (ProjectionId, RoleKind, Ordinal),
    CONSTRAINT CK_RpoPartyOccurrence_RoleOrdinal CHECK (RoleKind IN (1,2) AND Ordinal>=0),
    CONSTRAINT FK_RpoPartyOccurrence_Coverage FOREIGN KEY (ProjectionId)
        REFERENCES registry.RpoPartyCoverage(ProjectionId) ON DELETE CASCADE
);

IF OBJECT_ID('registry.RpoNamePart','U') IS NULL
CREATE TABLE registry.RpoNamePart (
    PartyOccurrenceId bigint NOT NULL,
    PartKind tinyint NOT NULL, -- 1 given, 2 family, 3 given-family, 4 prefix, 5 postfix
    Ordinal int NOT NULL,
    [Text] nvarchar(max) NULL,
    Code nvarchar(max) NULL,
    ListCode nvarchar(max) NULL,
    CONSTRAINT PK_RpoNamePart PRIMARY KEY (PartyOccurrenceId, PartKind, Ordinal),
    CONSTRAINT CK_RpoNamePart_KindOrdinal CHECK (PartKind BETWEEN 1 AND 5 AND Ordinal>=0),
    CONSTRAINT FK_RpoNamePart_Occurrence FOREIGN KEY (PartyOccurrenceId)
        REFERENCES registry.RpoPartyOccurrence(PartyOccurrenceId) ON DELETE CASCADE
);

IF OBJECT_ID('registry.RpoPartyAddress','U') IS NULL
CREATE TABLE registry.RpoPartyAddress (
    PartyOccurrenceId bigint NOT NULL,
    ValidFrom date NULL,
    ValidFromInvalid bit NOT NULL,
    ValidTo date NULL,
    ValidToInvalid bit NOT NULL,
    FormattedAddress nvarchar(max) NULL,
    Street nvarchar(max) NULL,
    RegNumberText nvarchar(max) NULL,
    BuildingNumber nvarchar(max) NULL,
    BuildingIndex nvarchar(max) NULL,
    MunicipalityCode nvarchar(max) NULL,
    MunicipalityListCode nvarchar(max) NULL,
    MunicipalityLabel nvarchar(max) NULL,
    DistrictCode nvarchar(max) NULL,
    DistrictListCode nvarchar(max) NULL,
    DistrictLabel nvarchar(max) NULL,
    CountryCode nvarchar(max) NULL,
    CountryListCode nvarchar(max) NULL,
    CountryLabel nvarchar(max) NULL,
    CONSTRAINT PK_RpoPartyAddress PRIMARY KEY (PartyOccurrenceId),
    CONSTRAINT FK_RpoPartyAddress_Occurrence FOREIGN KEY (PartyOccurrenceId)
        REFERENCES registry.RpoPartyOccurrence(PartyOccurrenceId) ON DELETE CASCADE
);

IF OBJECT_ID('registry.RpoPartyPostalCode','U') IS NULL
CREATE TABLE registry.RpoPartyPostalCode (
    PartyOccurrenceId bigint NOT NULL,
    Ordinal int NOT NULL,
    PostalCode nvarchar(max) NOT NULL,
    CONSTRAINT PK_RpoPartyPostalCode PRIMARY KEY (PartyOccurrenceId, Ordinal),
    CONSTRAINT CK_RpoPartyPostalCode_Ordinal CHECK (Ordinal>=0),
    CONSTRAINT FK_RpoPartyPostalCode_Address FOREIGN KEY (PartyOccurrenceId)
        REFERENCES registry.RpoPartyAddress(PartyOccurrenceId) ON DELETE CASCADE
);

IF OBJECT_ID('etl.RpoPartyProjectionState','U') IS NULL
BEGIN
    CREATE TABLE etl.RpoPartyProjectionState (
        SourceCode varchar(30) NOT NULL,
        Status varchar(10) NOT NULL,
        AfterProjectionId bigint NULL,
        UpdatedAtUtc datetime2(3) NOT NULL,
        CONSTRAINT PK_RpoPartyProjectionState PRIMARY KEY (SourceCode),
        CONSTRAINT CK_RpoPartyProjectionState_Source CHECK (SourceCode='RPO'),
        CONSTRAINT CK_RpoPartyProjectionState_Cursor CHECK (
            (Status IN ('Empty','Ready') AND AfterProjectionId IS NULL)
            OR (Status='Building' AND AfterProjectionId IS NOT NULL))
    );
    INSERT etl.RpoPartyProjectionState VALUES ('RPO','Empty',NULL,SYSUTCDATETIME());
END;
GO
-- #PartyWork contains the exact projection parents owned by the caller.
CREATE OR ALTER PROCEDURE etl.RefreshRpoParty
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    IF @@TRANCOUNT=0 OR OBJECT_ID('tempdb..#PartyWork') IS NULL
        THROW 51301, 'Party extraction requires a transactional work set.', 1;
    IF NOT EXISTS (SELECT 1 FROM #PartyWork) RETURN;

    SELECT p.ProjectionId, p.ProjectedRawRecordId, CONVERT(nvarchar(max),r.JsonData) AS JsonData
    INTO #PartyRaw
    FROM #PartyWork w
    JOIN registry.RpoProjection p ON p.ProjectionId=w.ProjectionId AND p.SourceCode='RPO' AND p.SchemaVersion=1
    JOIN raw.SourceRecord r ON r.Id=p.ProjectedRawRecordId
        AND r.SourceCode=p.SourceCode AND r.SourceEntityId=p.SourceEntityId
        AND r.NormalizedAtUtc IS NOT NULL AND r.LegalLifecycleNormalizedAtUtc IS NOT NULL
    JOIN etl.ImportFile f ON f.Id=r.ImportFileId AND f.SourceCode='RPO' AND f.Status='Imported';
    IF @@ROWCOUNT<>(SELECT COUNT(*) FROM #PartyWork)
        THROW 51302, 'Incomplete party source observation.', 1;

    CREATE TABLE #PartyCollections (
        ProjectionId bigint NOT NULL, RoleKind tinyint NOT NULL, NodeType int NOT NULL,
        Payload nvarchar(max) NOT NULL, PRIMARY KEY (ProjectionId, RoleKind)
    );
    INSERT #PartyCollections
    SELECT r.ProjectionId, CASE j.[key] WHEN 'statutoryBodies' THEN 1 ELSE 2 END, j.type, j.value
    FROM #PartyRaw r CROSS APPLY OPENJSON(r.JsonData) j
    WHERE j.[key] IN ('statutoryBodies','stakeholders') AND j.type<>0;
    IF EXISTS (SELECT 1 FROM #PartyCollections WHERE NodeType<>4)
        THROW 51303, 'Expected an RPO party collection array.', 1;

    CREATE TABLE #PartyEntries (
        ProjectionId bigint NOT NULL, RoleKind tinyint NOT NULL, Ordinal int NOT NULL,
        NodeType int NOT NULL, Payload nvarchar(max) NULL, PRIMARY KEY (ProjectionId, RoleKind, Ordinal)
    );
    INSERT #PartyEntries
    SELECT c.ProjectionId,c.RoleKind,CONVERT(int,j.[key]),j.type,j.value
    FROM #PartyCollections c CROSS APPLY OPENJSON(c.Payload) j;
    IF EXISTS (SELECT 1 FROM #PartyEntries WHERE NodeType<>5)
        THROW 51304, 'Expected an RPO party occurrence object.', 1;

    -- Check known nested shapes before lax paths can turn bad input into NULL.
    IF EXISTS (
        SELECT 1 FROM #PartyEntries e CROSS APPLY OPENJSON(e.Payload) j
        WHERE j.type<>0 AND (
            (j.[key] IN ('personName','address','stakeholderType','statutoryBodyMember') AND j.type<>5)
            OR (j.[key] IN ('fullName','identifier','validFrom','validTo','establishment','termination') AND j.type<>1))
    ) THROW 51305, 'Unexpected RPO party property type.', 1;

    SELECT e.ProjectionId,e.RoleKind,e.Ordinal,v.PersonName,v.Address,v.RelationshipType,v.MemberFunction
    INTO #PartyNested
    FROM #PartyEntries e OUTER APPLY OPENJSON(e.Payload) WITH (
        PersonName nvarchar(max) '$.personName' AS JSON,
        Address nvarchar(max) '$.address' AS JSON,
        RelationshipType nvarchar(max) '$.stakeholderType' AS JSON,
        MemberFunction nvarchar(max) '$.statutoryBodyMember' AS JSON
    ) v;

    IF EXISTS (
        SELECT 1 FROM #PartyNested e CROSS APPLY OPENJSON(e.PersonName) j
        WHERE j.type<>0 AND (
            (j.[key] IN ('givenNames','familyNames','givenFamilyNames','prefixes','postfixes') AND j.type<>4)
            OR (j.[key]='formatedName' AND j.type<>1))
    ) OR EXISTS (
        SELECT 1 FROM #PartyNested e CROSS APPLY OPENJSON(e.Address) j
        WHERE j.type<>0 AND (
            (j.[key] IN ('municipality','district','country') AND j.type<>5)
            OR (j.[key]='postalCodes' AND j.type<>4)
            OR (j.[key] IN ('formatedAddress','street','validFrom','validTo') AND j.type<>1)
            OR (j.[key] IN ('regNumber','buildingNumber','buildingIndex') AND j.type NOT IN (1,2)))
    ) THROW 51306, 'Unexpected RPO party name or address shape.', 1;

    SELECT e.ProjectionId,e.RoleKind,e.Ordinal,k.PartKind,
        CONVERT(int,j.[key]) AS PartOrdinal,j.type AS NodeType,j.value AS Payload
    INTO #PartyParts
    FROM #PartyNested e CROSS APPLY OPENJSON(e.PersonName) n
    JOIN (VALUES ('givenNames',1),('familyNames',2),('givenFamilyNames',3),('prefixes',4),('postfixes',5))
        k(PropertyName,PartKind) ON n.[key]=k.PropertyName
    CROSS APPLY OPENJSON(CASE WHEN n.type=4 THEN n.value END) j
    WHERE n.type=4;
    IF EXISTS (SELECT 1 FROM #PartyParts WHERE NodeType<>CASE WHEN PartKind<4 THEN 1 ELSE 5 END)
        THROW 51307, 'Unexpected RPO party name part type.', 1;

    SELECT e.ProjectionId,e.RoleKind,e.Ordinal,CONVERT(int,j.[key]) AS PostalOrdinal,
        j.type AS NodeType,j.value AS PostalCode
    INTO #PartyPostals
    FROM #PartyNested e CROSS APPLY OPENJSON(e.Address,'$.postalCodes') j;
    IF EXISTS (SELECT 1 FROM #PartyPostals WHERE NodeType<>1)
        THROW 51308, 'Unexpected RPO party postal code type.', 1;

    IF EXISTS (
        SELECT 1
        FROM (
            SELECT v.Payload FROM #PartyNested e CROSS APPLY (VALUES
                (e.RelationshipType),(e.MemberFunction),
                (JSON_QUERY(e.Address,'$.municipality')),(JSON_QUERY(e.Address,'$.district')),
                (JSON_QUERY(e.Address,'$.country'))) v(Payload)
            UNION ALL
            SELECT Payload FROM #PartyParts WHERE PartKind>=4
        ) coded CROSS APPLY OPENJSON(coded.Payload) j
        WHERE j.[key] IN ('code','codelistCode','value') AND j.type NOT IN (0,1)
    ) THROW 51309, 'Unexpected RPO party code-list value.', 1;

    -- Invalidate only the work set. Cascades remove the previous child sets.
    DELETE c FROM registry.RpoPartyCoverage c JOIN #PartyWork w ON w.ProjectionId=c.ProjectionId;
    INSERT registry.RpoPartyCoverage (ProjectionId,ProjectedRawRecordId)
    SELECT ProjectionId,ProjectedRawRecordId FROM #PartyRaw;

    CREATE TABLE #PartyKeys (
        ProjectionId bigint NOT NULL, RoleKind tinyint NOT NULL, Ordinal int NOT NULL,
        PartyOccurrenceId bigint NOT NULL, PRIMARY KEY (ProjectionId,RoleKind,Ordinal)
    );
    INSERT registry.RpoPartyOccurrence (
        ProjectionId, RoleKind, Ordinal,
        ValidFrom, ValidFromInvalid, ValidTo, ValidToInvalid,
        EstablishedOn, EstablishedOnInvalid, TerminatedOn, TerminatedOnInvalid,
        RelationshipTypeCode, RelationshipTypeListCode, RelationshipTypeLabel,
        MemberFunctionCode, MemberFunctionListCode, MemberFunctionLabel,
        RelatedIdentifier, FullName, HasPersonName, FormattedPersonName
    )
    OUTPUT inserted.ProjectionId,inserted.RoleKind,inserted.Ordinal,inserted.PartyOccurrenceId INTO #PartyKeys
    SELECT e.ProjectionId,e.RoleKind,e.Ordinal,
    CASE WHEN d.ValidFromInvalid=0 THEN d.ValidFrom END, d.ValidFromInvalid,
    CASE WHEN d.ValidToInvalid=0 THEN d.ValidTo END, d.ValidToInvalid,
    CASE WHEN d.EstablishedOnInvalid=0 THEN d.EstablishedOn END, d.EstablishedOnInvalid,
    CASE WHEN d.TerminatedOnInvalid=0 THEN d.TerminatedOn END, d.TerminatedOnInvalid,
        v.RelationshipTypeCode, v.RelationshipTypeListCode, v.RelationshipTypeLabel, v.MemberFunctionCode, v.MemberFunctionListCode, v.MemberFunctionLabel,
        v.RelatedIdentifier,v.FullName,IIF(v.PersonName IS NULL,0,1),v.FormattedPersonName
    FROM #PartyEntries e OUTER APPLY OPENJSON(e.Payload) WITH (
    ValidFromText nvarchar(max) '$.validFrom',
    ValidToText nvarchar(max) '$.validTo',
    EstablishedOnText nvarchar(max) '$.establishment',
    TerminatedOnText nvarchar(max) '$.termination',
    RelationshipTypeCode nvarchar(max) '$.stakeholderType.code',
    RelationshipTypeListCode nvarchar(max) '$.stakeholderType.codelistCode',
    RelationshipTypeLabel nvarchar(max) '$.stakeholderType.value',
    MemberFunctionCode nvarchar(max) '$.statutoryBodyMember.code',
    MemberFunctionListCode nvarchar(max) '$.statutoryBodyMember.codelistCode',
    MemberFunctionLabel nvarchar(max) '$.statutoryBodyMember.value',
    RelatedIdentifier nvarchar(max) '$.identifier',
    FullName nvarchar(max) '$.fullName',
    PersonName nvarchar(max) '$.personName' AS JSON,
    FormattedPersonName nvarchar(max) '$.personName.formatedName'
    ) v
CROSS APPLY (SELECT
    TRY_CONVERT(date, v.ValidFromText, 23) AS ValidFrom,
    TRY_CONVERT(date, v.ValidToText, 23) AS ValidTo,
    TRY_CONVERT(date, v.EstablishedOnText, 23) AS EstablishedOn,
    TRY_CONVERT(date, v.TerminatedOnText, 23) AS TerminatedOn
) parsed
CROSS APPLY (SELECT parsed.*,
    CONVERT(bit, CASE WHEN v.ValidFromText IS NULL OR
        (DATALENGTH(v.ValidFromText)=20 AND CONVERT(nvarchar(10), parsed.ValidFrom, 23)=v.ValidFromText) THEN 0 ELSE 1 END) AS ValidFromInvalid,
    CONVERT(bit, CASE WHEN v.ValidToText IS NULL OR
        (DATALENGTH(v.ValidToText)=20 AND CONVERT(nvarchar(10), parsed.ValidTo, 23)=v.ValidToText) THEN 0 ELSE 1 END) AS ValidToInvalid,
    CONVERT(bit, CASE WHEN v.EstablishedOnText IS NULL OR
        (DATALENGTH(v.EstablishedOnText)=20 AND CONVERT(nvarchar(10), parsed.EstablishedOn, 23)=v.EstablishedOnText) THEN 0 ELSE 1 END) AS EstablishedOnInvalid,
    CONVERT(bit, CASE WHEN v.TerminatedOnText IS NULL OR
        (DATALENGTH(v.TerminatedOnText)=20 AND CONVERT(nvarchar(10), parsed.TerminatedOn, 23)=v.TerminatedOnText) THEN 0 ELSE 1 END) AS TerminatedOnInvalid
) d;

    INSERT registry.RpoNamePart (PartyOccurrenceId,PartKind,Ordinal,[Text],Code,ListCode)
    SELECT k.PartyOccurrenceId,p.PartKind,p.PartOrdinal,
        CASE WHEN p.PartKind<4 THEN p.Payload ELSE v.Label END,v.Code,v.ListCode
    FROM #PartyParts p JOIN #PartyKeys k
        ON k.ProjectionId=p.ProjectionId AND k.RoleKind=p.RoleKind AND k.Ordinal=p.Ordinal
    OUTER APPLY OPENJSON(CASE WHEN p.PartKind>=4 THEN p.Payload END) WITH (
        Code nvarchar(max) '$.code', ListCode nvarchar(max) '$.codelistCode', Label nvarchar(max) '$.value'
    ) v;

    INSERT registry.RpoPartyAddress (
        PartyOccurrenceId,ValidFrom,ValidFromInvalid,ValidTo,ValidToInvalid,
        FormattedAddress,Street,RegNumberText,BuildingNumber,BuildingIndex,
        MunicipalityCode,MunicipalityListCode,MunicipalityLabel,
        DistrictCode,DistrictListCode,DistrictLabel,CountryCode,CountryListCode,CountryLabel
    )
    SELECT k.PartyOccurrenceId,
    CASE WHEN d.ValidFromInvalid=0 THEN d.ValidFrom END, d.ValidFromInvalid,
    CASE WHEN d.ValidToInvalid=0 THEN d.ValidTo END, d.ValidToInvalid,
        v.FormattedAddress,v.Street,v.RegNumberText,v.BuildingNumber,v.BuildingIndex,
        v.MunicipalityCode, v.MunicipalityListCode, v.MunicipalityLabel, v.DistrictCode, v.DistrictListCode, v.DistrictLabel, v.CountryCode, v.CountryListCode, v.CountryLabel
    FROM #PartyNested e JOIN #PartyKeys k
        ON k.ProjectionId=e.ProjectionId AND k.RoleKind=e.RoleKind AND k.Ordinal=e.Ordinal
    OUTER APPLY OPENJSON(e.Address) WITH (
    ValidFromText nvarchar(max) '$.validFrom',
    ValidToText nvarchar(max) '$.validTo',
    FormattedAddress nvarchar(max) '$.formatedAddress',
    Street nvarchar(max) '$.street',
    RegNumberText nvarchar(max) '$.regNumber',
    BuildingNumber nvarchar(max) '$.buildingNumber',
    BuildingIndex nvarchar(max) '$.buildingIndex',
    MunicipalityCode nvarchar(max) '$.municipality.code',
    MunicipalityListCode nvarchar(max) '$.municipality.codelistCode',
    MunicipalityLabel nvarchar(max) '$.municipality.value',
    DistrictCode nvarchar(max) '$.district.code',
    DistrictListCode nvarchar(max) '$.district.codelistCode',
    DistrictLabel nvarchar(max) '$.district.value',
    CountryCode nvarchar(max) '$.country.code',
    CountryListCode nvarchar(max) '$.country.codelistCode',
    CountryLabel nvarchar(max) '$.country.value'
    ) v
CROSS APPLY (SELECT
    TRY_CONVERT(date, v.ValidFromText, 23) AS ValidFrom,
    TRY_CONVERT(date, v.ValidToText, 23) AS ValidTo
) parsed
CROSS APPLY (SELECT parsed.*,
    CONVERT(bit, CASE WHEN v.ValidFromText IS NULL OR
        (DATALENGTH(v.ValidFromText)=20 AND CONVERT(nvarchar(10), parsed.ValidFrom, 23)=v.ValidFromText) THEN 0 ELSE 1 END) AS ValidFromInvalid,
    CONVERT(bit, CASE WHEN v.ValidToText IS NULL OR
        (DATALENGTH(v.ValidToText)=20 AND CONVERT(nvarchar(10), parsed.ValidTo, 23)=v.ValidToText) THEN 0 ELSE 1 END) AS ValidToInvalid
) d
    WHERE e.Address IS NOT NULL;

    INSERT registry.RpoPartyPostalCode (PartyOccurrenceId,Ordinal,PostalCode)
    SELECT k.PartyOccurrenceId,p.PostalOrdinal,p.PostalCode
    FROM #PartyPostals p JOIN #PartyKeys k
        ON k.ProjectionId=p.ProjectionId AND k.RoleKind=p.RoleKind AND k.Ordinal=p.Ordinal;
END;
GO
-- Uses the existing projection's transaction and sync lock on daily exports.
CREATE OR ALTER TRIGGER registry.TR_RpoProjection_MaintainParty
ON registry.RpoProjection
AFTER INSERT, UPDATE
AS
BEGIN
    SET NOCOUNT ON;
    CREATE TABLE #PartyWork (ProjectionId bigint PRIMARY KEY);
    INSERT #PartyWork
    SELECT i.ProjectionId FROM inserted i
    LEFT JOIN registry.RpoPartyCoverage c ON c.ProjectionId=i.ProjectionId
    WHERE c.ProjectionId IS NULL OR c.ProjectedRawRecordId<>i.ProjectedRawRecordId;
    IF @@ROWCOUNT>0 EXEC etl.RefreshRpoParty;
END;
GO

CREATE OR ALTER PROCEDURE etl.BackfillRpoPartyChunk
    @ChunkSize int=250,
    @Projected int OUTPUT,
    @Complete bit OUTPUT
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    IF @@TRANCOUNT<>0 OR @ChunkSize IS NULL OR @ChunkSize NOT BETWEEN 1 AND 1000
        THROW 51310, 'Use standalone RPO party chunks of 1 to 1000 entities.', 1;
    SET @Projected=0;
    SET @Complete=0;
    DECLARE @lock int,@after bigint,@status varchar(10),@head uniqueidentifier;
    BEGIN TRANSACTION;
    EXEC @lock=sys.sp_getapplock @Resource='RpoHub:RPO:Sync',
        @LockMode='Shared',@LockOwner='Transaction',@LockTimeout=0;
    IF @lock<0 THROW 51311, 'RPO sync is busy. Resume party backfill later.', 1;

    IF EXISTS (SELECT 1 FROM etl.ImportBatch WHERE SourceCode='RPO' AND BatchKind IN ('Initialization','Daily')
               AND (AppliedAtUtc IS NULL OR Status<>'Completed'))
        THROW 51312, 'Complete outstanding RPO imports first.', 1;
    SELECT TOP(1) @head=Id FROM etl.ImportBatch WHERE SourceCode='RPO'
        AND BatchKind IN ('Initialization','Daily') ORDER BY SnapshotDate DESC;
    IF NOT EXISTS (SELECT 1 FROM etl.RpoProjectionState WHERE SourceCode='RPO'
                   AND Status='Ready' AND SchemaVersion=1 AND CoveredBatchId=@head)
        THROW 51313, 'Complete the base RPO projection first.', 1;

    SELECT @after=AfterProjectionId,@status=Status FROM etl.RpoPartyProjectionState WITH (UPDLOCK,HOLDLOCK)
    WHERE SourceCode='RPO';
    IF @status IS NULL THROW 51314, 'Missing RPO party checkpoint.', 1;
    IF @status='Ready'
    BEGIN
        SET @Complete=1;
        COMMIT;
        RETURN;
    END;

    CREATE TABLE #PartyWork (ProjectionId bigint PRIMARY KEY);
    INSERT #PartyWork
    SELECT TOP (@ChunkSize) ProjectionId
    FROM registry.RpoProjection WHERE ProjectionId>ISNULL(@after,0)
    ORDER BY ProjectionId;
    IF @@ROWCOUNT=0
    BEGIN
        -- A complete projection has zero mismatches. Force a single hash join
        -- to avoid the repeated scan observed in the original base validator.
        DECLARE @mismatches bigint;
        SELECT @mismatches=COUNT_BIG(*)
        FROM registry.RpoProjection p
        LEFT JOIN registry.RpoPartyCoverage c ON c.ProjectionId=p.ProjectionId
        WHERE c.ProjectionId IS NULL OR c.ProjectedRawRecordId<>p.ProjectedRawRecordId
        OPTION (HASH JOIN, MAXDOP 2);
        IF @mismatches<>0 THROW 51315, 'Incomplete RPO party projection.', 1;
        UPDATE etl.RpoPartyProjectionState SET Status='Ready',AfterProjectionId=NULL,UpdatedAtUtc=SYSUTCDATETIME()
        WHERE SourceCode='RPO';
        SET @Complete=1;
        COMMIT;
        RETURN;
    END;

    SELECT @after=MAX(ProjectionId) FROM #PartyWork;
    DELETE w FROM #PartyWork w JOIN registry.RpoPartyCoverage c ON c.ProjectionId=w.ProjectionId
    JOIN registry.RpoProjection p ON p.ProjectionId=w.ProjectionId AND p.ProjectedRawRecordId=c.ProjectedRawRecordId;
    SELECT @Projected=COUNT(*) FROM #PartyWork;
    IF @Projected>0 EXEC etl.RefreshRpoParty;
    UPDATE etl.RpoPartyProjectionState
    SET Status='Building',AfterProjectionId=@after,UpdatedAtUtc=SYSUTCDATETIME()
    WHERE SourceCode='RPO';
    COMMIT;
END;
GO
COMMIT;
GO

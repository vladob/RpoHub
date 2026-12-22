-- Remaining root and unit projections. Apply after RPO 013.
SET XACT_ABORT ON;
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
IF OBJECT_ID('etl.RefreshRpoEconomic','P') IS NULL
 OR OBJECT_ID('etl.RpoSourceDate','IF') IS NULL OR OBJECT_ID('etl.RpoExactAmount','IF') IS NULL
 OR OBJECT_ID('registry.TR_RpoProjection_MaintainParty','TR') IS NULL
    THROW 51700, 'Install RPO economic migration 013 first.', 1;
BEGIN TRANSACTION;

IF OBJECT_ID('registry.RpoUnitCoverage','U') IS NULL
CREATE TABLE registry.RpoUnitCoverage (
    ProjectionId bigint NOT NULL,
    ProjectedRawRecordId bigint NOT NULL,
    CONSTRAINT PK_RpoUnitCoverage PRIMARY KEY (ProjectionId),
    CONSTRAINT FK_RpoUnitCoverage_Projection FOREIGN KEY (ProjectionId)
        REFERENCES registry.RpoProjection(ProjectionId) ON DELETE CASCADE
);

IF OBJECT_ID('registry.RpoStatisticalClassification','U') IS NULL
CREATE TABLE registry.RpoStatisticalClassification (
    ProjectionId bigint NOT NULL,
    ActualizedOn date NULL,
    ActualizedOnInvalid bit NOT NULL,
    MainActivityCode nvarchar(max) NULL,
    MainActivityListCode nvarchar(max) NULL,
    MainActivityLabel nvarchar(max) NULL,
    Esa2010Code nvarchar(max) NULL,
    Esa2010ListCode nvarchar(max) NULL,
    Esa2010Label nvarchar(max) NULL,
    CONSTRAINT PK_RpoStatisticalClassification PRIMARY KEY (ProjectionId),
    CONSTRAINT FK_RpoStatisticalClassification_Coverage FOREIGN KEY (ProjectionId)
        REFERENCES registry.RpoUnitCoverage(ProjectionId) ON DELETE CASCADE
);

IF OBJECT_ID('registry.RpoAlternativeName','U') IS NULL
CREATE TABLE registry.RpoAlternativeName (
    ProjectionId bigint NOT NULL,
    Ordinal int NOT NULL,
    ValidFrom date NULL,
    ValidFromInvalid bit NOT NULL,
    ValidTo date NULL,
    ValidToInvalid bit NOT NULL,
    [Value] nvarchar(max) NULL,
    CONSTRAINT PK_RpoAlternativeName PRIMARY KEY (ProjectionId,Ordinal),
    CONSTRAINT CK_RpoAlternativeName_Ordinal CHECK (Ordinal>=0),
    CONSTRAINT FK_RpoAlternativeName_Parent FOREIGN KEY (ProjectionId)
        REFERENCES registry.RpoUnitCoverage(ProjectionId) ON DELETE CASCADE
);

IF OBJECT_ID('registry.RpoShare','U') IS NULL
CREATE TABLE registry.RpoShare (
    ShareId bigint IDENTITY NOT NULL,
    ProjectionId bigint NOT NULL,
    Ordinal int NOT NULL,
    ValidFrom date NULL,
    ValidFromInvalid bit NOT NULL,
    ValidTo date NULL,
    ValidToInvalid bit NOT NULL,
    ShareTypeCode nvarchar(max) NULL,
    ShareTypeListCode nvarchar(max) NULL,
    ShareTypeLabel nvarchar(max) NULL,
    ShareTypeTokenType tinyint NULL,
    ShareForm nvarchar(max) NULL,
    ShareFormTokenType tinyint NULL,
    NominalValueText nvarchar(max) NULL,
    NominalValueTokenType tinyint NULL,
    NominalValueDecimal decimal(38,10) NULL,
    NominalValueInvalid bit NOT NULL,
    ShareCurrencyCode nvarchar(max) NULL,
    ShareCurrencyListCode nvarchar(max) NULL,
    ShareCurrencyLabel nvarchar(max) NULL,
    ShareCurrencyTokenType tinyint NULL,
    AmountOfFundsText nvarchar(max) NULL,
    AmountOfFundsTokenType tinyint NULL,
    AmountOfFundsDecimal decimal(38,10) NULL,
    AmountOfFundsInvalid bit NOT NULL,
    Transferability nvarchar(max) NULL,
    TransferabilityTokenType tinyint NULL,
    PersonNameTokenType tinyint NULL,
    FormattedPersonName nvarchar(max) NULL,
    CONSTRAINT PK_RpoShare PRIMARY KEY (ShareId),
    CONSTRAINT UQ_RpoShare_ParentOrdinal UNIQUE (ProjectionId,Ordinal),
    CONSTRAINT CK_RpoShare_Ordinal CHECK (Ordinal>=0),
    CONSTRAINT FK_RpoShare_Coverage FOREIGN KEY (ProjectionId)
        REFERENCES registry.RpoUnitCoverage(ProjectionId) ON DELETE CASCADE
);

IF OBJECT_ID('registry.RpoShareNamePart','U') IS NULL
CREATE TABLE registry.RpoShareNamePart (
    ShareId bigint NOT NULL,
    PartKind tinyint NOT NULL,
    Ordinal int NOT NULL,
    [Text] nvarchar(max) NULL,
    Code nvarchar(max) NULL,
    ListCode nvarchar(max) NULL,
    CONSTRAINT PK_RpoShareNamePart PRIMARY KEY (ShareId,PartKind,Ordinal),
    CONSTRAINT CK_RpoShareNamePart_KindOrdinal CHECK (PartKind BETWEEN 1 AND 5 AND Ordinal>=0),
    CONSTRAINT FK_RpoShareNamePart_Owner FOREIGN KEY (ShareId)
        REFERENCES registry.RpoShare(ShareId) ON DELETE CASCADE
);

IF OBJECT_ID('registry.RpoUnit','U') IS NULL
CREATE TABLE registry.RpoUnit (
    UnitId bigint IDENTITY NOT NULL,
    ProjectionId bigint NOT NULL,
    Ordinal int NOT NULL,
    IdentifierText nvarchar(max) NULL,
    IdentifierStatus varchar(12) NOT NULL,
    UnitTypeCode nvarchar(max) NULL,
    UnitTypeListCode nvarchar(max) NULL,
    UnitTypeLabel nvarchar(max) NULL,
    EstablishedOn date NULL,
    EstablishedOnInvalid bit NOT NULL,
    TerminatedOn date NULL,
    TerminatedOnInvalid bit NOT NULL,
    CONSTRAINT PK_RpoUnit PRIMARY KEY (UnitId),
    CONSTRAINT UQ_RpoUnit_ParentOrdinal UNIQUE (ProjectionId,Ordinal),
    CONSTRAINT CK_RpoUnit_Ordinal CHECK (Ordinal>=0),
    CONSTRAINT CK_RpoUnit_IdentifierStatus CHECK (IdentifierStatus IN ('Missing','Null','Empty','Placeholder','Reported','Unrecognized')),
    CONSTRAINT FK_RpoUnit_Coverage FOREIGN KEY (ProjectionId)
        REFERENCES registry.RpoUnitCoverage(ProjectionId) ON DELETE CASCADE
);

IF OBJECT_ID('registry.RpoUnitName','U') IS NULL
CREATE TABLE registry.RpoUnitName (
    UnitId bigint NOT NULL,
    Ordinal int NOT NULL,
    ValidFrom date NULL,
    ValidFromInvalid bit NOT NULL,
    ValidTo date NULL,
    ValidToInvalid bit NOT NULL,
    [Value] nvarchar(max) NULL,
    CONSTRAINT PK_RpoUnitName PRIMARY KEY (UnitId,Ordinal),
    CONSTRAINT CK_RpoUnitName_Ordinal CHECK (Ordinal>=0),
    CONSTRAINT FK_RpoUnitName_Parent FOREIGN KEY (UnitId)
        REFERENCES registry.RpoUnit(UnitId) ON DELETE CASCADE
);

IF OBJECT_ID('registry.RpoUnitActivity','U') IS NULL
CREATE TABLE registry.RpoUnitActivity (
    UnitId bigint NOT NULL,
    Ordinal int NOT NULL,
    ValidFrom date NULL,
    ValidFromInvalid bit NOT NULL,
    ValidTo date NULL,
    ValidToInvalid bit NOT NULL,
    SuspendedFrom date NULL,
    SuspendedFromInvalid bit NOT NULL,
    SuspendedTo date NULL,
    SuspendedToInvalid bit NOT NULL,
    EconomicActivityDescription nvarchar(max) NULL,
    CONSTRAINT PK_RpoUnitActivity PRIMARY KEY (UnitId,Ordinal),
    CONSTRAINT CK_RpoUnitActivity_Ordinal CHECK (Ordinal>=0),
    CONSTRAINT FK_RpoUnitActivity_Parent FOREIGN KEY (UnitId)
        REFERENCES registry.RpoUnit(UnitId) ON DELETE CASCADE
);

IF OBJECT_ID('registry.RpoUnitAddress','U') IS NULL
CREATE TABLE registry.RpoUnitAddress (
    UnitId bigint NOT NULL,
    Ordinal int NOT NULL,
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
    CONSTRAINT PK_RpoUnitAddress PRIMARY KEY (UnitId,Ordinal),
    CONSTRAINT CK_RpoUnitAddress_Ordinal CHECK (Ordinal>=0),
    CONSTRAINT FK_RpoUnitAddress_Parent FOREIGN KEY (UnitId)
        REFERENCES registry.RpoUnit(UnitId) ON DELETE CASCADE
);

IF OBJECT_ID('registry.RpoUnitPostalCode','U') IS NULL
CREATE TABLE registry.RpoUnitPostalCode (
    UnitId bigint NOT NULL,
    AddressOrdinal int NOT NULL,
    Ordinal int NOT NULL,
    PostalCode nvarchar(max) NOT NULL,
    CONSTRAINT PK_RpoUnitPostalCode PRIMARY KEY (UnitId,AddressOrdinal,Ordinal),
    CONSTRAINT CK_RpoUnitPostalCode_Ordinal CHECK (Ordinal>=0),
    CONSTRAINT FK_RpoUnitPostalCode_Address FOREIGN KEY (UnitId,AddressOrdinal)
        REFERENCES registry.RpoUnitAddress(UnitId,Ordinal) ON DELETE CASCADE
);

IF OBJECT_ID('registry.RpoUnitStakeholder','U') IS NULL
CREATE TABLE registry.RpoUnitStakeholder (
    StakeholderId bigint IDENTITY NOT NULL,
    UnitId bigint NOT NULL,
    Ordinal int NOT NULL,
    ValidFrom date NULL,
    ValidFromInvalid bit NOT NULL,
    ValidTo date NULL,
    ValidToInvalid bit NOT NULL,
    EstablishedOn date NULL,
    EstablishedOnInvalid bit NOT NULL,
    TerminatedOn date NULL,
    TerminatedOnInvalid bit NOT NULL,
    StakeholderTypeCode nvarchar(max) NULL,
    StakeholderTypeListCode nvarchar(max) NULL,
    StakeholderTypeLabel nvarchar(max) NULL,
    RelatedIdentifier nvarchar(max) NULL,
    FullName nvarchar(max) NULL,
    HasPersonName bit NOT NULL,
    FormattedPersonName nvarchar(max) NULL,
    CONSTRAINT PK_RpoUnitStakeholder PRIMARY KEY (StakeholderId),
    CONSTRAINT UQ_RpoUnitStakeholder_ParentOrdinal UNIQUE (UnitId,Ordinal),
    CONSTRAINT CK_RpoUnitStakeholder_Ordinal CHECK (Ordinal>=0),
    CONSTRAINT FK_RpoUnitStakeholder_Unit FOREIGN KEY (UnitId)
        REFERENCES registry.RpoUnit(UnitId) ON DELETE CASCADE
);

IF OBJECT_ID('registry.RpoUnitStakeholderNamePart','U') IS NULL
CREATE TABLE registry.RpoUnitStakeholderNamePart (
    StakeholderId bigint NOT NULL,
    PartKind tinyint NOT NULL,
    Ordinal int NOT NULL,
    [Text] nvarchar(max) NULL,
    Code nvarchar(max) NULL,
    ListCode nvarchar(max) NULL,
    CONSTRAINT PK_RpoUnitStakeholderNamePart PRIMARY KEY (StakeholderId,PartKind,Ordinal),
    CONSTRAINT CK_RpoUnitStakeholderNamePart_KindOrdinal CHECK (PartKind BETWEEN 1 AND 5 AND Ordinal>=0),
    CONSTRAINT FK_RpoUnitStakeholderNamePart_Owner FOREIGN KEY (StakeholderId)
        REFERENCES registry.RpoUnitStakeholder(StakeholderId) ON DELETE CASCADE
);

IF OBJECT_ID('registry.RpoUnitStakeholderAddress','U') IS NULL
CREATE TABLE registry.RpoUnitStakeholderAddress (
    StakeholderId bigint NOT NULL,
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
    CONSTRAINT PK_RpoUnitStakeholderAddress PRIMARY KEY (StakeholderId),
    CONSTRAINT FK_RpoUnitStakeholderAddress_Stakeholder FOREIGN KEY (StakeholderId)
        REFERENCES registry.RpoUnitStakeholder(StakeholderId) ON DELETE CASCADE
);

IF OBJECT_ID('registry.RpoUnitStakeholderPostalCode','U') IS NULL
CREATE TABLE registry.RpoUnitStakeholderPostalCode (
    StakeholderId bigint NOT NULL,
    Ordinal int NOT NULL,
    PostalCode nvarchar(max) NOT NULL,
    CONSTRAINT PK_RpoUnitStakeholderPostalCode PRIMARY KEY (StakeholderId,Ordinal),
    CONSTRAINT CK_RpoUnitStakeholderPostalCode_Ordinal CHECK (Ordinal>=0),
    CONSTRAINT FK_RpoUnitStakeholderPostalCode_Parent FOREIGN KEY (StakeholderId)
        REFERENCES registry.RpoUnitStakeholderAddress(StakeholderId) ON DELETE CASCADE
);

IF OBJECT_ID('etl.RpoUnitProjectionState','U') IS NULL
BEGIN
    CREATE TABLE etl.RpoUnitProjectionState (
        SourceCode varchar(30) NOT NULL,
        Status varchar(10) NOT NULL,
        AfterProjectionId bigint NULL,
        UpdatedAtUtc datetime2(3) NOT NULL,
        CONSTRAINT PK_RpoUnitProjectionState PRIMARY KEY (SourceCode),
        CONSTRAINT CK_RpoUnitProjectionState_Source CHECK (SourceCode='RPO'),
        CONSTRAINT CK_RpoUnitProjectionState_Cursor CHECK (
            (Status IN ('Empty','Ready') AND AfterProjectionId IS NULL)
            OR (Status='Building' AND AfterProjectionId IS NOT NULL))
    );
    INSERT etl.RpoUnitProjectionState VALUES ('RPO','Empty',NULL,SYSUTCDATETIME());
END;
GO
CREATE OR ALTER PROCEDURE etl.RefreshRpoUnitAndRemaining
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    IF @@TRANCOUNT=0 OR OBJECT_ID('tempdb..#UnitWork') IS NULL
        THROW 51701, 'Unit extraction requires a transactional work set.', 1;
    IF NOT EXISTS (SELECT 1 FROM #UnitWork) RETURN;

    SELECT p.ProjectionId,p.ProjectedRawRecordId,CONVERT(nvarchar(max),r.JsonData) AS JsonData
    INTO #UnitRaw
    FROM #UnitWork w
    JOIN registry.RpoProjection p ON p.ProjectionId=w.ProjectionId AND p.SourceCode='RPO' AND p.SchemaVersion=1
    JOIN raw.SourceRecord r ON r.Id=p.ProjectedRawRecordId AND r.SourceCode=p.SourceCode AND r.SourceEntityId=p.SourceEntityId
        AND r.NormalizedAtUtc IS NOT NULL AND r.LegalLifecycleNormalizedAtUtc IS NOT NULL
    JOIN etl.ImportFile f ON f.Id=r.ImportFileId AND f.SourceCode='RPO' AND f.Status='Imported';
    IF @@ROWCOUNT<>(SELECT COUNT(*) FROM #UnitWork) THROW 51702, 'Incomplete unit source observation.', 1;

    CREATE TABLE #UnitRoots (
        ProjectionId bigint NOT NULL,Kind tinyint NOT NULL,NodeType int NOT NULL,
        Payload nvarchar(max) NOT NULL,PRIMARY KEY(ProjectionId,Kind)
    );
    INSERT #UnitRoots
    SELECT r.ProjectionId,k.Kind,j.type,j.value
    FROM #UnitRaw r CROSS APPLY OPENJSON(r.JsonData) j
    JOIN (VALUES ('organizationUnits',1),('shares',2),('alternativeNames',3),('statisticalCodes',4))
        k(PropertyName,Kind) ON j.[key]=k.PropertyName
    WHERE j.type<>0;
    IF EXISTS(SELECT 1 FROM #UnitRoots WHERE NodeType<>CASE WHEN Kind=4 THEN 5 ELSE 4 END)
        THROW 51703, 'Unexpected unit or remaining root collection shape.', 1;

    CREATE TABLE #UnitRootEntries (
        ProjectionId bigint NOT NULL,Kind tinyint NOT NULL,Ordinal int NOT NULL,
        NodeType int NOT NULL,Payload nvarchar(max) NULL,PRIMARY KEY(Kind,ProjectionId,Ordinal)
    );
    INSERT #UnitRootEntries
    SELECT c.ProjectionId,c.Kind,CONVERT(int,j.[key]),j.type,j.value
    FROM #UnitRoots c CROSS APPLY OPENJSON(CASE WHEN c.Kind<>4 THEN c.Payload END) j;
    IF EXISTS(SELECT 1 FROM #UnitRootEntries WHERE NodeType<>5)
        THROW 51704, 'Expected a unit, share or alternative-name object.', 1;

    IF EXISTS(
        SELECT 1 FROM #UnitRootEntries e CROSS APPLY OPENJSON(e.Payload) j
        WHERE j.type<>0 AND (
            (e.Kind=1 AND ((j.[key] IN ('identifier','establishment','termination') AND j.type<>1)
                OR (j.[key]='type' AND j.type<>5)
                OR (j.[key] IN ('fullNames','addresses','activities','stakeholders') AND j.type<>4)))
            OR (e.Kind=2 AND ((j.[key] IN ('shareForm','transferability','validFrom','validTo') AND j.type<>1)
                OR (j.[key] IN ('shareNominalValue','amountOfFunds') AND j.type NOT IN (1,2))
                OR (j.[key] IN ('shareType','shareCurrency','personName') AND j.type<>5)))
            OR (e.Kind=3 AND j.[key] IN ('value','validFrom','validTo') AND j.type<>1))
    ) OR EXISTS(
        SELECT 1 FROM #UnitRoots e CROSS APPLY OPENJSON(e.Payload) j
        WHERE e.Kind=4 AND j.type<>0 AND (
            (j.[key]='statCodesActualization' AND j.type<>1)
            OR (j.[key] IN ('mainActivity','esa2010') AND j.type<>5))
    ) THROW 51705, 'Unexpected known root property type.', 1;

    IF EXISTS(
        SELECT 1 FROM (
            SELECT x.Payload FROM #UnitRoots e
            CROSS APPLY (VALUES (JSON_QUERY(e.Payload,'$.mainActivity')),(JSON_QUERY(e.Payload,'$.esa2010'))) x(Payload)
            WHERE e.Kind=4
            UNION ALL
            SELECT x.Payload FROM #UnitRootEntries e
            CROSS APPLY (VALUES (JSON_QUERY(e.Payload,'$.type')),(JSON_QUERY(e.Payload,'$.shareType')),
                (JSON_QUERY(e.Payload,'$.shareCurrency'))) x(Payload)
            WHERE e.Kind IN (1,2)
        ) coded CROSS APPLY OPENJSON(coded.Payload) j
        WHERE j.[key] IN ('code','codelistCode','value') AND j.type NOT IN (0,1)
    ) THROW 51706, 'Unexpected root code-list scalar.', 1;

    -- Replace only this work set. Cascades keep each occurrence and its children together.
    DELETE c FROM registry.RpoUnitCoverage c JOIN #UnitWork w ON w.ProjectionId=c.ProjectionId;
    INSERT registry.RpoUnitCoverage(ProjectionId,ProjectedRawRecordId)
    SELECT ProjectionId,ProjectedRawRecordId FROM #UnitRaw;

    INSERT registry.RpoStatisticalClassification (
        ProjectionId,ActualizedOn,ActualizedOnInvalid,MainActivityCode,MainActivityListCode,MainActivityLabel,
        Esa2010Code,Esa2010ListCode,Esa2010Label
    )
    SELECT e.ProjectionId,d.[Date],d.Invalid,v.MainActivityCode,v.MainActivityListCode,v.MainActivityLabel,
        v.Esa2010Code,v.Esa2010ListCode,v.Esa2010Label
    FROM #UnitRoots e OUTER APPLY OPENJSON(e.Payload) WITH (
        Actualization nvarchar(max) '$.statCodesActualization',
        MainActivityCode nvarchar(max) '$.mainActivity.code',
        MainActivityListCode nvarchar(max) '$.mainActivity.codelistCode',
        MainActivityLabel nvarchar(max) '$.mainActivity.value',
        Esa2010Code nvarchar(max) '$.esa2010.code',Esa2010ListCode nvarchar(max) '$.esa2010.codelistCode',
        Esa2010Label nvarchar(max) '$.esa2010.value'
    ) v CROSS APPLY etl.RpoSourceDate(v.Actualization) d
    WHERE e.Kind=4;

    INSERT registry.RpoAlternativeName(ProjectionId,Ordinal,ValidFrom,ValidFromInvalid,ValidTo,ValidToInvalid,[Value])
    SELECT e.ProjectionId,e.Ordinal,f.[Date],f.Invalid,t.[Date],t.Invalid,v.[Value]
    FROM #UnitRootEntries e OUTER APPLY OPENJSON(e.Payload) WITH (
        [Value] nvarchar(max) '$.value',ValidFrom nvarchar(max) '$.validFrom',ValidTo nvarchar(max) '$.validTo'
    ) v CROSS APPLY etl.RpoSourceDate(v.ValidFrom) f CROSS APPLY etl.RpoSourceDate(v.ValidTo) t
    WHERE e.Kind=3;

    CREATE TABLE #ShareTokens (
        ProjectionId bigint NOT NULL,Ordinal int NOT NULL,PropertyName nvarchar(32) COLLATE DATABASE_DEFAULT NOT NULL,
        TokenType tinyint NOT NULL,TokenText nvarchar(max) NULL,PRIMARY KEY(ProjectionId,Ordinal,PropertyName)
    );
    INSERT #ShareTokens
    SELECT e.ProjectionId,e.Ordinal,j.[key],j.type,j.value
    FROM #UnitRootEntries e CROSS APPLY OPENJSON(e.Payload) j
    WHERE e.Kind=2 AND j.[key] IN ('shareForm','transferability','shareType','shareCurrency','shareNominalValue','amountOfFunds','personName');

    CREATE TABLE #ShareKeys (ProjectionId bigint,Ordinal int,ShareId bigint,PRIMARY KEY(ProjectionId,Ordinal));
    INSERT registry.RpoShare (
        ProjectionId,Ordinal,ValidFrom,ValidFromInvalid,ValidTo,ValidToInvalid,
        ShareTypeCode,ShareTypeListCode,ShareTypeLabel,ShareTypeTokenType,ShareForm,ShareFormTokenType,
        NominalValueText,NominalValueTokenType,NominalValueDecimal,NominalValueInvalid,
        ShareCurrencyCode,ShareCurrencyListCode,ShareCurrencyLabel,ShareCurrencyTokenType,
        AmountOfFundsText,AmountOfFundsTokenType,AmountOfFundsDecimal,AmountOfFundsInvalid,
        Transferability,TransferabilityTokenType,PersonNameTokenType,FormattedPersonName
    )
    OUTPUT inserted.ProjectionId,inserted.Ordinal,inserted.ShareId INTO #ShareKeys
    SELECT e.ProjectionId,e.Ordinal,f.[Date],f.Invalid,t.[Date],t.Invalid,
        v.TypeCode,v.TypeListCode,v.TypeLabel,ty.TokenType,form.TokenText,form.TokenType,
        value.TokenText,value.TokenType,m.[Value],m.Invalid,
        v.CurrencyCode,v.CurrencyListCode,v.CurrencyLabel,c.TokenType,
        funds.TokenText,funds.TokenType,n.[Value],n.Invalid,
        terms.TokenText,terms.TokenType,person.TokenType,v.FormattedPersonName
    FROM #UnitRootEntries e
    LEFT JOIN #ShareTokens ty ON ty.ProjectionId=e.ProjectionId AND ty.Ordinal=e.Ordinal AND ty.PropertyName='shareType'
    LEFT JOIN #ShareTokens form ON form.ProjectionId=e.ProjectionId AND form.Ordinal=e.Ordinal AND form.PropertyName='shareForm'
    LEFT JOIN #ShareTokens value ON value.ProjectionId=e.ProjectionId AND value.Ordinal=e.Ordinal AND value.PropertyName='shareNominalValue'
    LEFT JOIN #ShareTokens c ON c.ProjectionId=e.ProjectionId AND c.Ordinal=e.Ordinal AND c.PropertyName='shareCurrency'
    LEFT JOIN #ShareTokens funds ON funds.ProjectionId=e.ProjectionId AND funds.Ordinal=e.Ordinal AND funds.PropertyName='amountOfFunds'
    LEFT JOIN #ShareTokens terms ON terms.ProjectionId=e.ProjectionId AND terms.Ordinal=e.Ordinal AND terms.PropertyName='transferability'
    LEFT JOIN #ShareTokens person ON person.ProjectionId=e.ProjectionId AND person.Ordinal=e.Ordinal AND person.PropertyName='personName'
    OUTER APPLY OPENJSON(e.Payload) WITH (
        ValidFrom nvarchar(max) '$.validFrom',ValidTo nvarchar(max) '$.validTo',
        TypeCode nvarchar(max) '$.shareType.code',TypeListCode nvarchar(max) '$.shareType.codelistCode',
        TypeLabel nvarchar(max) '$.shareType.value',
        CurrencyCode nvarchar(max) '$.shareCurrency.code',CurrencyListCode nvarchar(max) '$.shareCurrency.codelistCode',
        CurrencyLabel nvarchar(max) '$.shareCurrency.value',FormattedPersonName nvarchar(max) '$.personName.formatedName'
    ) v
    CROSS APPLY etl.RpoSourceDate(v.ValidFrom) f CROSS APPLY etl.RpoSourceDate(v.ValidTo) t
    CROSS APPLY etl.RpoExactAmount(value.TokenText) m CROSS APPLY etl.RpoExactAmount(funds.TokenText) n
    WHERE e.Kind=2;

    CREATE TABLE #UnitKeys (ProjectionId bigint,Ordinal int,UnitId bigint,PRIMARY KEY(ProjectionId,Ordinal));
    INSERT registry.RpoUnit (
        ProjectionId,Ordinal,IdentifierText,IdentifierStatus,UnitTypeCode,UnitTypeListCode,UnitTypeLabel,
        EstablishedOn,EstablishedOnInvalid,TerminatedOn,TerminatedOnInvalid
    )
    OUTPUT inserted.ProjectionId,inserted.Ordinal,inserted.UnitId INTO #UnitKeys
    SELECT e.ProjectionId,e.Ordinal,id.value,
        CASE WHEN id.type IS NULL THEN 'Missing' WHEN id.type=0 THEN 'Null'
             WHEN DATALENGTH(id.value)=0 THEN 'Empty'
             WHEN DATALENGTH(id.value)=DATALENGTH(N'Neuvedené') AND id.value COLLATE Latin1_General_100_BIN2=N'Neuvedené'
                THEN 'Placeholder'
             WHEN id.value COLLATE Latin1_General_100_BIN2 NOT LIKE N'%[^0-9]%' THEN 'Reported'
             ELSE 'Unrecognized' END,
        v.TypeCode,v.TypeListCode,v.TypeLabel,f.[Date],f.Invalid,t.[Date],t.Invalid
    FROM #UnitRootEntries e
    OUTER APPLY (SELECT j.type,j.value FROM OPENJSON(e.Payload) j WHERE j.[key]='identifier') id
    OUTER APPLY OPENJSON(e.Payload) WITH (
        Established nvarchar(max) '$.establishment',Terminated nvarchar(max) '$.termination',
        TypeCode nvarchar(max) '$.type.code',TypeListCode nvarchar(max) '$.type.codelistCode',TypeLabel nvarchar(max) '$.type.value'
    ) v CROSS APPLY etl.RpoSourceDate(v.Established) f CROSS APPLY etl.RpoSourceDate(v.Terminated) t
    WHERE e.Kind=1;

    CREATE TABLE #UnitChildren (
        UnitId bigint NOT NULL,Kind tinyint NOT NULL,Ordinal int NOT NULL,
        NodeType int NOT NULL,Payload nvarchar(max) NULL,PRIMARY KEY(Kind,UnitId,Ordinal)
    );
    INSERT #UnitChildren
    SELECT u.UnitId,k.Kind,CONVERT(int,a.[key]),a.type,a.value
    FROM #UnitRootEntries e JOIN #UnitKeys u ON u.ProjectionId=e.ProjectionId AND u.Ordinal=e.Ordinal
    CROSS APPLY OPENJSON(e.Payload) j
    JOIN (VALUES ('fullNames',1),('activities',2),('addresses',3),('stakeholders',4))
        k(PropertyName,Kind) ON j.[key]=k.PropertyName
    CROSS APPLY OPENJSON(CASE WHEN j.type=4 THEN j.value END) a
    WHERE e.Kind=1;
    IF EXISTS(SELECT 1 FROM #UnitChildren WHERE NodeType<>5)
        THROW 51707, 'Expected a unit child object.', 1;

    IF EXISTS(
        SELECT 1 FROM #UnitChildren e CROSS APPLY OPENJSON(e.Payload) j
        WHERE j.type<>0 AND (
            (j.[key] IN ('validFrom','validTo') AND j.type<>1)
            OR (e.Kind=1 AND j.[key]='value' AND j.type<>1)
            OR (e.Kind=2 AND j.[key] IN ('economicActivityDescription','suspendedFrom','suspendedTo') AND j.type<>1)
            OR (e.Kind=4 AND ((j.[key] IN ('personName','address','stakeholderType') AND j.type<>5)
                OR (j.[key] IN ('fullName','identifier','establishment','termination') AND j.type<>1))))
    ) THROW 51708, 'Unexpected unit child shape.', 1;

    INSERT registry.RpoUnitName(UnitId,Ordinal,ValidFrom,ValidFromInvalid,ValidTo,ValidToInvalid,[Value])
    SELECT e.UnitId,e.Ordinal,f.[Date],f.Invalid,t.[Date],t.Invalid,v.[Value]
    FROM #UnitChildren e OUTER APPLY OPENJSON(e.Payload) WITH (
        [Value] nvarchar(max) '$.value',ValidFrom nvarchar(max) '$.validFrom',ValidTo nvarchar(max) '$.validTo'
    ) v CROSS APPLY etl.RpoSourceDate(v.ValidFrom) f CROSS APPLY etl.RpoSourceDate(v.ValidTo) t
    WHERE e.Kind=1;

    INSERT registry.RpoUnitActivity (
        UnitId,Ordinal,ValidFrom,ValidFromInvalid,ValidTo,ValidToInvalid,
        SuspendedFrom,SuspendedFromInvalid,SuspendedTo,SuspendedToInvalid,EconomicActivityDescription
    )
    SELECT e.UnitId,e.Ordinal,f.[Date],f.Invalid,t.[Date],t.Invalid,sf.[Date],sf.Invalid,st.[Date],st.Invalid,v.Description
    FROM #UnitChildren e OUTER APPLY OPENJSON(e.Payload) WITH (
        Description nvarchar(max) '$.economicActivityDescription',ValidFrom nvarchar(max) '$.validFrom',
        ValidTo nvarchar(max) '$.validTo',SuspendedFrom nvarchar(max) '$.suspendedFrom',
        SuspendedTo nvarchar(max) '$.suspendedTo'
    ) v CROSS APPLY etl.RpoSourceDate(v.ValidFrom) f CROSS APPLY etl.RpoSourceDate(v.ValidTo) t
    CROSS APPLY etl.RpoSourceDate(v.SuspendedFrom) sf CROSS APPLY etl.RpoSourceDate(v.SuspendedTo) st
    WHERE e.Kind=2;

    SELECT e.UnitId,e.Ordinal,v.* INTO #UnitStakeFields
    FROM #UnitChildren e OUTER APPLY OPENJSON(e.Payload) WITH (
        ValidFrom nvarchar(max) '$.validFrom',ValidTo nvarchar(max) '$.validTo',
        Established nvarchar(max) '$.establishment',Terminated nvarchar(max) '$.termination',
        StakeholderType nvarchar(max) '$.stakeholderType' AS JSON,
        RelatedIdentifier nvarchar(max) '$.identifier',FullName nvarchar(max) '$.fullName',
        PersonName nvarchar(max) '$.personName' AS JSON,FormattedPersonName nvarchar(max) '$.personName.formatedName',
        Address nvarchar(max) '$.address' AS JSON
    ) v WHERE e.Kind=4;
    IF EXISTS(
        SELECT 1 FROM #UnitStakeFields e CROSS APPLY OPENJSON(e.StakeholderType) j
        WHERE j.[key] IN ('code','codelistCode','value') AND j.type NOT IN (0,1)
    ) THROW 51709, 'Unexpected unit stakeholder code-list scalar.', 1;

    CREATE TABLE #UnitStakeKeys (UnitId bigint,Ordinal int,StakeholderId bigint,PRIMARY KEY(UnitId,Ordinal));
    INSERT registry.RpoUnitStakeholder (
        UnitId,Ordinal,ValidFrom,ValidFromInvalid,ValidTo,ValidToInvalid,
        EstablishedOn,EstablishedOnInvalid,TerminatedOn,TerminatedOnInvalid,
        StakeholderTypeCode,StakeholderTypeListCode,StakeholderTypeLabel,RelatedIdentifier,FullName,HasPersonName,FormattedPersonName
    )
    OUTPUT inserted.UnitId,inserted.Ordinal,inserted.StakeholderId INTO #UnitStakeKeys
    SELECT e.UnitId,e.Ordinal,f.[Date],f.Invalid,t.[Date],t.Invalid,s.[Date],s.Invalid,x.[Date],x.Invalid,
        c.Code,c.ListCode,c.Label,e.RelatedIdentifier,e.FullName,IIF(e.PersonName IS NULL,0,1),e.FormattedPersonName
    FROM #UnitStakeFields e OUTER APPLY OPENJSON(e.StakeholderType) WITH (
        Code nvarchar(max) '$.code',ListCode nvarchar(max) '$.codelistCode',Label nvarchar(max) '$.value'
    ) c
    CROSS APPLY etl.RpoSourceDate(e.ValidFrom) f CROSS APPLY etl.RpoSourceDate(e.ValidTo) t
    CROSS APPLY etl.RpoSourceDate(e.Established) s CROSS APPLY etl.RpoSourceDate(e.Terminated) x;

    -- Reuse one address decoder for both owner grains without pairing collections.
    SELECT CONVERT(tinyint,1) OwnerKind,e.UnitId OwnerId,e.Ordinal, e.Payload INTO #ScopedAddresses
    FROM #UnitChildren e WHERE e.Kind=3
    UNION ALL
    SELECT 2,k.StakeholderId,0,e.Address FROM #UnitStakeFields e JOIN #UnitStakeKeys k ON k.UnitId=e.UnitId AND k.Ordinal=e.Ordinal
    WHERE e.Address IS NOT NULL;
    IF EXISTS(
        SELECT 1 FROM #ScopedAddresses a CROSS APPLY OPENJSON(a.Payload) j WHERE j.type<>0 AND (
            (j.[key] IN ('municipality','district','country') AND j.type<>5)
            OR (j.[key]='postalCodes' AND j.type<>4)
            OR (j.[key] IN ('formatedAddress','street','validFrom','validTo') AND j.type<>1)
            OR (j.[key] IN ('regNumber','buildingNumber','buildingIndex') AND j.type NOT IN (1,2)))
    ) OR EXISTS(
        SELECT 1 FROM #ScopedAddresses a
        CROSS APPLY (VALUES (JSON_QUERY(a.Payload,'$.municipality')),(JSON_QUERY(a.Payload,'$.district')),
            (JSON_QUERY(a.Payload,'$.country'))) q(Payload) CROSS APPLY OPENJSON(q.Payload) j
        WHERE j.[key] IN ('code','codelistCode','value') AND j.type NOT IN (0,1)
    ) THROW 51716, 'Unexpected unit or stakeholder address property.', 1;

    SELECT a.OwnerKind,a.OwnerId,a.Ordinal,CONVERT(int,j.[key]) PostalOrdinal,j.type NodeType,j.value PostalCode
    INTO #ScopedPostal
    FROM #ScopedAddresses a CROSS APPLY OPENJSON(a.Payload,'$.postalCodes') j;
    IF EXISTS(SELECT 1 FROM #ScopedPostal WHERE NodeType<>1) THROW 51717, 'Unexpected unit postal code type.', 1;
    SELECT a.OwnerKind,a.OwnerId,a.Ordinal,f.[Date] ValidFrom,f.Invalid ValidFromInvalid,t.[Date] ValidTo,t.Invalid ValidToInvalid,
        v.FormattedAddress,v.Street,v.RegNumberText,v.BuildingNumber,v.BuildingIndex,
        v.MunicipalityCode,v.MunicipalityListCode,v.MunicipalityLabel,v.DistrictCode,v.DistrictListCode,v.DistrictLabel,
        v.CountryCode,v.CountryListCode,v.CountryLabel
    INTO #UnitAddressFields
    FROM #ScopedAddresses a OUTER APPLY OPENJSON(a.Payload) WITH (
        ValidFrom nvarchar(max) '$.validFrom',ValidTo nvarchar(max) '$.validTo',
        FormattedAddress nvarchar(max) '$.formatedAddress',Street nvarchar(max) '$.street',
        RegNumberText nvarchar(max) '$.regNumber',BuildingNumber nvarchar(max) '$.buildingNumber',
        BuildingIndex nvarchar(max) '$.buildingIndex',
        MunicipalityCode nvarchar(max) '$.municipality.code',MunicipalityListCode nvarchar(max) '$.municipality.codelistCode',
        MunicipalityLabel nvarchar(max) '$.municipality.value',
        DistrictCode nvarchar(max) '$.district.code',DistrictListCode nvarchar(max) '$.district.codelistCode',
        DistrictLabel nvarchar(max) '$.district.value',
        CountryCode nvarchar(max) '$.country.code',CountryListCode nvarchar(max) '$.country.codelistCode',
        CountryLabel nvarchar(max) '$.country.value'
    ) v CROSS APPLY etl.RpoSourceDate(v.ValidFrom) f CROSS APPLY etl.RpoSourceDate(v.ValidTo) t;

    INSERT registry.RpoUnitAddress (
        UnitId,Ordinal,ValidFrom,ValidFromInvalid,ValidTo,ValidToInvalid,FormattedAddress,Street,RegNumberText,
        BuildingNumber,BuildingIndex,MunicipalityCode,MunicipalityListCode,MunicipalityLabel,
        DistrictCode,DistrictListCode,DistrictLabel,CountryCode,CountryListCode,CountryLabel
    )
    SELECT OwnerId,Ordinal,ValidFrom,ValidFromInvalid,ValidTo,ValidToInvalid,FormattedAddress,Street,RegNumberText,
        BuildingNumber,BuildingIndex,MunicipalityCode,MunicipalityListCode,MunicipalityLabel,
        DistrictCode,DistrictListCode,DistrictLabel,CountryCode,CountryListCode,CountryLabel
    FROM #UnitAddressFields WHERE OwnerKind=1;
    INSERT registry.RpoUnitStakeholderAddress (
        StakeholderId,ValidFrom,ValidFromInvalid,ValidTo,ValidToInvalid,FormattedAddress,Street,RegNumberText,
        BuildingNumber,BuildingIndex,MunicipalityCode,MunicipalityListCode,MunicipalityLabel,
        DistrictCode,DistrictListCode,DistrictLabel,CountryCode,CountryListCode,CountryLabel
    )
    SELECT OwnerId,ValidFrom,ValidFromInvalid,ValidTo,ValidToInvalid,FormattedAddress,Street,RegNumberText,
        BuildingNumber,BuildingIndex,MunicipalityCode,MunicipalityListCode,MunicipalityLabel,
        DistrictCode,DistrictListCode,DistrictLabel,CountryCode,CountryListCode,CountryLabel
    FROM #UnitAddressFields WHERE OwnerKind=2;
    INSERT registry.RpoUnitPostalCode(UnitId,AddressOrdinal,Ordinal,PostalCode)
    SELECT OwnerId,Ordinal,PostalOrdinal,PostalCode FROM #ScopedPostal WHERE OwnerKind=1;
    INSERT registry.RpoUnitStakeholderPostalCode(StakeholderId,Ordinal,PostalCode)
    SELECT OwnerId,PostalOrdinal,PostalCode FROM #ScopedPostal WHERE OwnerKind=2;

    -- Share holders and unit stakeholders have the same source name shape but different owners.
    SELECT CONVERT(tinyint,1) OwnerKind,k.ShareId OwnerId,n.TokenText PersonName INTO #ScopedNames
    FROM #ShareKeys k JOIN #ShareTokens n ON n.ProjectionId=k.ProjectionId AND n.Ordinal=k.Ordinal
    WHERE n.PropertyName='personName' AND n.TokenType=5
    UNION ALL
    SELECT 2,k.StakeholderId,e.PersonName FROM #UnitStakeFields e
    JOIN #UnitStakeKeys k ON k.UnitId=e.UnitId AND k.Ordinal=e.Ordinal WHERE e.PersonName IS NOT NULL;
    IF EXISTS(
        SELECT 1 FROM #ScopedNames e CROSS APPLY OPENJSON(e.PersonName) j
        WHERE j.type<>0 AND ((j.[key]='formatedName' AND j.type<>1)
            OR (j.[key] IN ('givenNames','familyNames','givenFamilyNames','prefixes','postfixes') AND j.type<>4))
    ) THROW 51718, 'Unexpected share or unit person name shape.', 1;

    SELECT e.OwnerKind,e.OwnerId,k.PartKind,CONVERT(int,j.[key]) Ordinal,j.type NodeType,j.value Payload
    INTO #ScopedNameParts
    FROM #ScopedNames e CROSS APPLY OPENJSON(e.PersonName) p
    JOIN (VALUES ('givenNames',1),('familyNames',2),('givenFamilyNames',3),('prefixes',4),('postfixes',5))
        k(PropertyName,PartKind) ON p.[key]=k.PropertyName
    CROSS APPLY OPENJSON(CASE WHEN p.type=4 THEN p.value END) j;
    IF EXISTS(SELECT 1 FROM #ScopedNameParts WHERE NodeType<>CASE WHEN PartKind<4 THEN 1 ELSE 5 END)
        THROW 51719, 'Unexpected share or unit name part type.', 1;
    IF EXISTS(
        SELECT 1 FROM #ScopedNameParts p CROSS APPLY OPENJSON(CASE WHEN p.PartKind>=4 THEN p.Payload END) j
        WHERE j.[key] IN ('code','codelistCode','value') AND j.type NOT IN (0,1)
    ) THROW 51720, 'Unexpected share or unit title property.', 1;

    SELECT p.OwnerKind,p.OwnerId,p.PartKind,p.Ordinal,
        CASE WHEN p.PartKind<4 THEN p.Payload ELSE c.Label END AS [Text],c.Code,c.ListCode
    INTO #ScopedTypedParts
    FROM #ScopedNameParts p OUTER APPLY OPENJSON(CASE WHEN p.PartKind>=4 THEN p.Payload END) WITH (
        Code nvarchar(max) '$.code',ListCode nvarchar(max) '$.codelistCode',Label nvarchar(max) '$.value'
    ) c;
    INSERT registry.RpoShareNamePart(ShareId,PartKind,Ordinal,[Text],Code,ListCode)
    SELECT OwnerId,PartKind,Ordinal,[Text],Code,ListCode FROM #ScopedTypedParts WHERE OwnerKind=1;
    INSERT registry.RpoUnitStakeholderNamePart(StakeholderId,PartKind,Ordinal,[Text],Code,ListCode)
    SELECT OwnerId,PartKind,Ordinal,[Text],Code,ListCode FROM #ScopedTypedParts WHERE OwnerKind=2;
END;
GO

-- Keep the existing single incremental trigger and extend its work set.
CREATE OR ALTER TRIGGER registry.TR_RpoProjection_MaintainParty
ON registry.RpoProjection
AFTER INSERT, UPDATE
AS
BEGIN
    SET NOCOUNT ON;
    CREATE TABLE #PartyWork (ProjectionId bigint PRIMARY KEY);
    CREATE TABLE #EconomicWork (ProjectionId bigint PRIMARY KEY);

    CREATE TABLE #UnitWork (ProjectionId bigint PRIMARY KEY);

    INSERT #PartyWork
    SELECT i.ProjectionId FROM inserted i
    LEFT JOIN registry.RpoPartyCoverage c ON c.ProjectionId=i.ProjectionId
    WHERE c.ProjectionId IS NULL OR c.ProjectedRawRecordId<>i.ProjectedRawRecordId;
    IF @@ROWCOUNT>0 EXEC etl.RefreshRpoParty;

    INSERT #EconomicWork
    SELECT i.ProjectionId FROM inserted i
    LEFT JOIN registry.RpoEconomicCoverage c ON c.ProjectionId=i.ProjectionId
    WHERE c.ProjectionId IS NULL OR c.ProjectedRawRecordId<>i.ProjectedRawRecordId;
    IF @@ROWCOUNT>0 EXEC etl.RefreshRpoEconomic;

    INSERT #UnitWork
    SELECT i.ProjectionId FROM inserted i
    LEFT JOIN registry.RpoUnitCoverage c ON c.ProjectionId=i.ProjectionId
    WHERE c.ProjectionId IS NULL OR c.ProjectedRawRecordId<>i.ProjectedRawRecordId;
    IF @@ROWCOUNT>0 EXEC etl.RefreshRpoUnitAndRemaining;
END;
GO
CREATE OR ALTER PROCEDURE etl.BackfillRpoUnitChunk
    @ChunkSize int=250,
    @Projected int OUTPUT,
    @Complete bit OUTPUT
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    IF @@TRANCOUNT<>0 OR @ChunkSize IS NULL OR @ChunkSize NOT BETWEEN 1 AND 1000
        THROW 51710, 'Use standalone RPO unit and remaining-root chunks of 1 to 1000 entities.', 1;
    SET @Projected=0;
    SET @Complete=0;
    DECLARE @lock int,@after bigint,@status varchar(10),@head uniqueidentifier;
    BEGIN TRANSACTION;
    EXEC @lock=sys.sp_getapplock @Resource='RpoHub:RPO:Sync',
        @LockMode='Shared',@LockOwner='Transaction',@LockTimeout=0;
    IF @lock<0 THROW 51711, 'RPO sync is busy. Resume unit and remaining-root backfill later.', 1;

    IF EXISTS (SELECT 1 FROM etl.ImportBatch WHERE SourceCode='RPO' AND BatchKind IN ('Initialization','Daily')
               AND (AppliedAtUtc IS NULL OR Status<>'Completed'))
        THROW 51712, 'Complete outstanding RPO imports first.', 1;
    SELECT TOP(1) @head=Id FROM etl.ImportBatch WHERE SourceCode='RPO'
        AND BatchKind IN ('Initialization','Daily') ORDER BY SnapshotDate DESC;
    IF NOT EXISTS (SELECT 1 FROM etl.RpoProjectionState WHERE SourceCode='RPO'
                   AND Status='Ready' AND SchemaVersion=1 AND CoveredBatchId=@head)
        THROW 51713, 'Complete the base RPO projection first.', 1;

    SELECT @after=AfterProjectionId,@status=Status FROM etl.RpoUnitProjectionState WITH (UPDLOCK,HOLDLOCK)
    WHERE SourceCode='RPO';
    IF @status IS NULL THROW 51714, 'Missing RPO unit and remaining-root checkpoint.', 1;
    IF @status='Ready'
    BEGIN
        SET @Complete=1;
        COMMIT;
        RETURN;
    END;

    CREATE TABLE #UnitWork (ProjectionId bigint PRIMARY KEY);
    INSERT #UnitWork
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
        LEFT JOIN registry.RpoUnitCoverage c ON c.ProjectionId=p.ProjectionId
        WHERE c.ProjectionId IS NULL OR c.ProjectedRawRecordId<>p.ProjectedRawRecordId
        OPTION (HASH JOIN, MAXDOP 2);
        IF @mismatches<>0 THROW 51715, 'Incomplete RPO unit and remaining-root projection.', 1;
        UPDATE etl.RpoUnitProjectionState SET Status='Ready',AfterProjectionId=NULL,UpdatedAtUtc=SYSUTCDATETIME()
        WHERE SourceCode='RPO';
        SET @Complete=1;
        COMMIT;
        RETURN;
    END;

    SELECT @after=MAX(ProjectionId) FROM #UnitWork;
    DELETE w FROM #UnitWork w JOIN registry.RpoUnitCoverage c ON c.ProjectionId=w.ProjectionId
    JOIN registry.RpoProjection p ON p.ProjectionId=w.ProjectionId AND p.ProjectedRawRecordId=c.ProjectedRawRecordId;
    SELECT @Projected=COUNT(*) FROM #UnitWork;
    IF @Projected>0 EXEC etl.RefreshRpoUnitAndRemaining;
    UPDATE etl.RpoUnitProjectionState
    SET Status='Building',AfterProjectionId=@after,UpdatedAtUtc=SYSUTCDATETIME()
    WHERE SourceCode='RPO';
    COMMIT;
END;
GO
COMMIT;
GO

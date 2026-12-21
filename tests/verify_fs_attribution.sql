-- Run only against the integrated disposable test catalog after publication.
SET NOCOUNT ON;
IF DB_NAME() NOT LIKE 'RpoHub[_]Test[_]%' THROW 51410,'Expected a disposable test catalog.',1;
IF NOT EXISTS(SELECT 1 FROM etl.FsMatchRun WHERE IsCurrent=1) THROW 51410,'No current FS runs.',1;

SELECT RunId,SourceCode,PublicationId,PeerPublicationId,PreviousRunId,IsCurrent,ItemCount,
    DistinctCount,Opened,Closed,Projected,PublishedAtUtc FROM etl.FsMatchRun ORDER BY RunId;

IF EXISTS(SELECT 1 FROM (
    SELECT UntilRunId,LEAD(FromRunId) OVER(PARTITION BY RawRecordId ORDER BY FromRunId) AS NextRun
    FROM registry.FsDecision) v WHERE NextRun IS NOT NULL AND (UntilRunId IS NULL OR UntilRunId>NextRun))
    THROW 51411,'Overlapping decisions.',1;

-- An interval must explain each weighted occurrence for every published run, including old ones.
SELECT h.RunId,COUNT_BIG(*) AS Payloads,SUM(CONVERT(bigint,m.Quantity)) AS Items,
       COUNT_BIG(d.RawRecordId) AS Decisions,COUNT_BIG(CASE WHEN d.IsProjected=1 THEN 1 END) AS Projectable
INTO #Coverage
FROM etl.FsMatchRun h JOIN raw.FsMembership m ON m.SourceCode=h.SourceCode
    AND m.FromPublicationId<=h.PublicationId AND (m.UntilPublicationId IS NULL OR m.UntilPublicationId>h.PublicationId)
LEFT JOIN registry.FsDecision d ON d.RawRecordId=m.RawRecordId AND d.SourceCode=h.SourceCode
    AND d.FromRunId<=h.RunId AND (d.UntilRunId IS NULL OR d.UntilRunId>h.RunId)
GROUP BY h.RunId OPTION(MAXDOP 1);
SELECT * FROM #Coverage ORDER BY RunId;
IF EXISTS(SELECT 1 FROM etl.FsMatchRun h LEFT JOIN #Coverage c ON h.RunId=c.RunId
    WHERE c.RunId IS NULL OR c.Items<>h.ItemCount OR c.Payloads<>h.DistinctCount OR c.Decisions<>c.Payloads)
    THROW 51412,'Unreconciled run.',1;

SELECT SourceCode,Status,ReasonCode,RelationKind,Category,COUNT_BIG(*) AS Decisions,
       COUNT_BIG(CASE WHEN IsProjected=1 THEN 1 END) AS Projected
FROM registry.FsDecision WHERE UntilRunId IS NULL GROUP BY SourceCode,Status,ReasonCode,RelationKind,Category
ORDER BY SourceCode,Category,Status,ReasonCode,RelationKind OPTION(MAXDOP 1);

SELECT SourceCode,COUNT_BIG(*) AS Ties,SUM(CandidateCount) AS Candidates,
       SUM(CONVERT(bigint,DATALENGTH(CandidatesJson))) AS JsonBytes
FROM registry.FsDecision WHERE UntilRunId IS NULL AND CandidateCount>1 GROUP BY SourceCode OPTION(MAXDOP 1);
IF EXISTS(SELECT 1 FROM registry.FsDecision d CROSS APPLY OPENJSON(d.CandidatesJson)
          WITH(SubjectId uniqueidentifier,RawId bigint) c
          LEFT JOIN registry.SourceRecord s ON s.SourceCode='RPO' AND s.SubjectId=c.SubjectId
          AND s.CurrentRawRecordId=c.RawId AND s.IsCurrent=1
          WHERE d.UntilRunId IS NULL AND d.CandidateCount>1 AND s.SubjectId IS NULL)
    THROW 51413,'Invalid current competitor pointer.',1;

-- Derive the projection independently from the published view, without trusting IsProjected.
SELECT DISTINCT SourceCode,SubjectId,IdentifierTypeCode,CONVERT(nvarchar(100),TRIM(IdentifierValue)) COLLATE DATABASE_DEFAULT AS IdentifierValue
INTO #Expected FROM registry.vFsCurrentRegistration
WHERE Status='Reliable' AND ReasonCode='Corroborated' AND FormCode IN (111,112,113,121,125,205)
  AND SourceWarning=0 AND CandidateCount=1 AND RelationKind='Individual' AND EvidenceCode='++++Y-'
  AND (SourceCode='FS_DSRDP' OR RegistrationKind IN (N'§4',N'§5',N'§7',N'§7a'))
OPTION(MAXDOP 1);
SELECT SourceCode,SubjectId,IdentifierTypeCode,IdentifierValue INTO #Actual FROM registry.SubjectIdentifier
WHERE SourceCode IN ('FS_DSRDP','FS_DPHS') OPTION(MAXDOP 1);
IF EXISTS(SELECT * FROM #Expected EXCEPT SELECT * FROM #Actual)
   OR EXISTS(SELECT * FROM #Actual EXCEPT SELECT * FROM #Expected)
   OR EXISTS(SELECT 1 FROM registry.SubjectIdentifier WHERE SourceCode IN ('FS_DSRDP','FS_DPHS')
         AND (ValidFrom IS NOT NULL OR ValidTo IS NOT NULL OR IsVerified<>0))
    THROW 51414,'Projection differs from eligible observations or legal/verification bounds changed.',1;
SELECT SourceCode,IdentifierTypeCode,COUNT_BIG(*) AS Links,COUNT_BIG(DISTINCT SubjectId) AS Subjects
FROM #Actual GROUP BY SourceCode,IdentifierTypeCode OPTION(MAXDOP 1);
SELECT COUNT_BIG(*) AS SubjectsWithBoth FROM (SELECT SubjectId FROM #Actual GROUP BY SubjectId
    HAVING COUNT(DISTINCT IdentifierTypeCode)=2) s OPTION(MAXDOP 1);
SELECT COUNT_BIG(*) AS RpoIco FROM registry.SubjectIdentifier WHERE SourceCode='RPO' AND IdentifierTypeCode='ICO' OPTION(MAXDOP 1);
-- Diagnostic only. The local rule history cannot explain a source inconsistency flag.
-- Review any hits against the relevant list date and source JSON before rollout.
SELECT a.SourceCode,q.RuleCode,COUNT(DISTINCT a.SubjectId) AS ProjectedSubjectsWithOpenLocalWarning
FROM #Actual a JOIN registry.DataQualityObservation q ON q.SubjectId=a.SubjectId
WHERE q.SourceCode='RPO' AND q.ResolvedAtUtc IS NULL
GROUP BY a.SourceCode,q.RuleCode ORDER BY 1,2 OPTION(MAXDOP 1);
PRINT 'PASS historical coverage, intervals, ambiguous evidence, exact projected set and verification flags';

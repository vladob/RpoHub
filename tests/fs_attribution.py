"""FS-007 integration fixtures. Requires a fresh local test schema through 011 with no source rows."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile
import zipfile

parser = argparse.ArgumentParser()
parser.add_argument("database")
parser.add_argument("packages", type=Path)
parser.add_argument("worker", type=Path)
parser.add_argument("publisher", type=Path)
args = parser.parse_args()
db = args.database
if not re.fullmatch("RpoHub_Test_[A-Za-z0-9_]+", db):
    raise ValueError("A fresh test database is required")
server = "lpc:" + os.environ["COMPUTERNAME"]
env = dict(os.environ, ConnectionStrings__Registers=f"Server={server};Database={db};Integrated Security=True;Encrypt=Optional")


def sql(query):
    response = subprocess.run(["sqlcmd", "-S", server, "-d", db, "-E", "-I", "-h", "-1", "-W", "-b",
                               "-Q", "SET NOCOUNT ON; " + query], capture_output=True, timeout=60)
    if response.returncode:
        raise RuntimeError(response.stdout + response.stderr)
    return response.stdout.decode(errors="replace").strip()


def check(expression):
    sql(f"IF NOT ({expression}) THROW 51400,'Test invariant failed',1")


def invoke(*command, failure=None):
    result = subprocess.run(["dotnet", *map(str, command)], env=env, capture_output=True, timeout=120)
    output = (result.stdout + result.stderr).decode(errors="replace")
    if (failure and (not result.returncode or failure not in output)) or (not failure and result.returncode):
        raise AssertionError(output)
    return output


def publish(feed="FS_DSRDP", failure=None):
    return invoke(args.publisher, "--publish-test", db, feed, failure=failure)


def batch(day):
    sql(f"""INSERT etl.ImportBatch(SourceCode,BatchKind,SnapshotDate,Status,CompletedAtUtc,AppliedAtUtc)
        VALUES('RPO','Daily','202612{day}','Completed',SYSUTCDATETIME(),SYSUTCDATETIME())""")


def subject(number, ico, warning=0):
    data = json.dumps(dict(id=number, fullNames=[dict(value="Office Test",validFrom="2020-01-01")],
                           addresses=[dict(street="Park",regNumber=1,buildingNumber="23",validFrom="2020-01-01",
                                           municipality=dict(value="Town"),postalCodes=["00123"])]))
    sha = hashlib.sha256(data.encode()).hexdigest()
    sql(f"""
    DECLARE @s uniqueidentifier=NEWID(),@file uniqueidentifier=NEWID();
    INSERT etl.ImportFile(Id,SourceCode,RemoteKey,RemoteUri,BatchKind,Status)
      VALUES(@file,'RPO','rpo{number}','https://test.invalid','Daily','Imported');
    INSERT raw.SourceRecord(SourceCode,SourceEntityId,JsonData,ContentHash,ImportFileId,NormalizedAtUtc,LegalLifecycleNormalizedAtUtc)
      VALUES('RPO','{number}',CONVERT(varchar(max),0x{data.encode().hex()}),0x{sha},@file,SYSUTCDATETIME(),SYSUTCDATETIME());
    DECLARE @r bigint=SCOPE_IDENTITY();
    INSERT registry.Subject(Id,DisplayName) VALUES(@s,'Office Test');
    INSERT registry.SourceRecord(SourceCode,SourceEntityId,SubjectId,CurrentRawRecordId,IsCurrent)
      VALUES('RPO','{number}',@s,@r,1);
    INSERT registry.SubjectIdentifier(SubjectId,IdentifierTypeCode,IdentifierValue,SourceCode,ValidFrom)
      VALUES(@s,'ICO','{ico}','RPO','20200101');
    INSERT registry.SubjectLifecycle(SubjectId,SourceCode,EstablishedOn,ContainsSourceInconsistency)
      VALUES(@s,'RPO','20200101',{warning});
    INSERT registry.SubjectLegalForm(SubjectId,LegalFormCode,CodelistCode,SourceCode,ValidFrom,AttributionHash)
      VALUES(@s,'112','CL000056','RPO','20200101',0x{sha});
    """)


def item(ico, tax, kind=None):
    code = "IC_DPH" if kind else "DIC"
    fields = f"<{code}>{tax}</{code}><ICO>{ico}</ICO><NAZOV_DS>Office Test</NAZOV_DS>"
    fields += "<OBEC>Town</OBEC><PSC>00123</PSC><ULICA_CISLO>Park 1/23</ULICA_CISLO>"
    if kind:
        fields += f"<DRUH_REG_DPH>{kind}</DRUH_REG_DPH><DATUM_REG>01.01.2020</DATUM_REG>"
        fields += "<DATUM_ZMENY_DRUHU_REG>01.01.2021</DATUM_ZMENY_DRUHU_REG><PLAT_DPH_OD>01.01.2020</PLAT_DPH_OD>"
    return "<ITEM>" + fields + "</ITEM>"


def ingest(items, vat=False, list_date="19122026", publish_source=True):
    code, root = ("DS_DPHS", "ZoznamSubjektovRegistrovanychkDPH") if vat else ("DS_DSRDP","ZoznamSubjektovRegistrovanychNaDP")
    stem = code.lower()
    with zipfile.ZipFile(args.packages / (stem + ".zip")) as source:
        xsd = source.read(stem + ".xsd")
    raw = f"<{root}><DatumAktualizacieZoznamu>{list_date}</DatumAktualizacieZoznamu><{code}>{''.join(items)}</{code}></{root}>"
    path = folder / (stem + ".zip")
    with zipfile.ZipFile(path, "w", zipfile.ZIP_DEFLATED) as z:
        z.writestr(stem + ".xsd", xsd)
        z.writestr(stem + ".xml", raw.encode())
    if not publish_source:
        return
    prev = sql(f"SELECT PublicationId FROM etl.FsPublication WHERE SourceCode='{code.replace('DS_', 'FS_')}' AND IsSelected=1")
    invoke(args.worker, "fs-import", db, code, path, folder / "archive", *(["--replace",prev] if prev else []))


check("NOT EXISTS(SELECT 1 FROM raw.SourceRecord) AND NOT EXISTS(SELECT 1 FROM etl.ImportBatch)")
with tempfile.TemporaryDirectory() as work:
    folder = Path(work)
    batch(20)
    subject(1, "00000001")
    subject(2, "00000002", 1)
    subject(3, "00000003")
    a = item("00000001","0012345678")
    b = item("00000002","0022345678")
    absent = item("","0092345678")
    ingest([a,a,b,absent])
    ingest([item("00000001","SK9876543210","§4b"),item("00000003","SK9876543210","§4b"),
            item("","SK9876543210","§4b"), item("00000001","SK5555555555","§4")],True)
    publish("both")
    view = "registry.vFsCurrentRegistration"
    links = "registry.SubjectIdentifier"
    check(f"(SELECT SUM(Quantity) FROM {view})=8 AND (SELECT COUNT(*) FROM {view} WHERE RelationKind='GroupMember')=3")
    check(f"(SELECT COUNT(*) FROM {view} WHERE RelationKind='GroupMember' AND SubjectId IS NOT NULL)=2")
    check(f"(SELECT COUNT(*) FROM {links} WHERE SourceCode LIKE 'FS[_]%')=2 AND "
          f"NOT EXISTS(SELECT 1 FROM {links} WHERE IdentifierValue='SK9876543210' OR IsVerified=1)")
    check(f"EXISTS(SELECT 1 FROM {view} WHERE ReasonCode='RpoWarning' AND IsProjected=0) AND "
          f"EXISTS(SELECT 1 FROM {view} WHERE IdentifierValue='SK5555555555' AND KindChangedOn='20210101')")
    assert publish("both").count("already published")==2
    check("(SELECT COUNT(*) FROM etl.FsMatchRun)=2 AND (SELECT COUNT(*) FROM registry.FsDecision)=7")
    print("PASS complete publication, duplicate quantity, group roles, dates, warning, independent tax and VAT, replay",flush=True)

    # A changed RPO checkpoint alone forces evaluation, even on entirely unchanged source content.
    old_batch = sql("SELECT Id FROM etl.ImportBatch WHERE SourceCode='RPO'")
    old_run = sql("SELECT RunId FROM etl.FsMatchRun WHERE SourceCode='FS_DSRDP' AND IsCurrent=1")
    old_pub = sql("SELECT PublicationId FROM etl.FsPublication WHERE SourceCode='FS_DSRDP' AND IsSelected=1")
    peer = sql("SELECT PublicationId FROM etl.FsPublication WHERE SourceCode='FS_DPHS' AND IsSelected=1")
    batch(21)
    # Exercise the exact final guard with the old inputs after the new batch is applied.
    sql(f"""BEGIN TRY
       BEGIN TRANSACTION;
       EXEC etl.CheckFsInputs 'FS_DSRDP',{old_pub},{peer},'{old_batch}',{old_run};
       ROLLBACK; THROW 51401,'Stale checkpoint was accepted',1;
       END TRY BEGIN CATCH IF @@TRANCOUNT>0 ROLLBACK; IF ERROR_NUMBER()<>51304 THROW; END CATCH""")
    publish()
    check("EXISTS(SELECT 1 FROM etl.FsMatchRun WHERE SourceCode='FS_DSRDP' AND IsCurrent=1 AND Opened=0 AND Closed=0)")
    check("(SELECT COUNT(*) FROM registry.FsDecision)=7")
    print("PASS stale RPO guard, complete unchanged reevaluation without new decisions",flush=True)

    # The source warning changes without changing the commercial form, source number or subject.
    sql("UPDATE registry.SubjectLifecycle SET ContainsSourceInconsistency=0 WHERE ContainsSourceInconsistency=1")
    batch(22)
    publish()
    check(f"EXISTS(SELECT 1 FROM {view} WHERE IdentifierValue='0022345678' AND IsProjected=1 AND SourceWarning=0)")
    check("EXISTS(SELECT 1 FROM etl.FsMatchRun WHERE IsCurrent=1 AND Opened=1 AND Closed=1)")
    subject(4,"00000001")
    batch(23)
    publish()
    check(f"NOT EXISTS(SELECT 1 FROM {links} WHERE IdentifierValue='0012345678')")
    check(f"EXISTS(SELECT 1 FROM {view} WHERE IdentifierValue='0012345678' AND Status='Ambiguous' AND CandidateCount=2)")
    sql("UPDATE registry.SubjectLifecycle SET TerminatedOn='20261218' WHERE SubjectId="
        "(SELECT SubjectId FROM registry.SourceRecord WHERE SourceEntityId='4')")
    subject(5,"00000001")
    batch(24)
    publish()
    check("""(SELECT COUNT(*) FROM registry.FsDecision WHERE Status='Ambiguous')=2
         AND (SELECT COUNT(DISTINCT j.SubjectId) FROM registry.FsDecision d CROSS APPLY
              OPENJSON(d.CandidatesJson) WITH(SubjectId uniqueidentifier) j WHERE d.Status='Ambiguous')=3
         AND (SELECT COUNT(*) FROM registry.FsDecision WHERE Status='Ambiguous' AND UntilRunId IS NULL)=1""")
    check("EXISTS(SELECT 1 FROM etl.FsMatchRun WHERE IsCurrent=1 AND Opened=1 AND Closed=1)")
    print("PASS warning evidence, competitor revocation, equal count with different candidate identities",flush=True)

    # A failed switch must roll back both the decision history and the identifier removal.
    before = sql("SELECT COUNT(*) FROM etl.FsMatchRun")
    ingest([a,absent])
    sql("EXEC(N'CREATE TRIGGER registry.FsTestRollback ON registry.SubjectIdentifier AFTER DELETE AS "
        "BEGIN THROW 51402,''forced projection failure'',1; END')")
    try:
        publish(failure="forced projection failure")
        check(f"(SELECT COUNT(*) FROM etl.FsMatchRun)={before} AND "
              f"EXISTS(SELECT 1 FROM {view} WHERE IdentifierValue='0022345678' AND IsProjected=1) AND "
              f"EXISTS(SELECT 1 FROM {links} WHERE IdentifierValue='0022345678')")
    finally:
        sql("DROP TRIGGER registry.FsTestRollback")
    publish()
    check(f"NOT EXISTS(SELECT 1 FROM {view} WHERE IdentifierValue='0022345678') AND "
          f"NOT EXISTS(SELECT 1 FROM {links} WHERE IdentifierValue='0022345678')")
    ingest([a,b,absent])
    publish()
    check(f"EXISTS(SELECT 1 FROM {links} WHERE IdentifierValue='0022345678' AND "
          "IsVerified=0 AND ValidFrom IS NULL AND ValidTo IS NULL)")
    check("""(SELECT COUNT(*) FROM registry.FsDecision d JOIN raw.SourceRecord r ON r.Id=d.RawRecordId
       WHERE JSON_VALUE(r.JsonData,'$.DIC')='0022345678' AND d.IsProjected=1)=2""")
    check(f"EXISTS(SELECT 1 FROM {links} WHERE IdentifierValue='SK5555555555' AND SourceCode='FS_DPHS')")
    check("NOT EXISTS(SELECT 1 FROM registry.FsDecision a JOIN registry.FsDecision b ON a.RawRecordId=b.RawRecordId "
          "AND a.FromRunId<b.FromRunId AND (a.UntilRunId IS NULL OR b.FromRunId<a.UntilRunId))")
    print("PASS forced rollback, retry, disappearance, reappearance, no legal end, feed isolation and non-overlap")

    # The corrected income list also invalidates the previously pinned same-day peer of VAT.
    sql("""DECLARE @p bigint,@peer bigint,@rpo uniqueidentifier,@base bigint;
        SELECT @p=PublicationId,@peer=PeerPublicationId,@base=RunId FROM etl.FsMatchRun
        WHERE SourceCode='FS_DPHS' AND IsCurrent=1;
        SELECT TOP (1) @rpo=Id FROM etl.ImportBatch WHERE SourceCode='RPO' ORDER BY SnapshotDate DESC;
        BEGIN TRY
            BEGIN TRANSACTION;
            EXEC etl.CheckFsInputs 'FS_DPHS',@p,@peer,@rpo,@base;
            ROLLBACK; THROW 51401,'Stale peer was accepted',1;
        END TRY BEGIN CATCH IF @@TRANCOUNT>0 ROLLBACK; IF ERROR_NUMBER()<>51303 THROW; END CATCH""")
    # A manually protected identifier must stop the switch, even when the value happens to agree.
    sql(f"UPDATE {links} SET IsVerified=1 WHERE SourceCode='FS_DPHS'")
    try:
        publish("FS_DPHS",failure="Protected identifiers")
        check(f"EXISTS(SELECT 1 FROM {links} WHERE SourceCode='FS_DPHS' AND IsVerified=1)"
              " AND (SELECT COUNT(*) FROM etl.FsMatchRun WHERE SourceCode='FS_DPHS')=1")
    finally:
        sql(f"UPDATE {links} SET IsVerified=0 WHERE SourceCode='FS_DPHS'")
    publish("FS_DPHS")
    check("EXISTS(SELECT 1 FROM etl.FsMatchRun WHERE SourceCode='FS_DPHS' AND IsCurrent=1 AND PeerPublicationId="
          "(SELECT PublicationId FROM etl.FsMatchRun WHERE SourceCode='FS_DSRDP' AND IsCurrent=1))")
    print("PASS stale peer, protected identifier refusal, corrected peer refresh")

    # A same-start conflict affects only the I?O used by a currently eligible candidate.
    sql("""INSERT registry.SubjectIdentifier(SubjectId,IdentifierTypeCode,IdentifierValue,SourceCode,ValidFrom,ValidTo)
        SELECT SubjectId,'ICO','00000002','RPO','20200101','20210101'
        FROM registry.SourceRecord WHERE SourceCode='RPO' AND SourceEntityId='2'""")
    batch(25)
    check("(SELECT COUNT(*) FROM etl.vFsAttributionFreshness WHERE Freshness='Stale')=2")
    output = invoke(args.publisher, "--sync-fs", db, folder / "archive", folder)
    assert output.count("freshness=Fresh") == 2, output
    check(f"EXISTS(SELECT 1 FROM {view} WHERE IdentifierValue='0022345678' AND ReasonCode='ActiveIcoEndConflict')"
          f" AND NOT EXISTS(SELECT 1 FROM {links} WHERE IdentifierValue='0022345678')")
    output = invoke(args.publisher, "--sync-fs", db, folder / "archive", folder)
    assert output.count("already published") == 2, output

    # A future VAT publication can be ingested while only its attribution is deferred.
    ingest([item("00000001","SK5555555555","?4")],True,list_date="26122026",publish_source=False)
    output = invoke(args.publisher, "--sync-fs", db, folder / "archive", folder, failure="WaitingForRpo")
    assert "FS_DPHS freshness=WaitingForRpo" in output and "FS_DSRDP freshness=Fresh" in output, output
    check("(SELECT LatestListDate FROM etl.vFsAttributionFreshness WHERE SourceCode='FS_DPHS')='20261226'")
    print("PASS live-style orchestration, idempotent retry, future list deferral, freshness and active I?O conflict")

    # Leave an actual projected link for the deployment withdrawal smoke test.
    subject(6, "00000006")
    ingest([a,b,absent,item("00000006","0062345678")])
    batch(26)
    publish("both")
    check(f"EXISTS(SELECT 1 FROM {links} WHERE SourceCode='FS_DSRDP' AND IdentifierValue='0062345678')")

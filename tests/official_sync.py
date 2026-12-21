"""Run against a fresh RpoHub_Test_* schema. No live catalog or hosted workers."""
import argparse
import collections
from contextlib import contextmanager
import csv
import gzip
import hashlib
import http.server
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile
import threading
import time

root = Path(__file__).resolve().parents[1]
parser = argparse.ArgumentParser()
parser.add_argument("database")
parser.add_argument("--archive", type=Path, help="Optional verified December archive for real reversal fixtures")
parser.add_argument("--configuration", choices=["Debug", "Release"], default="Debug")
parser.add_argument("--worker", type=Path, help="Override the local worker DLL for isolated builds")
parser.add_argument("--measure-daily", action="store_true", help="Run only a synthetic daily timing workload")
args = parser.parse_args()
worker = args.worker.resolve() if args.worker else root / "src/RpoHub.Worker/bin" / args.configuration / "net8.0/RpoHub.Worker.dll"
db = args.database
if not re.fullmatch(r"RpoHub_Test_[A-Za-z0-9_]+", db):
    raise ValueError("Use a new disposable RpoHub_Test_* database")
server = "lpc:" + os.environ["COMPUTERNAME"]
env = dict(os.environ, ConnectionStrings__Registers=(
    f"Server={server};Database={db};Integrated Security=True;Encrypt=Optional;Connect Timeout=5"),
    Rpo__NormalizationBatchSize="2")


def sql(query):
    command = ["sqlcmd", "-S", server, "-E", "-I", "-b", "-d", db, "-t", "30",
               "-W", "-h", "-1", "-Q", "SET NOCOUNT ON; " + query]
    result = subprocess.run(command, capture_output=True, timeout=45)
    if result.returncode:
        raise RuntimeError(result.stdout + result.stderr)
    return result.stdout.decode(errors="replace").strip()


def check(expression):
    sql(f"IF NOT ({expression}) THROW 51099, 'Assertion failed', 1;")


def pack(folder, key, payload):
    path = folder / key
    path.parent.mkdir(exist_ok=True)
    data = gzip.compress(payload, mtime=0) if key.endswith(".gz") else payload
    path.write_bytes(data)
    inventory[key] = [key, len(data), hashlib.sha256(data).hexdigest(),
                      hashlib.md5(data).hexdigest(), "2026-12-21T00:00:00Z", "",
                      "https://fixtures.invalid/" + key]


def daily(day, records, export=None):
    body = {"exportDate": f"2026-12-{export or day:02}", "results": records}
    pack(folder, f"batch-daily/actual_2026-12-{day:02}.json.gz", json.dumps(body).encode())


@contextmanager
def hold_lock(resource, row=False):
    # A separate sqlcmd session holds the lock until we close its input.
    with subprocess.Popen(["sqlcmd", "-S", server, "-E", "-I", "-b", "-d", db],
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT) as proc:
        lock = "BEGIN TRAN; SELECT Id FROM etl.ImportFile WITH (UPDLOCK,ROWLOCK) WHERE RemoteKey LIKE '%.json.gz';" if row else ""
        proc.stdin.write(f"""{lock}
EXEC sys.sp_getapplock @Resource='{resource}', @LockMode='Exclusive', @LockOwner='Session', @LockTimeout=0;
GO
""".encode())
        proc.stdin.flush()
        try:
            for _ in range(20):
                if sql(f"SELECT APPLOCK_TEST('public','{resource}','Exclusive','Session')") == "0":
                    break
                time.sleep(0.1)
            else:
                raise RuntimeError("Failed to hold fixture lock")
            yield proc.stdin.close
        finally:
            proc.stdin.close()
            proc.wait(timeout=10)


def scheduled(remote, failure=None):
    before = set(folder.glob("*.log"))
    result = subprocess.run(["powershell.exe", "-NoProfile", "-NonInteractive", "-File",
                             str(root / "scripts/Invoke-RpoDailySync.ps1"), "-Database", db,
                             "-WorkerDirectory", str(worker.parent), "-Snapshot", "2026-12-05",
                             "-LogDirectory", str(folder)], cwd=folder, capture_output=True, timeout=90,
                            env=dict(env, Rpo__ExportBaseUrl=remote, ConnectionStrings__Registers=""))
    logs = set(folder.glob("*.log")) - before
    if len(logs) != 1:
        raise AssertionError(result.stderr)
    output = logs.pop().read_text(encoding="utf-8-sig")
    if result.returncode != int(bool(failure)) or f"exit={result.returncode}" not in output or (
            failure and failure not in output):
        raise AssertionError(output[-2400:])
    return output


def run(day, failure=None, remote=None, unlock=None):
    with (folder / "inventory.csv").open("w", newline="") as stream:
        writer = csv.writer(stream)
        writer.writerow("key,bytes,sha256,etag,last_modified_utc,verified_utc,source_url".split(","))
        writer.writerows(inventory.values())
    args_sync = ["dotnet", str(worker), "sync", db, "2026-12-05", f"2026-12-{day:02}", "--remote" if remote else str(folder)]
    with subprocess.Popen(args_sync, cwd=folder, env=dict(env, Rpo__ExportBaseUrl=remote) if remote else env,
                          stdout=subprocess.PIPE, stderr=subprocess.STDOUT) as result:
        lines = []

        def collect():
            for line in result.stdout:
                lines.append(line)
                if unlock and b"Retrying in" in line:
                    unlock()

        reader = threading.Thread(target=collect)
        reader.start()
        try:
            result.wait(timeout=90)
        except subprocess.TimeoutExpired:
            result.kill()
            raise
        finally:
            reader.join()
        output = b"".join(lines).decode(errors="replace")
    if (failure and (result.returncode != 1 or failure not in output)) or (not failure and result.returncode):
        raise AssertionError(output[-3600:])
    return output


requested = []


class FixtureServer(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        key = self.path[1:]
        if key.startswith("?list-type=2&prefix=batch-daily"):
            listing = "".join(f'<Contents><Key>{k}</Key><Size>{row[1]}</Size><ETag>"{row[3]}"</ETag></Contents>'
                              for k, row in inventory.items() if k.startswith("batch-daily/"))
            body = f"<ListBucketResult><IsTruncated>false</IsTruncated>{listing}</ListBucketResult>".encode()
            self.send_response(200)
        elif key in inventory:
            requested.append(key)
            body = (folder / key).read_bytes()
            self.send_response(200)
            self.send_header("ETag", '"' + inventory[key][3] + '"')
        else:
            self.send_error(404)
            return
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


def item(value, end=None):
    return {"value": value, "validFrom": "2020-01-01", **({"validTo": end} if end else {})}


def version(closed):
    end = "2026-12-06" if closed else None
    return {"id": 900000001, "establishment": "2020-01-01",
            "fullNames": [item("First", end)] + ([{"value": "Second", "validFrom": "2026-12-07"}] if end else []),
            "identifiers": [item("12345678", end)], "legalForms": [item({"code": "101", "value": "Form"}, end)],
            **({"termination": "2026-12-07"} if closed else {})}


a, b = version(False), version(True)
new = {"id": 900000002, "fullNames": [item("Later sparse", "2019-01-01")]}
sparse = {"id": 900000002, "establishment": "2026-12-06", "containsInconsistency": False}
inventory = {}


def actual_samples(archive):
    # Only IDs with A -> B -> A in the daily series. Never load the real baseline.
    versions = collections.defaultdict(list)
    paths = sorted((archive / "batch-daily").glob("actual_2026-12-*.json.gz"))
    for path in paths:
        with gzip.open(path) as stream:
            next(stream)
            for line in stream:
                row = line.strip().removeprefix(b",")
                if row == b"]}":
                    break
                match = re.match(rb'\{"id":(\d+),', row)
                entity = int(match[1]) if match else json.loads(row)["id"]
                versions[entity].append(hashlib.sha256(row).digest())
    chosen = {key for key, seq in versions.items()
              if any(v != seq[i] and v in seq[:i] for i, v in enumerate(seq[1:]))}
    if not chosen:
        raise AssertionError("Expected December reversal examples")
    samples = {}
    for path in paths:
        day = int(path.name[15:17])
        with gzip.open(path) as stream:
            samples[day] = [row for row in json.load(stream)["results"] if row["id"] in chosen]
    return samples


check("NOT EXISTS (SELECT 1 FROM etl.ImportBatch) AND NOT EXISTS (SELECT 1 FROM raw.SourceRecord)")
with tempfile.TemporaryDirectory() as tmp:
    folder = Path(tmp)
    scheduled("http://127.0.0.1:1/", "already applied initialization")
    address = {"street": "Long " + "x" * 4100, "buildingIndex": "0008", "regNumber": 0,
               "buildingNumber": "1/23", "municipality": {"value": "Town", "code": "0007", "codelistCode": "UCE"},
               "validFrom": "2021-01-01"}
    register = {"value": {"code": "001", "value": "Register", "codelistCode": "CL010112"},
                "registrationOffices": [item("First office"), item("Second office", "2019-12-31")],
                "registrationNumbers": [item("003"), item("003"), item("004", "bad-date")]}
    a.update(sourceRegister=register, addresses=[dict(address, postalCodes=["00001", "00001"]),
                                                {"validFrom": "2020-03-04", "validTo": "2020-03-04"}])
    b.update(addresses=[dict(address, validTo="2026-12-06")])
    new.update(addresses=[{"street": "Removed"}])
    part = "init_2026-12-05_001.json.gz"
    pack(folder, "batch-init/init_2026-12-05_list.txt", (part + "\n").encode())
    pack(folder, "batch-init/" + part, json.dumps({"exportDate": "2026-12-05", "results": [a]}).encode())
    if args.measure_daily:
        # Fixed, non-personal input for paired worker benchmarks. Both workers
        # start from the same one-row fixture and a 500-row warm-up export.
        env["Rpo__NormalizationBatchSize"] = "5000"
        run(5)
        for day in range(6, 13):
            rows = []
            for n in range(500):
                revision = 6 if n % 2 == 0 else day
                rows.append({"id": 800000000+n, "establishment": "2021-01-01",
                             "fullNames": [item(f"Fixture {n}")], "sourceRegister": register,
                             "addresses": [dict(address, street=f"Road {revision}", postalCodes=["00001"])]})
            daily(day, rows)
        run(6)
        start = time.perf_counter()
        run(12)
        print(f"Six daily files elapsed_ms={(time.perf_counter()-start)*1000:.1f}")
        print(sql("""SELECT CONVERT(char(10),SnapshotDate,23),DATEDIFF(ms,StartedAtUtc,AppliedAtUtc)
                     FROM etl.ImportBatch WHERE SnapshotDate>'20261206' ORDER BY SnapshotDate"""))
        check("(SELECT COUNT(*) FROM etl.ImportBatch WHERE AppliedAtUtc IS NOT NULL)=8")
        raise SystemExit(0)

    # Stop at the boundary between the last raw commit and file completion.
    sql("""EXEC('CREATE TRIGGER FailCompletion ON etl.ImportFile AFTER UPDATE AS
         IF EXISTS(SELECT 1 FROM inserted WHERE Status = ''Imported'') THROW 51110, ''Test file interruption'', 1;')""")
    run(5, "Test file interruption")
    check("(SELECT COUNT(*) FROM raw.SourceRecord)=1 AND NOT EXISTS(SELECT 1 FROM registry.Subject)")
    sql("DROP TRIGGER etl.FailCompletion")
    sql("UPDATE etl.ImportFile SET AttemptCount=3,Status='Failed' WHERE RemoteKey LIKE '%.json.gz'")
    run(5, "AttemptsExhausted")
    sql("UPDATE etl.ImportFile SET AttemptCount=1,Status='Skipped' WHERE RemoteKey LIKE '%.json.gz'")
    run(5, "NoPendingFiles")
    sql("UPDATE etl.ImportFile SET Status='Failed' WHERE RemoteKey LIKE '%.json.gz'")
    with hold_lock("RpoHub:RPO:InitializationFileClaim"):
        log = run(5, "ClaimBusy")
        assert log.count("Retrying in") == 3 and "Application lock timeout" in log
    check("EXISTS(SELECT 1 FROM etl.ImportFile WHERE Status='Failed' AND AttemptCount=1)")
    with hold_lock("RpoHub:Fixture:Row", row=True) as release:
        log = run(5, unlock=release)
        assert "SQL lock timeout" in log and "Retrying in" in log
    check("EXISTS(SELECT 1 FROM etl.ImportFile WHERE Status='Imported' AND AttemptCount=2)")
    print("PASS exhaustion, no work, bounded application lock contention and transient row lock recovery")
    check("(SELECT COUNT(*) FROM raw.SourceRecord)=1")
    subject = sql("SELECT SubjectId FROM registry.SourceRecord WHERE SourceEntityId='900000001'")
    if not re.fullmatch("[0-9a-fA-F-]{36}", subject):
        raise AssertionError("Expected a mapped subject")
    pid = int(sql("SELECT ProjectionId FROM registry.RpoProjection WHERE SourceEntityId='900000001'"))

    def check_projection_a():
        check(f"""(SELECT COUNT(*) FROM registry.RpoRegistrationOffice WHERE ProjectionId={pid})=2
            AND (SELECT COUNT(*) FROM registry.RpoRegistrationNumber WHERE ProjectionId={pid})=3
            AND (SELECT COUNT(*) FROM registry.RpoSeatAddress WHERE ProjectionId={pid})=2
            AND EXISTS(SELECT 1 FROM registry.RpoRegister WHERE ProjectionId={pid} AND Code='001')
            AND EXISTS(SELECT 1 FROM registry.RpoRegistrationNumber WHERE ProjectionId={pid}
                AND Ordinal=2 AND ValidTo IS NULL AND ValidToInvalid=1)
            AND EXISTS(SELECT 1 FROM registry.RpoRegistrationOffice WHERE ProjectionId={pid}
                AND ValidFrom='20200101' AND ValidTo='20191231')
            AND EXISTS(SELECT 1 FROM registry.RpoSeatAddress WHERE ProjectionId={pid} AND AddressOrdinal=0
                AND MunicipalityCode='0007' AND MunicipalityListCode='UCE' AND RegNumberText='0'
                AND BuildingNumber='1/23' AND BuildingIndex='0008' AND LEN(Street)=4105 AND ValidTo IS NULL)
            AND EXISTS(SELECT 1 FROM registry.RpoSeatAddress WHERE ProjectionId={pid} AND AddressOrdinal=1
                AND ValidFrom=ValidTo AND ValidFrom='20200304')
            AND (SELECT COUNT(*) FROM registry.RpoSeatPostalCode WHERE ProjectionId={pid}
                AND AddressOrdinal=0 AND PostalCode='00001')=2""")

    check_projection_a()
    print("PASS independent collections, duplicate occurrences, sparse, long text and exact endpoints")

    # Independent calls must ignore even a manually exposed incomplete row.
    sql("""BEGIN TRANSACTION;
        DECLARE @file uniqueidentifier=NEWID();
        INSERT etl.ImportFile (Id,SourceCode,RemoteKey,RemoteUri,BatchKind,Status)
        VALUES (@file,'RPO','incomplete','unused','Daily','Importing');
        INSERT raw.SourceRecord (SourceCode,SourceEntityId,JsonData,ContentHash,ImportFileId)
        VALUES ('RPO','101','{}',0x01,@file);
        EXEC etl.NormalizeRpoCoreBatch;
        EXEC etl.NormalizeRpoLegalLifecycleBatch;
        IF EXISTS(SELECT 1 FROM raw.SourceRecord WHERE ImportFileId=@file AND
                  (NormalizedAtUtc IS NOT NULL OR LegalLifecycleNormalizedAtUtc IS NOT NULL))
            THROW 51112,'Partial row normalized',1;
        ROLLBACK TRANSACTION;""")
    print("PASS independent normalization ignores incomplete files")

    daily(7, [b, sparse])
    run(7, "Missing consecutive daily")
    daily(6, [a], export=7)
    run(6, "does not match")
    daily(6, [{"id": n} for n in range(1, 2002)] + [{"id": "bad"}])
    run(6, "integer entity ID")
    daily(6, [a, a])
    run(6, "PRIMARY KEY")
    daily(6, [a, new])
    path = folder / "batch-daily/actual_2026-12-06.json.gz"
    good = path.read_bytes()
    path.write_bytes(good[:-2])
    run(6, "Inventory mismatch")
    path.write_bytes(good)
    check("(SELECT COUNT(*) FROM raw.SourceRecord)=1 AND (SELECT COUNT(*) FROM etl.ImportBatch)=1")
    print("PASS gap, wrong date, invalid row after 2000, duplicate ID and damaged archive")

    samples = actual_samples(args.archive) if args.archive else {}
    for day, rows in samples.items():
        daily(day, rows)
    daily(6, [a, new] + samples.get(6, []))
    daily(7, [b, sparse] + samples.get(7, []))
    daily(8, [a] + samples.get(8, []))
    sql("""INSERT etl.ImportFile (SourceCode,RemoteKey,RemoteUri,BatchKind,Status)
           VALUES ('RPO','batch-daily/actual_2026-12-06.json.gz','unused','Daily','Discovered')""")
    with http.server.HTTPServer(("127.0.0.1", 0), FixtureServer) as http_fixture:
        thread = threading.Thread(target=http_fixture.serve_forever, daemon=True)
        thread.start()
        try:
            run(6, remote=f"http://127.0.0.1:{http_fixture.server_port}/")
        finally:
            http_fixture.shutdown()
            thread.join()
    print("PASS loopback HTTP catalog, payload and pre-discovered file")
    check(f"""(SELECT COUNT(*) FROM raw.SourceRecord WHERE SourceEntityId='900000001')=2
        AND EXISTS(SELECT 1 FROM registry.SourceRecord s JOIN raw.SourceRecord r ON r.Id=s.CurrentRawRecordId
          JOIN etl.ImportFile f ON f.Id=r.ImportFileId WHERE s.SubjectId='{subject}' AND f.BatchKind='Daily')
        AND (SELECT COUNT(*) FROM registry.DataQualityObservation WHERE SourceEntityId='900000002')=1""")
    day6 = int(sql(f"SELECT ProjectedRawRecordId FROM registry.RpoProjection WHERE ProjectionId={pid}"))
    check(f"""EXISTS(SELECT 1 FROM registry.SourceRecord WHERE SourceEntityId='900000001'
              AND CurrentRawRecordId={day6})""")
    check_projection_a()
    run(6)
    good = path.read_bytes()
    saved = inventory["batch-daily/actual_2026-12-06.json.gz"]
    daily(6, [b])
    run(6, "Catalog changed")
    inventory["batch-daily/actual_2026-12-06.json.gz"] = saved
    path.write_bytes(good)
    check("""(SELECT COUNT(*) FROM raw.SourceRecord WHERE SourceEntityId='900000001')=2
        AND (SELECT COUNT(*) FROM registry.DataQualityObservation WHERE SourceEntityId='900000002')=1""")
    print("PASS unchanged repeat, new entity and same-file retry")

    # Simulate a process failure after core commit and before lifecycle commit.
    sql("EXEC('CREATE TRIGGER FailLifecycle ON registry.SubjectLifecycle AFTER UPDATE AS THROW 51111, ''Test interruption'', 1;')")
    run(8, "Test interruption")
    check("""EXISTS(SELECT 1 FROM etl.ImportBatch WHERE SnapshotDate='20261207' AND AppliedAtUtc IS NULL)
        AND NOT EXISTS(SELECT 1 FROM etl.ImportBatch WHERE SnapshotDate='20261208')
        AND EXISTS(SELECT 1 FROM raw.SourceRecord WHERE SourceEntityId='900000001'
            AND NormalizedAtUtc IS NOT NULL AND LegalLifecycleNormalizedAtUtc IS NULL)""")
    sql("DROP TRIGGER registry.FailLifecycle")
    # Staged raw data must suffice even with the package now offline.
    (folder / "batch-daily/actual_2026-12-07.json.gz").unlink()
    # A failed child replacement must leave the preceding projection intact.
    sql("""EXEC('CREATE TRIGGER FailProjection ON registry.RpoSeatAddress AFTER INSERT AS
        THROW 51132, ''Test projection rollback'', 1;')""")
    run(7, "Test projection rollback")
    sql("DROP TRIGGER registry.FailProjection")
    check(f"""EXISTS(SELECT 1 FROM registry.RpoProjection WHERE ProjectionId={pid} AND ProjectedRawRecordId={day6})
          AND (SELECT COUNT(*) FROM registry.RpoSeatPostalCode WHERE ProjectionId={pid})=2
          AND EXISTS(SELECT 1 FROM etl.ImportBatch WHERE SnapshotDate='20261207' AND AppliedAtUtc IS NULL)""")

    # Fail the final write after projection chunks have committed. Neither
    # checkpoint may advance, and the next run must skip all committed chunks.
    sql("""EXEC('CREATE TRIGGER FailCheckpoint ON etl.RpoProjectionState AFTER UPDATE AS
         IF EXISTS(SELECT 1 FROM inserted WHERE Status=''Ready'') THROW 51133, ''Test checkpoint rollback'', 1;')""")
    run(7, "Test checkpoint rollback")
    sql("DROP TRIGGER etl.FailCheckpoint")
    check("""EXISTS(SELECT 1 FROM etl.RpoProjectionState s JOIN etl.ImportBatch b ON b.Id=s.CoveredBatchId
        WHERE s.Status='Building' AND s.AfterSourceEntityId IS NOT NULL AND b.SnapshotDate='20261206')
        AND EXISTS(SELECT 1 FROM etl.ImportBatch WHERE SnapshotDate='20261207' AND AppliedAtUtc IS NULL)""")
    assert "Projected 0 records" in run(7)
    check(f"""EXISTS(SELECT 1 FROM registry.RpoSeatAddress WHERE ProjectionId={pid} AND ValidTo='20261206')
        AND NOT EXISTS(SELECT 1 FROM registry.RpoSeatPostalCode WHERE ProjectionId={pid})
        AND NOT EXISTS(SELECT 1 FROM registry.RpoRegistrationOffice WHERE ProjectionId={pid})
        AND NOT EXISTS(SELECT 1 FROM registry.RpoRegister WHERE ProjectionId={pid})
        AND NOT EXISTS(SELECT 1 FROM registry.RpoSeatAddress a JOIN registry.RpoProjection p
          ON p.ProjectionId=a.ProjectionId WHERE p.SourceEntityId='900000002')""")
    print("PASS projection rollback, atomic checkpoint, offline chunk resume, closed periods and removed arrays")
    check(f"""EXISTS(SELECT 1 FROM registry.Subject WHERE Id='{subject}' AND DisplayName='Second')
        AND EXISTS(SELECT 1 FROM registry.SubjectLifecycle WHERE SubjectId='{subject}' AND TerminatedOn='20261207')
        AND EXISTS(SELECT 1 FROM registry.Subject s JOIN registry.SourceRecord r ON r.SubjectId=s.Id
          WHERE r.SourceEntityId='900000002' AND s.DisplayName IS NULL)
        AND NOT EXISTS(SELECT 1 FROM registry.SubjectName n JOIN registry.SourceRecord r ON n.SubjectId=r.SubjectId
          WHERE r.SourceEntityId='900000002')""")
    for table, extra in [("SubjectName", "NameValue='First'"), ("SubjectIdentifier", "IdentifierTypeCode='ICO'"),
                         ("SubjectLegalForm", "LegalFormCode='101'")]:
        check(f"""(SELECT COUNT(*) FROM registry.{table} WHERE SubjectId='{subject}' AND {extra})=1
           AND EXISTS(SELECT 1 FROM registry.{table} WHERE SubjectId='{subject}' AND {extra} AND ValidTo='20261206')""")
    print("PASS lifecycle interruption/restart without package, sparse fields and closed intervals")

    run(8)
    check(f"""(SELECT COUNT(*) FROM raw.SourceRecord WHERE SourceEntityId='900000001')=4
        AND (SELECT COUNT(DISTINCT ContentHash) FROM raw.SourceRecord WHERE SourceEntityId='900000001')=2
        AND EXISTS(SELECT 1 FROM registry.Subject s JOIN registry.SourceRecord m ON m.SubjectId=s.Id
           JOIN raw.SourceRecord r ON r.Id=m.CurrentRawRecordId JOIN etl.ImportFile f ON f.Id=r.ImportFileId
           JOIN registry.SubjectLifecycle l ON l.SubjectId=s.Id
           WHERE s.Id='{subject}' AND s.DisplayName='First' AND l.TerminatedOn IS NULL AND f.RemoteKey LIKE '%12-08.json.gz')
        AND (SELECT COUNT(*) FROM registry.SubjectName WHERE SubjectId='{subject}')=1
        AND NOT EXISTS(SELECT 1 FROM registry.SubjectLegalForm WHERE SubjectId='{subject}' AND ValidTo IS NOT NULL)""")
    check_projection_a()
    check(f"""EXISTS(SELECT 1 FROM registry.RpoProjection p JOIN registry.SourceRecord s
       ON s.SourceEntityId=p.SourceEntityId AND s.SourceCode=p.SourceCode
       WHERE ProjectionId={pid} AND s.CurrentRawRecordId=p.ProjectedRawRecordId AND s.CurrentRawRecordId>{day6})""")
    print("PASS A -> B -> A, stable subject and corrected histories")
    if samples:
        run(20)
        run(20)
        observations = sum(map(len, samples.values()))
        check(f"""(SELECT COUNT(*) FROM raw.SourceRecord)={observations + 6}
            AND (SELECT COUNT(*) FROM etl.ImportBatch WHERE AppliedAtUtc IS NOT NULL)=16
            AND NOT EXISTS(SELECT 1 FROM raw.SourceRecord WHERE LegalLifecycleNormalizedAtUtc IS NULL OR NormalizedAtUtc IS NULL)
            AND NOT EXISTS(SELECT 1 FROM registry.SourceRecord s JOIN raw.SourceRecord r
              ON r.SourceEntityId=s.SourceEntityId AND r.Id>s.CurrentRawRecordId)""")
        check("""(SELECT COUNT(*) FROM raw.SourceRecord r WHERE EXISTS
            (SELECT 1 FROM raw.SourceRecord a JOIN raw.SourceRecord b ON b.SourceEntityId=a.SourceEntityId
             AND b.Id>a.Id AND b.ContentHash<>a.ContentHash WHERE a.SourceEntityId=r.SourceEntityId
             AND a.ContentHash=r.ContentHash AND b.Id<r.Id))=17""")
        print(f"PASS {observations} real observations from December reversions, daily checkpoints and replay")

    with http.server.HTTPServer(("127.0.0.1", 0), FixtureServer) as http_fixture:
        thread = threading.Thread(target=http_fixture.serve_forever, daemon=True)
        thread.start()
        remote = f"http://127.0.0.1:{http_fixture.server_port}/"
        try:
            last = 20 if samples else 8
            with hold_lock("RpoHub:RPO:Sync"):
                scheduled(remote, "Another synchronization is active")
            daily(last + 2, [a])
            scheduled(remote, "Missing consecutive daily")
            check(f"(SELECT MAX(SnapshotDate) FROM etl.ImportBatch)='202612{last:02}'")
            daily(last + 1, [b])
            sql("EXEC('CREATE TRIGGER FailAgain ON registry.SubjectLifecycle AFTER UPDATE AS THROW 51111, ''Test restart'', 1;')")
            scheduled(remote, "Test restart")
            sql("DROP TRIGGER registry.FailAgain")
            requested.clear()
            scheduled(remote)
            assert requested == [f"batch-daily/actual_2026-12-{last+2:02}.json.gz"]
            requested.clear()
            assert "No new daily exports" in scheduled(remote) and not requested
            check(f"(SELECT MAX(SnapshotDate) FROM etl.ImportBatch WHERE AppliedAtUtc IS NOT NULL)='202612{last+2:02}'")
            del inventory[f"batch-daily/actual_2026-12-{last+2:02}.json.gz"]
            scheduled(remote, "before checkpoint")
            pack(folder, "batch-daily/unexpected.json.gz", b"{}")
            scheduled(remote, "Unexpected daily package name")
            inventory.clear()
            scheduled(remote, "Empty daily catalog")
        finally:
            http_fixture.shutdown()
            thread.join()
    print("PASS baseline guard, scheduled latest, overlap, gap, resume, no repeat payload, stale/malformed/empty catalog and exit logs")

    # Simulate upgrading a database with working core/lifecycle checkpoints.
    sql("""DELETE FROM registry.RpoSeatAddress;
        DELETE FROM registry.RpoRegister;
        DELETE FROM registry.RpoProjection;
        UPDATE etl.RpoProjectionState SET Status='Empty',CoveredBatchId=NULL;""")
    scheduled("http://127.0.0.1:1/", "Projection not current")
    chunk = """DECLARE @n int,@done bit;
        EXEC etl.ProjectRpoChunk @ChunkSize=1,@Projected=@n OUTPUT,@Complete=@done OUTPUT;"""
    sql(chunk)
    check("""(SELECT COUNT(*) FROM registry.RpoProjection)=1 AND
        EXISTS(SELECT 1 FROM etl.RpoProjectionState WHERE Status='Building' AND AfterSourceEntityId IS NOT NULL)""")
    sql(chunk + """WHILE @done=0 EXEC etl.ProjectRpoChunk @ChunkSize=2,@Projected=@n OUTPUT,@Complete=@done OUTPUT;""")
    sql(chunk + "IF @done<>1 OR @n<>0 THROW 51135, 'Unexpected backfill work', 1;")
    check("""NOT EXISTS(SELECT 1 FROM registry.SourceRecord s LEFT JOIN registry.RpoProjection p
          ON p.SourceCode=s.SourceCode AND p.SourceEntityId=s.SourceEntityId
          WHERE s.SourceCode='RPO' AND (p.ProjectionId IS NULL OR p.ProjectedRawRecordId<>s.CurrentRawRecordId))
          AND EXISTS(SELECT 1 FROM etl.RpoProjectionState s JOIN etl.ImportBatch b ON s.CoveredBatchId=b.Id
              WHERE s.Status='Ready' AND b.SnapshotDate=(SELECT MAX(SnapshotDate) FROM etl.ImportBatch))""")
    print("PASS stale no-op refusal, backfill interruption, restart, exact coverage and idempotent rerun")

    # A bad collection must not silently replace a good projection with an empty set.
    # This is the last fixture and deliberately leaves an unapplied daily in the test database.
    daily(last + 3, [dict(a, addresses={"unexpected": True})])
    run(last + 3, "Invalid RPO register or address shape")
    check("""EXISTS(SELECT 1 FROM etl.ImportBatch WHERE AppliedAtUtc IS NULL AND BatchKind='Daily')
          AND EXISTS(SELECT 1 FROM registry.RpoProjection p JOIN registry.RpoSeatAddress a
              ON a.ProjectionId=p.ProjectionId WHERE p.SourceEntityId='900000001' AND a.BuildingIndex='0008')""")
    print("PASS malformed array blocks publication without losing prior projected rows")

"""Run against a fresh RpoHub_Test_* schema. No live catalog or hosted workers."""
import argparse
import collections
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

root = Path(__file__).resolve().parents[1]
parser = argparse.ArgumentParser()
parser.add_argument("database")
parser.add_argument("--archive", type=Path, help="Optional verified December archive for real reversal fixtures")
args = parser.parse_args()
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


def run(day, failure=None, remote=None):
    with (folder / "inventory.csv").open("w", newline="") as stream:
        writer = csv.writer(stream)
        writer.writerow("key,bytes,sha256,etag,last_modified_utc,verified_utc,source_url".split(","))
        writer.writerows(inventory.values())
    result = subprocess.run(["dotnet", str(root / "src/RpoHub.Worker/bin/Debug/net8.0/RpoHub.Worker.dll"),
                             "sync", db, "2026-12-05", f"2026-12-{day:02}", "--remote" if remote else str(folder)],
                            cwd=folder, env=dict(env, Rpo__ExportBaseUrl=remote) if remote else env,
                            capture_output=True, timeout=90)
    output = (result.stdout + result.stderr).decode(errors="replace")
    if (failure and (result.returncode != 1 or failure not in output)) or (not failure and result.returncode):
        raise AssertionError(output[-3600:])


class FixtureServer(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        key = self.path[1:]
        if key.startswith("?list-type=2&prefix=batch-daily"):
            listing = "".join(f'<Contents><Key>{k}</Key><Size>{row[1]}</Size><ETag>"{row[3]}"</ETag></Contents>'
                              for k, row in inventory.items() if k.startswith("batch-daily/"))
            body = f"<ListBucketResult><IsTruncated>false</IsTruncated>{listing}</ListBucketResult>".encode()
            self.send_response(200)
        elif key in inventory:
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
    part = "init_2026-12-05_001.json.gz"
    pack(folder, "batch-init/init_2026-12-05_list.txt", (part + "\n").encode())
    pack(folder, "batch-init/" + part, json.dumps({"exportDate": "2026-12-05", "results": [a]}).encode())
    # Stop at the boundary between the last raw commit and file completion.
    sql("""EXEC('CREATE TRIGGER FailCompletion ON etl.ImportFile AFTER UPDATE AS
         IF EXISTS(SELECT 1 FROM inserted WHERE Status = ''Imported'') THROW 51110, ''Test file interruption'', 1;')""")
    run(5, "Test file interruption")
    check("(SELECT COUNT(*) FROM raw.SourceRecord)=1 AND NOT EXISTS(SELECT 1 FROM registry.Subject)")
    sql("DROP TRIGGER etl.FailCompletion")
    run(5)
    check("(SELECT COUNT(*) FROM raw.SourceRecord)=1")
    subject = sql("SELECT SubjectId FROM registry.SourceRecord WHERE SourceEntityId='900000001'")
    if not re.fullmatch("[0-9a-fA-F-]{36}", subject):
        raise AssertionError("Expected a mapped subject")
    print("PASS local initialization and both normalization stages")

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
    run(7)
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

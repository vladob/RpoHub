"""FS-005 tests. Use a fresh local RpoHub_Test_* schema and the two downloaded ZIPs as XSD sources."""
import argparse
from collections import Counter
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile
import time
from xml.sax.saxutils import escape
import zipfile


parser = argparse.ArgumentParser()
parser.add_argument("database")
parser.add_argument("packages", type=Path)
parser.add_argument("worker", type=Path, help="Built RpoHub.Worker.dll")
args = parser.parse_args()
db = args.database
if not re.fullmatch(r"RpoHub_Test_[A-Za-z0-9_]+", db):
    raise ValueError("Use a fresh disposable local test database")
server = "lpc:" + os.environ["COMPUTERNAME"]
env = dict(os.environ, ConnectionStrings__Registers=(
    f"Server={server};Database={db};Integrated Security=True;Encrypt=Optional;Connect Timeout=5"))
income, vat = "DS_DSRDP", "DS_DPHS"
roots = {income: "ZoznamSubjektovRegistrovanychNaDP", vat: "ZoznamSubjektovRegistrovanychkDPH"}
history = {}


def sql(query):
    result = subprocess.run(["sqlcmd", "-S", server, "-E", "-I", "-b", "-d", db, "-W", "-h", "-1",
                             "-Q", "SET NOCOUNT ON; " + query], capture_output=True, timeout=30)
    if result.returncode:
        raise RuntimeError(result.stdout + result.stderr)
    return result.stdout.decode(errors="replace").strip()


def fixture(label, feed, day, rows, prefix=""):
    stem = feed.lower()
    with zipfile.ZipFile(args.packages / (stem + ".zip")) as official:
        schema = official.read(stem + ".xsd")
    path = folder / (label + ".zip")
    root = roots[feed]
    items = "".join("<ITEM>" + "".join(f"<{k}>{escape(v)}</{k}>" for k, v in row.items()) + "</ITEM>"
                    for row in rows)
    date = f"<DatumAktualizacieZoznamu>{day:02}122026</DatumAktualizacieZoznamu>"
    xml = f"{prefix}<{root}>{date}<{feed}>{items}</{feed}></{root}>"
    with zipfile.ZipFile(path, "w", zipfile.ZIP_DEFLATED) as z:
        z.writestr(stem + ".xsd", schema)
        z.writestr(stem + ".xml", xml.encode())
    return path


def invoke(path, feed=income, replace=None, failure=None, target=db):
    cmd = ["dotnet", str(args.worker), "fs-import", target, feed, str(path), str(folder / "keep")]
    if replace is not None:
        cmd.extend(["--replace", str(replace)])
    result = subprocess.run(cmd, capture_output=True, env=env, timeout=60)
    if failure:
        assert result.returncode and failure in result.stderr.decode(errors="replace"), result
        return
    assert result.returncode == 0, result
    match = re.search(rb"publication=(\d+) selected=(\d+) replay=(True|False)", result.stdout)
    assert match, result
    return int(match[1]), int(match[2]), match[3] == b"True"


def digest(row):
    # Independent canonical order differs from XML order for the last two VAT fields.
    order = ("DIC", "IC_DPH", "ICO", "NAZOV_DS", "OBEC", "PSC", "ULICA_CISLO", "STAT",
             "NAZOV_STATU", "DRUH_REG_DPH", "DATUM_REG", "PLAT_DPH_OD", "DATUM_ZMENY_DRUHU_REG")
    data = json.dumps({k: row[k] for k in order if k in row}, ensure_ascii=False, separators=(",", ":"))
    return hashlib.sha256(data.encode()).hexdigest().upper()


def accepted(path, rows, feed=income, replace=None):
    pid, selected, replay = invoke(path, feed, replace)
    assert pid == selected and not replay
    history[pid] = Counter(map(digest, rows))
    key = sql(f"SELECT f.RemoteKey FROM etl.ImportFile f JOIN etl.FsPublication p "
              f"ON p.ImportFileId=f.Id WHERE p.PublicationId={pid}")
    assert (folder / "keep" / key).read_bytes() == path.read_bytes()
    assert invoke(path, feed, replace) == (pid, pid, True)
    return pid


def verify():
    assert int(sql("SELECT COUNT(*) FROM etl.FsPublication")) == len(history)
    for pid, counts in history.items():
        rows = sql(f"SELECT CONVERT(varchar(64),ContentHash,2),Quantity FROM registry.FsObservation({pid})")
        result = [line.split() for line in rows.splitlines()]
        assert len(result) == len(counts) and {h: int(q) for h, q in result} == counts, pid
    assert sql("SELECT COUNT(*) FROM raw.SourceRecord WHERE ContentHash<>HASHBYTES('SHA2_256',"
               "CONVERT(varbinary(max),JsonData))") == "0"


assert sql("SELECT COUNT(*) FROM raw.SourceRecord") == "0"
assert sql("SELECT COUNT(*) FROM etl.ImportFile") == "0"
with tempfile.TemporaryDirectory() as work:
    folder = Path(work)
    a = {"DIC": "0000000001", "ICO": "00123456", "NAZOV_DS": 'Číslo "A" & B', "PSC": ""}
    b = dict(a, NAZOV_DS="Nový názov")
    other = {"DIC": "0000000002"}
    first = fixture("first", income, 1, [a, a, other])
    invoke(first, failure="matching", target=db + "_Wrong")
    p1 = accepted(first, [a, a, other])
    # A concurrent importer must lose the claim without changing selection or creating a file.
    with subprocess.Popen(["sqlcmd", "-S", server, "-E", "-I", "-b", "-d", db],
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT) as lock:
        lock.stdin.write(b"EXEC sys.sp_getapplock @Resource='RpoHub:FS:FS_DSRDP',"
                         b"@LockMode='Exclusive',@LockOwner='Session',@LockTimeout=0;\nGO\n")
        lock.stdin.flush()
        try:
            for _ in range(20):
                if sql("SELECT APPLOCK_TEST('public','RpoHub:FS:FS_DSRDP','Exclusive','Session')") == "0":
                    break
                time.sleep(0.1)
            else:
                raise AssertionError("Fixture lock unavailable")
            invoke(first, failure="already busy")
        finally:
            lock.stdin.close()
            lock.wait(timeout=10)
    archived = next((folder / "keep").rglob("*.zip"))
    archived.write_bytes(b"damaged fixture")
    invoke(first, failure="digest mismatch")
    archived.write_bytes(first.read_bytes())
    print("PASS database guard, competing session and archive integrity checks")
    second = fixture("second", income, 2, [other, a, a])
    p2 = accepted(second, [other, a, a])
    assert sql("SELECT COUNT(*) FROM raw.FsMembership") == "2"
    correction = fixture("corrected", income, 2, [b, other])
    invoke(correction, failure="requires --replace")
    p3 = accepted(correction, [b, other], replace=p2)
    assert invoke(second) == (p2, p3, True)
    p4 = accepted(second, [other, a, a], replace=p3)
    assert invoke(correction, replace=p2) == (p3, p4, True)
    invoke(fixture("stale", income, 2, [a]), replace=p2, failure="requires --replace")
    accepted(fixture("absent", income, 3, [other]), [other])
    accepted(fixture("back", income, 4, [a, other]), [a, other])
    assert sql("SELECT COUNT(*) FROM raw.SourceRecord") == "3"
    assert sql("SELECT COUNT(*) FROM raw.FsMembership") == "5"
    assert sql("SELECT COUNT(*) FROM etl.ImportFile") == "5"
    verify()
    print("PASS repeat, reorder, correction guards, explicit restoration, historical gap and quantities")

    member = {"IC_DPH": "SK1234567890", "ICO": "00000001", "DRUH_REG_DPH": "§4b",
              "DATUM_REG": "01.01.2020", "DATUM_ZMENY_DRUHU_REG": "01.02.2020", "PLAT_DPH_OD": "01.03.2020"}
    anonymous = {k: v for k, v in member.items() if k != "ICO"}
    rows = [member, dict(member, ICO="00000002"), anonymous, anonymous, dict(member, ICO=""), {}]
    accepted(fixture("group", vat, 2, rows), rows, vat)
    accepted(fixture("late", income, 1, [a, b]), [a, b], replace=p1)
    assert sql("SELECT MAX(b.SnapshotDate) FROM etl.FsPublication p JOIN etl.ImportBatch b "
               "ON b.Id=p.ImportBatchId WHERE IsSelected=1 AND p.SourceCode='FS_DSRDP'") == "2026-12-04"
    verify()
    print("PASS late correction, independent feeds, VAT group, three dates, missing vs empty, duplicate anonymous rows")

    invoke(fixture("empty", income, 5, []), failure="Empty")
    invoke(fixture("schema", income, 5, [{"DIC": "x"*61}]), failure="Invalid FS XML")
    invoke(fixture("dtd", income, 5, [a], "<!DOCTYPE test>"), failure="Invalid FS XML")
    bad = fixture("badcrc", income, 5, [a])
    data = bytearray(bad.read_bytes())
    data[data.rindex(b"PK\x01\x02") + 16] ^= 1
    bad.write_bytes(data)
    invoke(bad, failure="CRC mismatch")
    verify()
    print("PASS empty, schema, DTD and ZIP CRC rejection with no disappearance")

    sql("EXEC(N'CREATE TRIGGER raw.FsTestFailure ON raw.FsMembership AFTER INSERT AS "
        "BEGIN THROW 51100,''forced interruption'',1; END')")
    retry = fixture("retry", income, 5, [other, {"DIC": "1234567890"}])
    try:
        invoke(retry, failure="forced interruption")
        verify()
        assert sql("SELECT COUNT(*) FROM raw.SourceRecord WHERE JSON_VALUE(JsonData,'$.DIC')='1234567890'") == "0"
    finally:
        sql("DROP TRIGGER raw.FsTestFailure")
    accepted(retry, [other, {"DIC": "1234567890"}])
    verify()
    sql("EXEC etl.NormalizeRpoLegalLifecycleBatch @BatchSize=10")
    assert sql("SELECT COUNT(*) FROM raw.SourceRecord WHERE NormalizedAtUtc IS NOT NULL "
               "OR LegalLifecycleNormalizedAtUtc IS NOT NULL") == "0"
    assert sql("SELECT COUNT(*) FROM registry.SubjectIdentifier") == "0"
    print("PASS transaction rollback, retry, RPO pending path, no attribution")

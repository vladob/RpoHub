"""Add business-specific cases after tests/fs_attribution.py in the dedicated test catalog."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import zipfile

catalog, package_dir, publisher = sys.argv[1:]
if catalog != "RpoHub_Test_FS011_Business":
    raise ValueError("This fixture writes only to the dedicated business test catalog.")

server = "lpc:" + os.environ["COMPUTERNAME"]

def sql(query):
    return subprocess.check_output(
        ["sqlcmd", "-S", server, "-E", "-I", "-b", "-W", "-h", "-1", "-d", catalog,
         "-Q", "SET NOCOUNT ON; " + query], text=True, timeout=60).strip()

def row(ico, vat, kind):
    payer = "<PLAT_DPH_OD>01.01.2020</PLAT_DPH_OD>"
    return (f"<ITEM><IC_DPH>{vat}</IC_DPH><ICO>{ico}</ICO>"
            "<NAZOV_DS>Office Test</NAZOV_DS><OBEC>Town</OBEC><PSC>00123</PSC>"
            f"<ULICA_CISLO>Park 1/23</ULICA_CISLO><DRUH_REG_DPH>{kind}</DRUH_REG_DPH>"
            f"<DATUM_REG>01.01.2020</DATUM_REG>{payer}</ITEM>")

def publisher_call(*args):
    subprocess.run(["dotnet", publisher, *map(str, args)], check=True, timeout=90)

with tempfile.TemporaryDirectory() as work:
    folder = Path(work)
    with zipfile.ZipFile(Path(package_dir) / "ds_dphs.zip") as original:
        xsd = original.read("ds_dphs.xsd")
    rows = (row("00000001", "SK5555555555", "§4") +
            row("00000003", "SK9876543210", "§4b") +
            row("00000006", "SK9876543210", "§4b") +
            row("", "SK9876543210", "§4b") +
            row("80008888", "SK7777777777", "§4"))
    xml = ("<ZoznamSubjektovRegistrovanychkDPH><DatumAktualizacieZoznamu>26122026</DatumAktualizacieZoznamu>"
           f"<DS_DPHS>{rows}</DS_DPHS></ZoznamSubjektovRegistrovanychkDPH>")
    with zipfile.ZipFile(folder / "ds_dphs.zip", "w", zipfile.ZIP_DEFLATED) as archive:
        archive.writestr("ds_dphs.xsd", xsd)
        archive.writestr("ds_dphs.xml", xml.encode("utf-8"))
    current = sql("SELECT PublicationId FROM etl.FsSelected('FS_DPHS',NULL)")
    publisher_call("--import-fs", catalog, "DS_DPHS", folder / "ds_dphs.zip", folder / "archive", current)
    publisher_call("--publish-test", catalog, "FS_DPHS")

print(sql("""
DECLARE @subject uniqueidentifier,@raw bigint,@p bigint,@batch uniqueidentifier;
SELECT @subject=SubjectId,@raw=CurrentRawRecordId FROM registry.SourceRecord WHERE SourceCode='RPO' AND SourceEntityId='6';
SELECT TOP(1) @batch=Id FROM etl.ImportBatch WHERE SourceCode='RPO' ORDER BY SnapshotDate DESC;
IF @subject IS NULL OR EXISTS(SELECT 1 FROM registry.SubjectName WHERE SubjectId=@subject)
    THROW 51750,'Expected the unmodified stock FS fixture.',1;
INSERT registry.SubjectName(SubjectId,NameValue,SourceCode,ValidFrom,ValidTo)
    VALUES(@subject,'Office Test old','RPO','20200101','20261226'),
          (@subject,'Office Test','RPO','20261226',NULL),
          (@subject,'Office Test branch name','RPO','20261226',NULL);
INSERT registry.RpoProjection(SourceCode,SourceEntityId,ProjectedRawRecordId,SchemaVersion,ProjectedAtUtc)
    VALUES('RPO','6',@raw,1,SYSUTCDATETIME());
SET @p=SCOPE_IDENTITY();
INSERT registry.RpoSeatAddress(ProjectionId,AddressOrdinal,ValidFrom,ValidTo,ValidFromInvalid,ValidToInvalid,Street,BuildingNumber)
    VALUES(@p,0,'20200101','20261226',0,0,'Old Park','1'),
          (@p,1,'20261226',NULL,0,0,'Park','23'),
          (@p,2,'20261226',NULL,0,0,'Cross Street','8');
INSERT registry.RpoSeatPostalCode(ProjectionId,AddressOrdinal,PostalOrdinal,PostalCode)
    VALUES(@p,1,0,'00123'),(@p,1,1,'00124');
UPDATE etl.RpoProjectionState SET Status='Ready',CoveredBatchId=@batch,TargetBatchId=NULL WHERE SourceCode='RPO';
INSERT registry.DataQualityObservation(SourceCode,SourceEntityId,SubjectId,RuleCode,Severity,Details)
    VALUES('RPO','6',@subject,'TEST_FACT','Warning','Fixture evidence detail');
PRINT 'PASS business fixture extended';
"""))

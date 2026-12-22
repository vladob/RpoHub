"""Independent field comparison for an isolated RPO economic extraction pilot."""
import argparse
import base64
from datetime import date
from decimal import Decimal
import json
import os
import re
import subprocess

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("database")
args = parser.parse_args()
if not re.fullmatch(r"RpoHub_Test_[A-Za-z0-9_]+", args.database):
    parser.error("Use an isolated RpoHub_Test_* database")

# The SQL side only selects stored rows. Python parses the source separately.
groups = (
    ("activities", "RpoActivity", "t.Ordinal"),
    ("legalStatuses", "RpoLegalStatus", "t.Ordinal"),
    ("authorizations", "RpoAuthorization", "t.Ordinal"),
    ("otherLegalFacts", "RpoOtherLegalFact", "t.Ordinal"),
    ("equities", "RpoEquity", "t.Ordinal"),
    ("deposits", "RpoDeposit", "t.Ordinal"),
    ("succession", "RpoSuccession", "t.Direction,t.Ordinal"),
)
queries = [
    f"(SELECT t.* FROM registry.{table} t WHERE t.ProjectionId=s.ProjectionId"
    f" ORDER BY {order} FOR JSON PATH,INCLUDE_NULL_VALUES)"
    for _, table, order in groups
]
queries += [
    """(SELECT n.* FROM registry.RpoDeposit t JOIN registry.RpoDepositNamePart n ON n.DepositId=t.DepositId
        WHERE t.ProjectionId=s.ProjectionId ORDER BY t.Ordinal,n.PartKind,n.Ordinal FOR JSON PATH,INCLUDE_NULL_VALUES)""",
    """(SELECT a.* FROM registry.RpoSuccession t JOIN registry.RpoSuccessionAddress a ON a.SuccessionId=t.SuccessionId
        WHERE t.ProjectionId=s.ProjectionId ORDER BY t.Direction,t.Ordinal FOR JSON PATH,INCLUDE_NULL_VALUES)""",
    """(SELECT p.* FROM registry.RpoSuccession t JOIN registry.RpoSuccessionPostalCode p ON p.SuccessionId=t.SuccessionId
        WHERE t.ProjectionId=s.ProjectionId ORDER BY t.Direction,t.Ordinal,p.Ordinal FOR JSON PATH,INCLUDE_NULL_VALUES)""",
]
query = """
SET NOCOUNT ON;
SELECT TOP (1200) p.ProjectionId,p.ProjectedRawRecordId INTO #Sample
FROM registry.RpoEconomicCoverage c JOIN registry.RpoProjection p
    ON p.ProjectionId=c.ProjectionId AND p.ProjectedRawRecordId=c.ProjectedRawRecordId
ORDER BY CHECKSUM(p.SourceEntityId),p.ProjectionId;
-- Include some rare succession rows even when the hash sample misses them.
INSERT #Sample
SELECT TOP (50) p.ProjectionId,p.ProjectedRawRecordId
FROM registry.RpoProjection p JOIN registry.RpoEconomicCoverage c
    ON c.ProjectionId=p.ProjectionId AND c.ProjectedRawRecordId=p.ProjectedRawRecordId
WHERE EXISTS(SELECT 1 FROM registry.RpoSuccession s WHERE s.ProjectionId=p.ProjectionId)
  AND NOT EXISTS(SELECT 1 FROM #Sample s WHERE s.ProjectionId=p.ProjectionId)
ORDER BY p.ProjectionId;
SELECT r.JsonData,
""" + ",\n".join(queries) + """
FROM #Sample s JOIN raw.SourceRecord r ON r.Id=s.ProjectedRawRecordId;
"""
powershell = """
$ErrorActionPreference='Stop'
$c=[Data.SqlClient.SqlConnection]::new("Server=lpc:$env:COMPUTERNAME;Database=$env:RPO_ECONOMIC_TEST_DB;Integrated Security=True")
try {
    $c.Open()
    $q=$c.CreateCommand()
    $q.CommandTimeout=120
    $q.CommandText=@"
""" + query + """
"@
    $r=$q.ExecuteReader()
    while($r.Read()){
        for($i=0;$i -lt $r.FieldCount;$i++){
            $value=if($r.IsDBNull($i)){'[]'}else{$r.GetString($i)}
            [Console]::WriteLine([Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($value)))
        }
    }
} finally {$c.Dispose()}
"""


class SourceNumber(str):
    """JSON numeric token retained independently from source string tokens."""


def code(obj, prop, prefix):
    value = obj.get(prop) or {}
    return {prefix + suffix: value.get(key) for suffix, key in
            (("Code", "code"), ("ListCode", "codelistCode"), ("Label", "value"))}


def dates(obj, fields=(("ValidFrom", "validFrom"), ("ValidTo", "validTo"))):
    result = {}
    for sql_name, json_name in fields:
        value = obj.get(json_name)
        valid = value is None
        if isinstance(value, str):
            try:
                valid = date.fromisoformat(value).isoformat() == value
            except ValueError:
                valid = False
        result[sql_name] = value if valid else None
        result[sql_name + "Invalid"] = not valid
    return result


def amount(obj, prop, prefix):
    source = obj.get(prop)
    token = None if prop not in obj else 0 if source is None else 2 if isinstance(source, SourceNumber) else 1
    parsed = None
    if isinstance(source, str) and len(source) <= 4000 and re.fullmatch(r"[+-]?[0-9]+(?:\.[0-9]+)?", source):
        whole, _, fraction = source.lstrip("+-").partition(".")
        if len(whole.lstrip("0")) <= 28 and len(fraction.rstrip("0")) <= 10:
            parsed = Decimal(source)
    return {prefix + "Text": source, prefix + "TokenType": token,
            prefix + "Decimal": parsed, prefix + "Invalid": source is not None and parsed is None}


def expected(raw, actual):
    outputs = [[] for _ in queries]
    for group, (prop, _, _) in enumerate(groups[:6]):
        deposit_ids = {row["Ordinal"]: row["DepositId"] for row in actual[5]}
        for ordinal, entry in enumerate(raw.get(prop) or []):
            value = dict(Ordinal=ordinal, **dates(entry))
            if group == 0:
                value.update(EconomicActivityDescription=entry.get("economicActivityDescription"),
                             **dates(entry, (("SuspendedFrom", "suspendedFrom"), ("SuspendedTo", "suspendedTo"))))
            elif group == 1:
                value.update(code(entry, "value", "Status"))
            elif group in (2, 3):
                value["Value"] = entry.get("value")
            elif group == 4:
                value.update(**code(entry, "currency", "Currency"), **amount(entry, "value", "Value"),
                             **amount(entry, "valuePaid", "ValuePaid"), **amount(entry, "valueApproved", "ValueApproved"))
            else:
                person = entry.get("personName")
                value.update(DepositType=entry.get("type"), FullName=entry.get("fullName"), HasPersonName=person is not None,
                             FormattedPersonName=(person or {}).get("formatedName"),
                             **code(entry, "currency", "Currency"), **amount(entry, "amount", "Amount"))
                for kind, field in enumerate(("givenNames", "familyNames", "givenFamilyNames", "prefixes", "postfixes"), 1):
                    for i, part in enumerate((person or {}).get(field) or []):
                        item = {"value": part} if kind < 4 else part
                        outputs[7].append(dict(DepositId=deposit_ids.get(ordinal),PartKind=kind,Ordinal=i,
                                               Text=item.get("value"),Code=item.get("code"),ListCode=item.get("codelistCode")))
            outputs[group].append(value)
    succession_ids = {(row["Direction"], row["Ordinal"]): row["SuccessionId"] for row in actual[6]}
    for direction, prop in enumerate(("successors", "predecessors"), 1):
        for ordinal, entry in enumerate(raw.get(prop) or []):
            succession_id = succession_ids.get((direction, ordinal))
            outputs[6].append(dict(Direction=direction,Ordinal=ordinal,RelatedIdentifier=entry.get("identifier"),
                                   FullName=entry.get("fullName"),**dates(entry)))
            address = entry.get("address")
            if address is None:
                continue
            fields = (("FormattedAddress", "formatedAddress"), ("Street", "street"),
                      ("RegNumberText", "regNumber"), ("BuildingNumber", "buildingNumber"),
                      ("BuildingIndex", "buildingIndex"))
            outputs[8].append(dict(SuccessionId=succession_id, **dates(address),
                                   **{col: address.get(key) for col, key in fields},
                                   **code(address, "municipality", "Municipality"), **code(address, "district", "District"),
                                   **code(address, "country", "Country")))
            outputs[9].extend(dict(SuccessionId=succession_id,Ordinal=i,PostalCode=value)
                              for i, value in enumerate(address.get("postalCodes") or []))
    return outputs


totals = [0] * len(queries)
parents = 0
with subprocess.Popen(["powershell.exe", "-NoProfile", "-NonInteractive", "-Command", powershell],
                      stdout=subprocess.PIPE, env=dict(os.environ, RPO_ECONOMIC_TEST_DB=args.database)) as proc:
    try:
        for line in proc.stdout:
            source = json.loads(base64.b64decode(line), parse_int=SourceNumber, parse_float=SourceNumber)
            actual = [json.loads(base64.b64decode(next(proc.stdout)), parse_float=Decimal) for _ in queries]
            wanted = expected(source, actual)
            for index in range(len(groups)):
                actual[index] = [{k: v for k, v in row.items() if k not in ("ProjectionId", "DepositId", "SuccessionId")}
                                 for row in actual[index]]
            for group, (want, got) in enumerate(zip(wanted, actual)):
                if got != want:
                    raise RuntimeError(f"Economic projection mismatch at sample parent {parents}, group {group}")
                totals[group] += len(got)
            parents += 1
    except BaseException:
        proc.kill()
        raise
    if proc.wait() or not 1200 <= parents <= 1250:
        raise RuntimeError(f"Expected 1200 to 1250 sample parents, compared {parents}")
print(f"PASS {parents} parents, counts by family {totals}, zero differences")

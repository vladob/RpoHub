"""Independent unit and remaining-root parity on an isolated pilot."""
import argparse
import base64
from collections import Counter
from datetime import date
from decimal import Decimal
import json
import os
import re
import subprocess

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("database")
parser.add_argument("--delta-census", action="store_true", help="Aggregate the latest applied daily shapes")
args = parser.parse_args()
if not re.fullmatch(r"RpoHub_Test_[A-Za-z0-9_]+", args.database):
    parser.error("Use an isolated RpoHub_Test_* database")

# JSON rows have stable source coordinates for comparison. Generated SQL IDs
# are discarded after the join from each exact owner.
root = "t.ProjectionId=s.ProjectionId"
unit = "registry.RpoUnit u"
stake = unit + " JOIN registry.RpoUnitStakeholder h ON h.UnitId=u.UnitId"
queries = [
    f"SELECT * FROM registry.RpoStatisticalClassification t WHERE {root}",
    f"SELECT * FROM registry.RpoAlternativeName t WHERE {root} ORDER BY t.Ordinal",
    f"SELECT * FROM registry.RpoShare t WHERE {root} ORDER BY t.Ordinal",
    """SELECT h.Ordinal ShareOrdinal,t.* FROM registry.RpoShare h
        JOIN registry.RpoShareNamePart t ON t.ShareId=h.ShareId WHERE h.ProjectionId=s.ProjectionId
        ORDER BY h.Ordinal,t.PartKind,t.Ordinal""",
    f"SELECT * FROM registry.RpoUnit t WHERE {root} ORDER BY t.Ordinal",
]
for table in ("RpoUnitName", "RpoUnitActivity", "RpoUnitAddress", "RpoUnitPostalCode"):
    order = "t.AddressOrdinal,t.Ordinal" if table.endswith("PostalCode") else "t.Ordinal"
    queries.append(f"SELECT u.Ordinal UnitOrdinal,t.* FROM {unit} JOIN registry.{table} t ON t.UnitId=u.UnitId"
                   f" WHERE u.ProjectionId=s.ProjectionId ORDER BY u.Ordinal,{order}")
queries += [
    f"SELECT u.Ordinal UnitOrdinal,h.* FROM {stake} WHERE u.ProjectionId=s.ProjectionId ORDER BY u.Ordinal,h.Ordinal",
]
for table, order in (("RpoUnitStakeholderNamePart", ",t.PartKind,t.Ordinal"),
                     ("RpoUnitStakeholderAddress", ""), ("RpoUnitStakeholderPostalCode", ",t.Ordinal")):
    queries.append(f"SELECT u.Ordinal UnitOrdinal,h.Ordinal StakeholderOrdinal,t.* FROM {stake}"
                   f" JOIN registry.{table} t ON t.StakeholderId=h.StakeholderId"
                   f" WHERE u.ProjectionId=s.ProjectionId ORDER BY u.Ordinal,h.Ordinal{order}")
query = """
SET NOCOUNT ON;
SELECT TOP(1200) p.ProjectionId,p.ProjectedRawRecordId INTO #Sample
FROM registry.RpoUnitCoverage c JOIN registry.RpoProjection p
    ON p.ProjectionId=c.ProjectionId AND p.ProjectedRawRecordId=c.ProjectedRawRecordId
ORDER BY CHECKSUM(p.SourceEntityId),p.ProjectionId;
-- Enrich with rarer families and unit stakeholders.
INSERT #Sample SELECT TOP(80) p.ProjectionId,p.ProjectedRawRecordId
FROM registry.RpoUnitCoverage c JOIN registry.RpoProjection p
    ON p.ProjectionId=c.ProjectionId AND p.ProjectedRawRecordId=c.ProjectedRawRecordId
WHERE (EXISTS(SELECT 1 FROM registry.RpoShare h WHERE h.ProjectionId=p.ProjectionId)
    OR EXISTS(SELECT 1 FROM registry.RpoAlternativeName n WHERE n.ProjectionId=p.ProjectionId)
    OR EXISTS(SELECT 1 FROM registry.RpoUnit u JOIN registry.RpoUnitStakeholder h ON h.UnitId=u.UnitId
              WHERE u.ProjectionId=p.ProjectionId))
  AND NOT EXISTS(SELECT 1 FROM #Sample s WHERE s.ProjectionId=p.ProjectionId)
ORDER BY CASE WHEN EXISTS(SELECT 1 FROM registry.RpoShare h WHERE h.ProjectionId=p.ProjectionId AND h.PersonNameTokenType=5) THEN 0
              WHEN EXISTS(SELECT 1 FROM registry.RpoAlternativeName n WHERE n.ProjectionId=p.ProjectionId) THEN 1 ELSE 2 END,
         p.ProjectionId;
SELECT r.JsonData,
""" + ",\n".join(f"({q} FOR JSON PATH,INCLUDE_NULL_VALUES)" for q in queries) + """
FROM #Sample s JOIN raw.SourceRecord r ON r.Id=s.ProjectedRawRecordId;
"""
if args.delta_census:
    query = """
SET NOCOUNT ON;
SELECT r.JsonData FROM etl.RpoProjectionState s JOIN etl.ImportFile f ON f.ImportBatchId=s.CoveredBatchId
JOIN raw.SourceRecord r ON r.ImportFileId=f.Id
JOIN registry.RpoProjection p ON p.SourceCode=r.SourceCode AND p.SourceEntityId=r.SourceEntityId AND p.ProjectedRawRecordId=r.Id
WHERE s.SourceCode='RPO' AND f.BatchKind='Daily';
"""
powershell = """
$ErrorActionPreference='Stop'
$c=[Data.SqlClient.SqlConnection]::new("Server=lpc:$env:COMPUTERNAME;Database=$env:RPO_UNIT_TEST_DB;Integrated Security=True")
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
    """Retain the lexical source number separately from JSON strings."""


def code(obj, prop, prefix):
    item = obj.get(prop) or {}
    return {prefix + suffix: item.get(key) for suffix, key in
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


def token(value):
    if value is None:
        return 0
    if isinstance(value, bool):
        return 3
    if isinstance(value, SourceNumber):
        return 2
    if isinstance(value, str):
        return 1
    if isinstance(value, list):
        return 4
    return 5


def kind(obj, key):
    return token(obj[key]) if key in obj else None


def amount(obj, prop, prefix):
    source = obj.get(prop)
    parsed = None
    if isinstance(source, str) and len(source) <= 4000 and re.fullmatch(r"[+-]?[0-9]+(?:\.[0-9]+)?", source):
        whole, _, fraction = source.lstrip("+-").partition(".")
        if len(whole.lstrip("0")) <= 28 and len(fraction.rstrip("0")) <= 10:
            parsed = Decimal(source)
    return {prefix + "Text": source, prefix + "TokenType": kind(obj, prop),
            prefix + "Decimal": parsed, prefix + "Invalid": source is not None and parsed is None}


def names(person, **owner):
    for k, prop in enumerate(("givenNames", "familyNames", "givenFamilyNames", "prefixes", "postfixes"), 1):
        for i, part in enumerate((person or {}).get(prop) or []):
            value = {"value": part} if k < 4 else part
            yield dict(**owner, PartKind=k, Ordinal=i, Text=value.get("value"),
                       Code=value.get("code"), ListCode=value.get("codelistCode"))


def address(obj):
    fields = (("FormattedAddress", "formatedAddress"), ("Street", "street"),
              ("RegNumberText", "regNumber"), ("BuildingNumber", "buildingNumber"), ("BuildingIndex", "buildingIndex"))
    return dict(**{col: obj.get(key) for col, key in fields}, **dates(obj),
                **code(obj, "municipality", "Municipality"), **code(obj, "district", "District"),
                **code(obj, "country", "Country"))


def identifier_status(obj):
    if "identifier" not in obj:
        return "Missing"
    value = obj["identifier"]
    if value is None:
        return "Null"
    if value == "":
        return "Empty"
    if value == "Neuveden\u00e9":
        return "Placeholder"
    return "Reported" if re.fullmatch(r"[0-9]+", value) else "Unrecognized"


life = (("EstablishedOn", "establishment"), ("TerminatedOn", "termination"))
suspension = (("SuspendedFrom", "suspendedFrom"), ("SuspendedTo", "suspendedTo"))


def expected(raw):
    out = [[] for _ in queries]
    classification = raw.get("statisticalCodes")
    if classification is not None:
        out[0].append(dict(**dates(classification, (("ActualizedOn", "statCodesActualization"),)),
                           **code(classification, "mainActivity", "MainActivity"), **code(classification, "esa2010", "Esa2010")))
    for i, item in enumerate(raw.get("alternativeNames") or []):
        out[1].append(dict(Ordinal=i, Value=item.get("value"), **dates(item)))
    for i, s in enumerate(raw.get("shares") or []):
        out[2].append(dict(Ordinal=i, **dates(s), **code(s, "shareType", "ShareType"),
                           ShareTypeTokenType=kind(s, "shareType"), ShareForm=s.get("shareForm"),
                           ShareFormTokenType=kind(s, "shareForm"), **amount(s, "shareNominalValue", "NominalValue"),
                           **code(s, "shareCurrency", "ShareCurrency"), ShareCurrencyTokenType=kind(s, "shareCurrency"),
                           **amount(s, "amountOfFunds", "AmountOfFunds"), Transferability=s.get("transferability"),
                           TransferabilityTokenType=kind(s, "transferability"), PersonNameTokenType=kind(s, "personName"),
                           FormattedPersonName=(s.get("personName") or {}).get("formatedName")))
        out[3].extend(names(s.get("personName"), ShareOrdinal=i))
    for u, item in enumerate(raw.get("organizationUnits") or []):
        out[4].append(dict(Ordinal=u, IdentifierText=item.get("identifier"), IdentifierStatus=identifier_status(item),
                           **code(item, "type", "UnitType"), **dates(item, life)))
        for i, n in enumerate(item.get("fullNames") or []):
            out[5].append(dict(UnitOrdinal=u, Ordinal=i, Value=n.get("value"), **dates(n)))
        for i, a in enumerate(item.get("activities") or []):
            out[6].append(dict(UnitOrdinal=u, Ordinal=i, EconomicActivityDescription=a.get("economicActivityDescription"),
                               **dates(a), **dates(a, suspension)))
        for i, a in enumerate(item.get("addresses") or []):
            out[7].append(dict(UnitOrdinal=u, Ordinal=i, **address(a)))
            out[8].extend(dict(UnitOrdinal=u, AddressOrdinal=i, Ordinal=j, PostalCode=v)
                          for j, v in enumerate(a.get("postalCodes") or []))
        for i, h in enumerate(item.get("stakeholders") or []):
            person = h.get("personName")
            out[9].append(dict(UnitOrdinal=u, Ordinal=i, RelatedIdentifier=h.get("identifier"), FullName=h.get("fullName"),
                               HasPersonName=person is not None, FormattedPersonName=(person or {}).get("formatedName"),
                               **dates(h), **dates(h, life), **code(h, "stakeholderType", "StakeholderType")))
            out[10].extend(names(person, UnitOrdinal=u, StakeholderOrdinal=i))
            a = h.get("address")
            if a is not None:
                out[11].append(dict(UnitOrdinal=u, StakeholderOrdinal=i, **address(a)))
                out[12].extend(dict(UnitOrdinal=u, StakeholderOrdinal=i, Ordinal=j, PostalCode=v)
                               for j, v in enumerate(a.get("postalCodes") or []))
    return out


scope = ("organizationUnits", "shares", "statisticalCodes", "alternativeNames")
paths = Counter()


def count_shapes(value, path):
    paths[(path, token(value))] += 1
    if isinstance(value, dict):
        for key, child in value.items():
            count_shapes(child, f"{path}.{key}")
    elif isinstance(value, list):
        for child in value:
            count_shapes(child, f"{path}[]")


totals = [0] * len(queries)
parents = 0
with subprocess.Popen(["powershell.exe", "-NoProfile", "-NonInteractive", "-Command", powershell],
                      stdout=subprocess.PIPE, env=dict(os.environ, RPO_UNIT_TEST_DB=args.database)) as proc:
    try:
        for line in proc.stdout:
            source = json.loads(base64.b64decode(line), parse_int=SourceNumber, parse_float=SourceNumber)
            if args.delta_census:
                for key in scope:
                    if key in source:
                        count_shapes(source[key], "$." + key)
            else:
                wanted = expected(source)
                for group, rows in enumerate(wanted):
                    actual = json.loads(base64.b64decode(next(proc.stdout)), parse_float=Decimal)
                    actual = [{k: v for k, v in row.items()
                               if k not in ("ProjectionId", "UnitId", "ShareId", "StakeholderId")} for row in actual]
                    if actual != rows:
                        raise RuntimeError(f"Unit projection mismatch at sample parent {parents}, group {group}")
                    totals[group] += len(actual)
            parents += 1
    except BaseException:
        proc.kill()
        raise
    if proc.wait() or (not args.delta_census and not 1200 <= parents <= 1280) or parents == 0:
        raise RuntimeError(f"Unexpected comparison size {parents}")
if args.delta_census:
    print("path\ttoken_type\toccurrences")
    for (path, node), count in sorted(paths.items()):
        print(f"{path}\t{node}\t{count}")
    print(f"# daily observations\t{parents}")
else:
    print(f"PASS {parents} parents, counts by family {totals}, zero differences")

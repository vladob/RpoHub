"""Compare projected party fields with raw JSON on an isolated pilot database."""
import argparse
import base64
from datetime import date
import json
import os
import re
import subprocess

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("database")
args = parser.parse_args()
if not re.fullmatch(r"RpoHub_Test_[A-Za-z0-9_]+", args.database):
    parser.error("Use an isolated RpoHub_Test_* database")

# No personal values are printed or stored in files. Base64 frames arbitrary
# Unicode and embedded line breaks for the local parent/child process pipe.
query = """
SET NOCOUNT ON;
SELECT TOP (1200) p.ProjectionId,p.ProjectedRawRecordId INTO #Sample
FROM registry.RpoPartyCoverage c JOIN registry.RpoProjection p
    ON p.ProjectionId=c.ProjectionId AND p.ProjectedRawRecordId=c.ProjectedRawRecordId
ORDER BY CHECKSUM(p.SourceEntityId),p.ProjectionId;
SELECT r.JsonData,
    (SELECT * FROM registry.RpoPartyOccurrence o WHERE o.ProjectionId=s.ProjectionId
     ORDER BY o.RoleKind,o.Ordinal FOR JSON PATH,INCLUDE_NULL_VALUES),
    (SELECT n.* FROM registry.RpoPartyOccurrence o JOIN registry.RpoNamePart n
     ON n.PartyOccurrenceId=o.PartyOccurrenceId WHERE o.ProjectionId=s.ProjectionId
     ORDER BY o.RoleKind,o.Ordinal,n.PartKind,n.Ordinal FOR JSON PATH,INCLUDE_NULL_VALUES),
    (SELECT a.* FROM registry.RpoPartyOccurrence o JOIN registry.RpoPartyAddress a
     ON a.PartyOccurrenceId=o.PartyOccurrenceId WHERE o.ProjectionId=s.ProjectionId
     ORDER BY o.RoleKind,o.Ordinal FOR JSON PATH,INCLUDE_NULL_VALUES),
    (SELECT c.* FROM registry.RpoPartyOccurrence o JOIN registry.RpoPartyPostalCode c
     ON c.PartyOccurrenceId=o.PartyOccurrenceId WHERE o.ProjectionId=s.ProjectionId
     ORDER BY o.RoleKind,o.Ordinal,c.Ordinal FOR JSON PATH,INCLUDE_NULL_VALUES)
FROM #Sample s JOIN raw.SourceRecord r ON r.Id=s.ProjectedRawRecordId;
"""
powershell = """
$ErrorActionPreference='Stop'
$c=[Data.SqlClient.SqlConnection]::new("Server=lpc:$env:COMPUTERNAME;Database=$env:RPO_PARTY_TEST_DB;Integrated Security=True")
try {
    $c.Open()
    $q=$c.CreateCommand()
    $q.CommandTimeout=120
    $q.CommandText=@"
""" + query + """
"@
    $r=$q.ExecuteReader()
    while($r.Read()){
        for($i=0;$i -lt 5;$i++){
            $value=if($r.IsDBNull($i)){'[]'}else{$r.GetString($i)}
            [Console]::WriteLine([Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($value)))
        }
    }
} finally {$c.Dispose()}
"""


def field_dates(obj, fields):
    result = {}
    for sql_name, json_name in fields:
        source = obj.get(json_name)
        valid = source is None
        if isinstance(source, str):
            try:
                valid = date.fromisoformat(source).isoformat() == source
            except ValueError:
                valid = False
        result[sql_name] = source if valid else None
        result[sql_name + "Invalid"] = not valid
    return result


def code_fields(obj, field, prefix):
    item = obj.get(field) or {}
    return {prefix + suffix: item.get(key) for suffix, key in
            (("Code", "code"), ("ListCode", "codelistCode"), ("Label", "value"))}


def expected_groups(raw, actual_parties):
    roles, names, addresses, postals = [], [], [], []
    validity = [("ValidFrom", "validFrom"), ("ValidTo", "validTo")]
    ids = {(r["RoleKind"], r["Ordinal"]): r["PartyOccurrenceId"] for r in actual_parties}
    for role, prop in enumerate(("statutoryBodies", "stakeholders"), 1):
        for ordinal, entry in enumerate(raw.get(prop) or []):
            party_id = ids.get((role, ordinal))
            person = entry.get("personName")
            roles.append(dict(
                RoleKind=role, Ordinal=ordinal, RelatedIdentifier=entry.get("identifier"),
                FullName=entry.get("fullName"), HasPersonName=person is not None,
                FormattedPersonName=(person or {}).get("formatedName"),
                **field_dates(entry, validity + [("EstablishedOn", "establishment"), ("TerminatedOn", "termination")]),
                **code_fields(entry, "stakeholderType", "RelationshipType"),
                **code_fields(entry, "statutoryBodyMember", "MemberFunction")))
            for kind, field in enumerate(("givenNames", "familyNames", "givenFamilyNames", "prefixes", "postfixes"), 1):
                for i, part in enumerate((person or {}).get(field) or []):
                    item = {"value": part} if kind < 4 else part
                    names.append(dict(PartyOccurrenceId=party_id, PartKind=kind, Ordinal=i,
                                      Text=item.get("value"), Code=item.get("code"), ListCode=item.get("codelistCode")))
            address = entry.get("address")
            if address is not None:
                values = {}
                for col, field in (("FormattedAddress", "formatedAddress"), ("Street", "street"),
                                   ("RegNumberText", "regNumber"), ("BuildingNumber", "buildingNumber"),
                                   ("BuildingIndex", "buildingIndex")):
                    value = address.get(field)
                    values[col] = None if value is None else str(value)
                addresses.append(dict(PartyOccurrenceId=party_id, **field_dates(address, validity), **values,
                                      **code_fields(address, "municipality", "Municipality"),
                                      **code_fields(address, "district", "District"),
                                      **code_fields(address, "country", "Country")))
                postals.extend(dict(PartyOccurrenceId=party_id, Ordinal=i, PostalCode=value)
                               for i, value in enumerate(address.get("postalCodes") or []))
    return roles, names, addresses, postals


def decode(line):
    return json.loads(base64.b64decode(line))


totals = [0] * 4
parents = 0
with subprocess.Popen(["powershell.exe", "-NoProfile", "-NonInteractive", "-Command", powershell],
                      stdout=subprocess.PIPE, env=dict(os.environ, RPO_PARTY_TEST_DB=args.database)) as proc:
    try:
        for line in proc.stdout:
            raw = decode(line)
            actual = [decode(next(proc.stdout)) for _ in range(4)]
            expected = expected_groups(raw, actual[0])
            actual[0] = [{k: v for k, v in role.items() if k not in ("PartyOccurrenceId", "ProjectionId")}
                         for role in actual[0]]
            for group, (want, got) in enumerate(zip(expected, actual)):
                if want != got:
                    raise RuntimeError(f"Party projection mismatch at sample parent {parents}, group {group}")
                totals[group] += len(got)
            parents += 1
    finally:
        if parents != 1200 and proc.poll() is None:
            proc.kill()
    if proc.wait() or parents != 1200:
        raise RuntimeError(f"Expected 1200 sample parents, compared {parents}")
print(f"PASS {parents} parents, role/name/address/postal counts {totals}, zero differences")

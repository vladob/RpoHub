"""Reconcile two completed previews of the same FS publications. Emit aggregate JSON only."""
import argparse
from collections import Counter, defaultdict
import csv
from itertools import zip_longest
import json
from pathlib import Path


def manifest(path):
    return json.loads((path / "complete.json").read_text(encoding="utf-8"))


def compare(before, after, publication):
    source = publication["Source"]
    totals = defaultdict(Counter)
    n = distinct = last_id = 0
    with (before / (source + ".tsv")).open(encoding="utf-8") as left, \
            (after / (source + ".tsv")).open(encoding="utf-8") as right:
        for old, new in zip_longest(csv.reader(left, delimiter="\t"), csv.reader(right, delimiter="\t")):
            if old is None or new is None or len(new) != 13 or old[:2] != new[:2] or old[7] != new[7] or old[12] != new[12]:
                raise ValueError("Membership or FS attributes changed")
            if new[0] == "RawId":
                if new != old or n:
                    raise ValueError("Incompatible headers")
                continue
            raw_id, q = map(int, new[:2])
            if raw_id <= last_id or q < 1:
                raise ValueError("Invalid order or quantity")
            last_id = raw_id
            distinct += 1
            n += q
            category, form, count, status, reason, role, evidence, warning, subject, pointer, kind = new[2:]
            totals["prior"][old[5]] += q
            totals["current"][status] += q
            totals["byCategory"][category + "/" + status] += q
            totals["byRole"][role + "/" + status] += q
            totals["byReason"][reason] += q
            totals["byCandidateCount"]["many" if int(count) > 1 else count] += q
            if category in ("Commercial", "OtherLegal"):
                totals["byForm"][form + "/" + status] += q
                totals["byScopeReason"][category + "/" + reason] += q
                totals["byRegistration"][kind + "/" + status] += q
                totals["byEvidence"][category + "/" + evidence] += q
                if status == "Reliable" and warning == "1":
                    raise ValueError("Source warning bypassed review")
            if old == new:
                continue
            delta = totals["changed"]
            delta["anyEmittedField"] += q
            if old[5] != status:
                delta["status"] += q
                totals["transitions"][old[5] + "/" + status] += q
            if old[5:7] != new[5:7]:
                delta["statusOrReason"] += q
                totals["reasonTransitions"][old[6] + "/" + reason] += q
            if old[4] != count:
                delta["count"] += q
            if old[10] != subject:
                delta["candidate"] += q
                if old[10] != "-" and subject != "-":
                    delta["singleToOtherSingle"] += q
            if old[11] != pointer:
                delta["pointer"] += q
            if old[8:10] != new[8:10]:
                delta["evidenceOrWarning"] += q
            if old[:11] == new[:11]:
                delta["pointerOnly"] += q

    if n != publication["Items"] or distinct != publication["Distinct"]:
        raise ValueError("Source reconciliation failed")
    return dict(observations=n, distinct=distinct, **totals)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("before", type=Path)
    parser.add_argument("after", type=Path)
    args = parser.parse_args()
    a, b = map(manifest, (args.before, args.after))
    pubs = [x["Publication"] for x in a["Results"]]
    if (pubs != [x["Publication"] for x in b["Results"]] or a["Fs"] != b["Fs"] or a["Version"] != b["Version"]
            or a["Checkpoint"]["Date"] >= b["Checkpoint"]["Date"]):
        raise ValueError("Pin the same feed revisions and rules across increasing checkpoints")
    print(json.dumps({p["Source"]: compare(args.before, args.after, p) for p in pubs}, indent=2, sort_keys=True))

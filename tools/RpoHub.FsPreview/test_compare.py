"""Small independent quantity and checkpoint fixtures. No SQL connection."""
import tempfile
import unittest
from pathlib import Path
from compare import compare


class ComparisonTests(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.before, self.after = Path(work.name) / "old", Path(work.name) / "new"
        self.before.mkdir()
        self.after.mkdir()
        self.pub = {"Source": "FS_DPHS", "Items": 5, "Distinct": 2}
        self.member = "1\t3\tCommercial\t112\t1\tReliable\tCorroborated\tMember\t++++Y-\t0\tA\t55\t§4b\n"
        self.unknown = "2\t2\tNoKey\t0\t0\tUnmatched\tMissingIco\tMember\t-\t0\t-\t0\t§4b\n"
        self.write(self.before, self.member + self.unknown)

    def write(self, folder, data):
        (folder / "FS_DPHS.tsv").write_text(data, encoding="utf-8")

    def test_quantity_and_provenance(self):
        self.write(self.after, self.member.replace("\t55\t", "\t58\t") + self.unknown)
        result = compare(self.before, self.after, self.pub)
        self.assertEqual(result["observations"], 5)
        self.assertEqual(result["byRole"], {"Member/Reliable": 3, "Member/Unmatched": 2})
        self.assertEqual(result["changed"]["pointerOnly"], 3)
        self.assertEqual(result["changed"]["status"], 0)

    def test_candidate_lost(self):
        self.write(self.after, "1\t3\tMultiple\t0\t2\tAmbiguous\tAmbiguousIco\tMember\t-\t0\t-\t0\t§4b\n" + self.unknown)
        result = compare(self.before, self.after, self.pub)
        self.assertEqual(result["transitions"], {"Reliable/Ambiguous": 3})

    def test_reject_changed_membership(self):
        for data in (self.member, self.member.replace("1\t3\t", "1\t4\t") + self.unknown):
            self.write(self.after, data)
            with self.assertRaises(ValueError):
                compare(self.before, self.after, self.pub)


if __name__ == "__main__":
    unittest.main()

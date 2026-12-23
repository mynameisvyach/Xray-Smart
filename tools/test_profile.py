"""Regression tests for the embedded jq profile renderer. Requires jq and Python 3."""
import json
from pathlib import Path
import subprocess
import tempfile
import unittest


class ProfileTest(unittest.TestCase):
    def render(self, domains):
        script = (Path(__file__).resolve().parents[1] / "install.sh").read_text()
        renderer = script.split("<<'XRAY_PROFILE'\n", 1)[1].split("\nXRAY_PROFILE\n", 1)[0]
        profile = [
            {"defaultSlot": 1, "strategy": "AsIs"},
            {"slot": 0, "port": "25"},
            {"slot": 1, "domain": domains},
            {"slot": -1, "network": "tcp,udp"},
        ]
        config = {"outbounds": [{"tag": "proxy-ru01"}], "routing": {"rules": []}}
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "profile.json"
            path.write_text(json.dumps(profile))
            return subprocess.run(
                ["jq", "-e", "--argjson", "count", "1", "--slurpfile", "profile", str(path), renderer],
                input=json.dumps(config), text=True, capture_output=True,
            )

    def test_long_list(self):
        for size in (1024, 1025, 1300):
            with self.subTest(size=size):
                domains = [f"full:d{i}.invalid" for i in range(size)]
                result = self.render(domains)
                self.assertEqual(result.returncode, 0, result.stderr)
                rules = json.loads(result.stdout)["routing"]["rules"]
                self.assertEqual([r["outboundTag"] for r in rules], ["block", "proxy-ru01", "direct"])
                self.assertEqual(rules[1]["domain"], domains)

    def test_invalid_tail_is_rejected(self):
        for value in ("", "ext:example.dat:test", "a" * 1025, None):
            result = self.render(["domain:example.invalid"] * 1024 + [value])
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("XS_RULE_2", result.stderr)


if __name__ == "__main__":
    unittest.main()

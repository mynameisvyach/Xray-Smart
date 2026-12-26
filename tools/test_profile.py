"""Regression tests for the embedded jq profile renderer. Requires jq and Python 3."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


class ProfileTest(unittest.TestCase):
    def render(self, domains, manual=False, dns=None, resolver=None, local_default=False):
        script = (Path(__file__).resolve().parents[1] / "install.sh").read_text()
        renderer = script.split("<<'XRAY_PROFILE'\n", 1)[1].split("\nXRAY_PROFILE\n", 1)[0]
        profile = [
            {"defaultSlot": 1, "strategy": "AsIs"},
            {"slot": 0, "port": "25"},
            {"slot": 1, "domain": domains},
            {"slot": -1, "network": "tcp,udp"},
        ]
        config = {"outbounds": [{"tag": "proxy-ru01"}], "routing": {"rules": []}}
        config["dns"] = {"servers": ["192.0.2.1"], "tag": "bootstrap-dns"}
        if resolver is not None:
            profile[0]["resolver"] = resolver
        if local_default:
            profile.pop()
        if manual:
            profile[0]["manualJSON"] = True
            profile[0]["groups"] = [{"kind": "random", "members": [1]}]
            profile.pop()  # No provider catch-all
        config["routing"]["rules"] = [
            {"type": "field", "domain": ["domain:local.invalid"], "balancerTag": "auto-proxy"},
            {"type": "field", "network": "tcp,udp", "outboundTag": "block"},
        ]
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "profile.json"
            path.write_text(json.dumps(profile))
            return subprocess.run(
                ["jq", "-e", "--argjson", "count", "1", "--slurpfile", "profile", str(path), renderer],
                env=dict(os.environ, XS_USE_LOCAL_FALLBACK=str(int(local_default)), XS_DNS=json.dumps(dns or {})), input=json.dumps(config), text=True, capture_output=True,
            )

    def test_profile_dns(self):
        resolver = {
            "tag": "provider",
            "servers": [{"address": "192.0.2.2", "tag": "special"}],
            "rules": [{"inboundTag": ["special"], "slot": -1, "network": "tcp,udp"}],
        }
        for manual in (False, True):
            result = self.render(["domain:example.invalid"], manual, {"mode": "profile", "capture": True}, resolver)
            self.assertEqual(result.returncode, 0, result.stderr)
            obj = json.loads(result.stdout)
            capture, special, fallback = obj["routing"]["rules"][:3]
            self.assertEqual(capture["inboundTag"], ["lan-tproxy4"])
            self.assertEqual(capture["port"], "53")
            self.assertEqual(special["inboundTag"], [obj["dns"]["servers"][0]["tag"]])
            self.assertEqual(special["outboundTag"], "direct")
            self.assertEqual(fallback["outboundTag"], "proxy-ru01")
            self.assertNotIn("lan-tproxy4", fallback["inboundTag"])
        default = self.render(["domain:example.invalid"], resolver=resolver)
        self.assertEqual(json.loads(default.stdout)["dns"]["servers"], ["192.0.2.1"])

    def test_custom_dns_and_fallback(self):
        custom = ["192.0.2.3", "tcp://192.0.2.4", "https://dns.example.invalid/dns-query"]
        for opts, expected in (({"mode": "profile"}, ["192.0.2.1"]),
                               ({"mode": "custom", "servers": custom}, custom)):
            result = self.render(["domain:example.invalid"], dns=opts)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(json.loads(result.stdout)["dns"]["servers"], expected)
        for servers in ([], ["192.0.2.999"], ["file:///tmp/test"], ["192.0.2.3"] * 9):
            result = self.render(["domain:example.invalid"], dns={"mode": "custom", "servers": servers})
            self.assertNotEqual(result.returncode, 0)

    def test_manual_profile_order(self):
        result = self.render(["domain:example.invalid"], manual=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        routing = json.loads(result.stdout)["routing"]
        port, domain, local, fallback = routing["rules"]
        self.assertEqual(local["balancerTag"], routing["balancers"][0]["tag"])
        self.assertEqual(local["domain"], ["domain:local.invalid"])
        self.assertEqual(port["port"], "25")
        self.assertEqual(domain["outboundTag"], "proxy-ru01")
        self.assertEqual(fallback["outboundTag"], "block")

    def test_subscription_local_default(self):
        result = self.render(["domain:example.invalid"], local_default=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        rules = json.loads(result.stdout)["routing"]["rules"]
        self.assertEqual(rules[-1]["outboundTag"], "block")
        self.assertEqual(rules[-2]["domain"], ["domain:local.invalid"])
        self.assertEqual(rules[-3]["domain"], ["domain:example.invalid"])

    def test_long_list(self):
        for size in (1024, 1025, 1300):
            with self.subTest(size=size):
                domains = [f"full:d{i}.invalid" for i in range(size)]
                result = self.render(domains)
                self.assertEqual(result.returncode, 0, result.stderr)
                rules = json.loads(result.stdout)["routing"]["rules"]
                self.assertEqual([r["outboundTag"] for r in rules], ["block", "proxy-ru01", "proxy-ru01", "direct"])
                self.assertEqual(rules[1]["domain"], domains)
                self.assertEqual(rules[2]["domain"], ["domain:local.invalid"])

    def test_invalid_tail_is_rejected(self):
        for value in ("", "ext:example.dat:test", "a" * 1025, None):
            result = self.render(["domain:example.invalid"] * 1024 + [value])
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("XS_RULE_2", result.stderr)


if __name__ == "__main__":
    unittest.main()

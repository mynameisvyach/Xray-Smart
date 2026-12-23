"""Offline checks for source isolation, endpoint expiry, policy routes and locks."""
import json
from pathlib import Path
import subprocess
import tempfile
import unittest

SRC = Path(__file__).resolve().parents[1] / "src"


class RuntimeTests(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.root = Path(work.name)
        for path in ["service/runtime.sh", "network/endpoints.sh"]:
            data = (SRC / path).read_text().replace("/tmp/", "./").replace(
                "/etc/xray-smart", ".").replace("/usr/libexec/xray-smart", ".")
            (self.root / Path(path).name).write_text(data)

    def shell(self, script):
        return subprocess.run(["sh", "-ec", ". ./runtime.sh\n" + script], cwd=self.root,
                              text=True, capture_output=True, check=True, timeout=8).stdout.strip()

    def test_source(self):
        self.assertEqual(self.shell("smart_source"), "keys")
        (self.root / "profile.json").write_text('[{"manualJSON":true}]')
        self.assertEqual(self.shell("smart_source"), "json")
        (self.root / "subscription.json").write_text("{}")
        self.assertEqual(self.shell("smart_source"), "subscription")
        (self.root / "candidate").write_text("[]")
        self.assertEqual(self.shell("smart_source candidate"), "keys")

    def test_lock(self):
        self.shell("""
smart_health_lock
if smart_health_lock;then exit 1;fi
smart_health_unlock
mkdir xray-smart-health.lock
if smart_health_lock;then exit 1;fi
touch xray-smart-health.lock/owner.99999999
smart_health_lock
smart_health_unlock
test ! -d xray-smart-health.lock
""")

    def test_policy(self):
        self.shell("""
ip() {
    case "$*" in
        'rule show') echo "167: from all fwmark 0x67 lookup $table";;
        'route show table 167') echo "$route";;
    esac
}
table=167
route='local default dev lo scope host'
smart_policy_ready
table=1670
if smart_policy_ready;then exit 1;fi
table=167
route=''
if smart_policy_ready;then exit 1;fi
""")

    def test_endpoint_cache(self):
        (self.root / "config.json").write_text(json.dumps({"outbounds": [
            {"protocol": "vless", "settings": {"address": "192.0.2.1", "port": 443}}]}))
        (self.root / "exclusions.json").write_text('[{"id":"vpn:udp:192.0.2.2:53","until":110}]')
        script = """
date() { echo "$now"; }
jq() { echo call >> count; command jq "$@"; }
now=100
. ./endpoints.sh
"""
        self.shell(script)
        rules = self.root / "xray-smart-endpoints/4.nft"
        self.assertIn("192.0.2.2 udp", rules.read_text())
        count = (self.root / "count").read_text()
        self.shell(script.replace("now=100", "now=105"))
        self.assertEqual(count, (self.root / "count").read_text())
        self.shell(script.replace("now=100", "now=110"))
        self.assertNotIn("192.0.2.2", rules.read_text())
        (self.root / "exclusions.json").write_text('[{"id":"vpn:tcp:192.0.2.3:443","until":0}]')
        self.shell(script.replace("now=100", "now=111"))
        self.assertIn("192.0.2.3 tcp", rules.read_text())


if __name__ == "__main__":
    unittest.main()

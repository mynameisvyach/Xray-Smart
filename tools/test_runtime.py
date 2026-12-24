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

    def test_interrupted_dat_boot(self):
        init = (SRC / "service/init.sh").read_text().replace("/etc/xray-smart", ".").replace("/usr/libexec/xray-smart", ".").replace("/tmp/", "./")
        (self.root / "init").write_text(init)
        self.shell("""
sync(){ :; }
procd_open_instance(){ echo "$1" >> opened; }
procd_set_param(){ :; }
procd_close_instance(){ :; }
smart_workers(){ echo 1; }
. ./init
mkdir -p geo/.incoming/recovery
echo prev > geo/.incoming/geosite.old
echo new > geo/geosite.dat
echo added > geo/geoip.dat
touch geo/.incoming/recovery/geoip.absent
echo prev > geo/.incoming/recovery/config.json
echo new > config.json
start_service
test ! -e opened
touch enabled
start_service
test "$(cat config.json)" = prev
test "$(cat geo/geosite.dat)" = prev
test ! -e geo/geoip.dat
test ! -d geo/.incoming/recovery
grep -q main opened
grep -q logwatch opened
echo newer > config.json
start_service
test "$(cat config.json)" = newer
""")

    def test_watchdog(self):
        runtime = self.root / "runtime.sh"
        runtime.write_text(runtime.read_text().replace("/proc/uptime", "uptime").replace(
            "/etc/init.d/xray-smart restart", "mock_restart"))
        self.shell("""
mock_restart(){ echo restart >> calls; }
smart_wait(){ return 0; }
smart_running(){ return 0; }
ubus(){ jq -cn --argjson pid "$$" '{"xray-smart":{instances:{main:{running:true,pid:$pid}}}}'; }
curl(){ echo 0; return "$failure"; }
echo 200.01 > uptime
echo '{}' > config.json
failure=28
smart_watchdog
test ! -e xray-smart-watchdog-misses
touch enabled
mkdir xray-smart-core.lock
smart_watchdog
test ! -e xray-smart-watchdog-misses
rmdir xray-smart-core.lock
smart_watchdog; smart_watchdog
test ! -e calls
failure=52
smart_watchdog
test ! -e xray-smart-watchdog-misses
failure=28
smart_watchdog; smart_watchdog; smart_watchdog
test "$(wc -l < calls)" -eq 1
smart_watchdog; smart_watchdog; smart_watchdog
test "$(wc -l < calls)" -eq 1
test ! -d xray-smart-health.lock
""")

    def test_delete_parked_keys(self):
        actions = (SRC / "service/actions.sh").read_text().replace(
            "/etc/xray-smart", ".").replace("/usr/libexec/xray-smart", ".").replace("/tmp/", "./")
        (self.root / "actions").write_text(actions)
        self.shell("""
echo 'exit 0' > installer.sh
echo '{}' > subscription.json
echo active > links.txt
printf 'first\\nsecond' > manual-links.txt
sh actions delete-link 2
test "$(cat manual-links.txt)" = first
sh actions delete-link 1
test ! -s manual-links.txt
test "$(cat links.txt)" = active
rm subscription.json
if sh actions delete-link 1; then exit 1; fi
test "$(cat links.txt)" = active
""")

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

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

    def test_change_exclusions(self):
        actions = (SRC / "service/actions.sh").read_text()
        action = "set_exclusions() {" + actions.split("set_exclusions() {", 1)[1].split("set_health_settings()", 1)[0]
        action = action.replace("/tmp/", "./")
        (self.root / "exclusions.json").write_text("[]")
        (self.root / "new").write_text('[{"id":"192.0.2.1"}]')
        setup = """
ROOT=.
SYSTEM=.
FW=./fw
smart_storage_ready(){ return 0; }
ucode(){ cp "$3" "$4"; }
nft(){ test -f chain; }
"""
        (self.root / "fw").write_text('test "$XRAY_APPLY_EXCLUSIONS" = 1 && test "$XRAY_EXCLUSIONS_ONLY" = 1 && test -f allow')
        run = setup + action + "set_exclusions new"
        self.assertIn("при включении", self.shell(run))
        (self.root / "enabled").touch()
        self.assertIn("выключен", self.shell(run))
        (self.root / "chain").touch()
        (self.root / "new").write_text("[]")
        with self.assertRaises(subprocess.CalledProcessError):
            self.shell(run)
        self.assertIn("192.0.2.1", (self.root / "exclusions.json").read_text())
        (self.root / "allow").touch()
        self.assertIn("применены", self.shell(run))
        self.assertEqual("[]", (self.root / "exclusions.json").read_text())

    def test_exclusion_during_active_probe(self):
        for path in ["service/actions.sh", "network/firewall.sh"]:
            data = (SRC / path).read_text().replace("/tmp/", "./").replace(
                "/etc/xray-smart", ".").replace("/usr/libexec/xray-smart", ".")
            (self.root / Path(path).name).write_text(data)
        self.shell("""
export PATH="$PWD:$PATH"
mkdir xray-smart-endpoints
touch enabled xray-smart-endpoints/4.nft xray-smart-endpoints/6.nft
date +%s > xray-smart-healthy
echo '[]' > exclusions.json
echo '{}' > config.json
echo '[{"id":"192.0.2.229","until":0}]' > input
echo 'smart_running(){ return 0; }' >> runtime.sh
echo 'smart_storage_ready(){ return 0; }' >> runtime.sh
echo 'exit 1' > endpoints.sh
echo 'exit 0' > ip
echo 'echo br-lan' > uci
echo 'echo "{}"' > ubus
cat > ucode <<'UC'
case "$2:$3" in
  validate:*) cp "$3" "$4";;
  rules:4) jq -r '.[]|"  ip saddr "+.id+" counter return"' exclusions.json;;
esac
UC
cat > nft <<'NFT'
if [ "$1" = -f ];then cp "$2" applied;fi
exit 0
NFT
chmod +x ucode nft ip uci ubus
smart_health_lock
sh actions.sh set-exclusions input
test -f xray-smart-health.lock/owner.$$
test ! -d xray-smart-fw.lock
cmp input exclusions.json
grep -Fq 'ip saddr 192.0.2.229 counter return' applied
smart_health_unlock
XRAY_EXCLUSIONS_ONLY=1 sh firewall.sh
test ! -d xray-smart-fw.lock
""")

    def test_diagnostic_details(self):
        script = (SRC / "service/diagnostics.sh").read_text()
        functions = script[script.index("routing_details(){"):script.index("issues=0")]
        (self.root / "config.json").write_text(json.dumps({
            "outbounds": [{"tag": "proxy-ru01"}],
            "routing": {"rules": [{"domain": ["domain:example.invalid"], "balancerTag": "profile-0"}],
                        "balancers": [{"tag": "profile-0", "selector": ["proxy-ru01"],
                                       "strategy": {"type": "leastPing"}}]}}))
        result = self.shell(functions + """
ROOT=.
work=.
running=no
routing_details
mixed=''
source_mode=subscription
routes=routes.json
ucode(){ echo '{"geosite":["test"],"geoip":[]}' > "$4"; }
dat_details /dev/null
curl(){ echo '000 0.1';return 97; }
probe_https 10808 test 5 || :
""")
        for value in ['"order":1', 'leastPing', '"missingLocal":["TEST"]', 'curl=97 (SOCKS)']:
            self.assertIn(value, result)
        self.assertNotIn("example.invalid", result)

    def test_full_log_export(self):
        diag = (SRC / "service/diagnostics.sh").read_text()
        functions = "report=" + diag.split("\nreport=", 1)[1].split('if [ "${1:-}" = acknowledge', 1)[0]
        setup = "ROOT=.\nwork=.\n" + functions.replace("/tmp/", "./")
        errors = self.root / "xray-smart-error.log"
        manager = self.root / "manager.log"
        access = self.root / "xray-smart-access.log"
        errors.write_text("Ошибка ядра\n" * 5000)
        manager.write_text("manager failure\n" * 500)
        access.write_text("private access log")
        self.shell(setup + """
echo receipt > meta
: > final
snapshot errors errors
snapshot manager manager
mv final "$report"
mv meta "$receipt"
""")
        report = (self.root / "xray-smart-diagnostic.txt").read_text()
        self.assertIn(errors.read_text(), report)
        self.assertIn(manager.read_text(), report)
        self.assertNotIn(access.read_text(), report)
        with self.assertRaises(subprocess.CalledProcessError):
            self.shell(setup + "acknowledge stale")
        self.assertTrue(manager.stat().st_size)
        with errors.open("a") as out:
            out.write("new event\n")
        self.shell(setup + "acknowledge receipt")
        self.assertEqual(errors.read_text(), "new event\n")
        self.assertEqual(manager.read_text(), "")
        self.assertEqual(access.read_text(), "private access log")
        self.assertFalse((self.root / "xray-smart-diagnostic.txt").exists())

    def shell(self, script):
        return subprocess.run(["sh", "-ec", ". ./runtime.sh\n" + script], cwd=self.root,
                              text=True, capture_output=True, check=True, timeout=8).stdout.strip()

    def test_portable_backup(self):
        # Replace router binaries only. Exercise the actual shell and jq in two clean targets.
        script = (SRC / "service/backup.sh").read_text()
        for name in ["/usr/libexec/xray-smart", "/etc/xray-smart"]:
            script = script.replace(name, ".")
        script = script.replace("/tmp/", "./").replace("/usr/bin/xray", "./xray").replace("/etc/init.d/xray-smart", "./init")
        (self.root / "backup.sh").write_text(script)
        (self.root / "installer.sh").write_text('if [ "$1" = candidate ]; then echo "{}" > "$5"; fi\n')
        (self.root / "geo-update.sh").write_text('test -s "$XRAY_DAT_PROFILE/rules" && touch fetched\n')
        for tool, cmd in {
            "init": 'echo "$1" >> calls',
            "xray": 'test ! -e reject',
            "ucode": '''if [ "$2" = categories ];then echo '{"geosite":[],"geoip":[]}' > "$4";else cp "$3" "$4";fi'''
        }.items():
            f = self.root / tool
            f.write_text("#!/bin/sh\n" + cmd + "\n")
            f.chmod(0o700)
        with (self.root / "runtime.sh").open("a") as f:
            f.write('\nPATH="$PWD:$PATH"\nsmart_detach(){ :; }\nsmart_wait(){ :; }\nsmart_storage_ready(){ :; }\n')
        meta = dict(name="Выбор", url="https://example.invalid/path", choices=[dict(name="Выбор")],
                    lanEntry="lan", hwid=True, userAgent="Synthetic/1",
                    device=dict(id="example-id-01", model="Test", os="Test", version="1"))
        files = {"subscription.json":meta, "dns.json":{"mode":"profile"}, "health-settings.json":{},
                 "exclusions.json":[], "routes.json":{"version":1}, "profile.json":[{"domain":["geosite:example"]}]}
        for name, value in files.items():
            (self.root / name).write_text(json.dumps(value))
        link = "vless://" + "test.invalid"
        (self.root / "links.txt").write_text(link+"\n")
        (self.root / "manual-links.txt").write_text(link+"#other\n")
        (self.root / "import-seed").write_text("a"*36+"\n")
        (self.root / "enabled").touch()
        self.shell("sh backup.sh export - > copy")
        copy = json.loads((self.root / "copy").read_text())
        self.assertEqual(copy["version"], 3)
        for _ in range(2):
            self.shell("rm -f *.json *.txt enabled import-seed fetched; sh backup.sh restore copy; test -f enabled; test -f fetched; sh backup.sh export - > next")
            after = json.loads((self.root / "next").read_text())
            self.assertEqual({**after, "created_at":None}, {**copy, "created_at":None})
        copy["subscription"]["userAgent"] = "bad\nheader"
        (self.root / "bad").write_text(json.dumps(copy))
        self.shell("if sh backup.sh restore bad; then exit 1; fi")
        self.assertEqual(json.loads((self.root / "subscription.json").read_text()), meta)
        copy.update(version=2, subscription={"name":"Old"}, settings={"enabled":False})
        (self.root / "old").write_text(json.dumps(copy))
        self.shell("sh backup.sh restore old; test ! -f enabled")
        self.assertNotIn("url", json.loads((self.root / "subscription.json").read_text()))
        (self.root / "profile.jq").write_text((SRC / "routing/profile.jq").read_text())
        self.shell("""
rm -f subscription.json manual-links.txt profile.json manual-json.json
: > links.txt
echo '{"mode":"default"}' > dns.json
sh backup.sh export - > empty
echo stale > config.json
sh backup.sh restore empty
test ! -e config.json
test ! -e enabled
test ! -s links.txt
""")
        self.assertEqual(json.loads((self.root / "dns.json").read_text()), {"mode":"default"})

    def test_interrupted_import(self):
        self.shell("""
mkdir .restore-pending
echo previous > .restore-pending/config.json
echo before > .restore-pending/links.txt
touch .restore-pending/enabled .restore-pending/ready
echo current > config.json
echo new > subscription.json
smart_import_recover
smart_import_recover
test "$(cat config.json)" = previous
test "$(cat links.txt)" = before
test -f enabled
test ! -f subscription.json
test ! -d .restore-pending
test ! -d .restore-done
""")

    def test_expired_operation(self):
        # Simulated /proc contains a live process, a child and an unrelated PID.
        rt = (self.root / "runtime.sh").read_text().replace("/proc/","./proc/")
        (self.root / "runtime.sh").write_text(rt)
        self.shell("""
mkdir -p proc/123 xray-smart-web-job.lock xray-smart-core.lock
touch xray-smart-web-job.lock/owner.123 xray-smart-core.lock/owner.987
echo 'sh ./core.sh ' > proc/123/cmdline
smart_reap_jobs
test -d xray-smart-core.lock
echo other > proc/123/cmdline
smart_reap_jobs
test ! -d xray-smart-core.lock
test -d xray-smart-web-job.lock
rm -rf proc/123
smart_reap_jobs
test ! -d xray-smart-web-job.lock
""")

    def test_failed_release_check(self):
        script = (SRC / "web/status.sh").read_text().replace("/tmp/", "./").replace(
            "/etc/xray-smart", ".").replace("/usr/libexec/xray-smart", ".").replace("/usr/bin/xray","./missing")
        (self.root / "status").write_text(script)
        (self.root / "github-offer.json").write_text(json.dumps(dict(
            sequence=2, digest="a"*64, available=True)))
        self.shell("echo 1 > release-sequence; touch links.txt")
        self.assertTrue(json.loads(self.shell("sh status brief"))["github"]["available"])
        (self.root / "xray-smart-github.json").write_text('{"available":false,"message":"offline"}')
        status = json.loads(self.shell("sh status brief"))
        self.assertEqual(status["github"], dict(available=False,message="offline"))

    def test_reset_removes_personal_copy(self):
        code = (SRC / "service/actions.sh").read_text().replace("/tmp/", "./").replace(
            "/etc/xray-smart", ".").replace("/usr/libexec/xray-smart", ".").replace("/etc/init.d/xray-smart","./mock")
        (self.root / "actions").write_text(code)
        with (self.root / "runtime.sh").open("a") as out:
            out.write("\nsmart_storage_ready(){ :; }\nsmart_detach(){ :; }\nucode(){ echo '{}'; }\n")
        self.shell("""
mkdir backup
touch backup/before-manager-update.json backup/config.json subscription.json enabled
echo '{}' > default-routes.json
sh actions reset-settings
test ! -e backup/before-manager-update.json
test ! -e enabled
test ! -e subscription.json
test -f backup/config.json
""")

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

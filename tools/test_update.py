"""Exercise the manager update path with an isolated service and a busy health check."""
from pathlib import Path
import subprocess
import tempfile
import unittest

SOURCE = (Path(__file__).resolve().parents[1] / "install.sh").read_text()


class UpdateTest(unittest.TestCase):
    def test_daily_utc(self):
        src = Path(__file__).resolve().parents[1] / "src"
        cron = (src / "service/cron").read_text()
        self.assertIn("0,15,30,45 * * * * /bin/sh /usr/libexec/xray-smart/midnight.sh", cron)
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            script = (src / "updates/midnight.sh").read_text().replace("/tmp/", "./").replace(
                "/usr/libexec/xray-smart", ".").replace("/etc/xray-smart", ".")
            (root / "night").write_text('date(){ test "$1" = -u && echo "$STAMP"; }\n' + script)
            (root / "links.txt").write_text("test")
            for name in ["github-update.sh","core.sh","geo-update.sh"]:
                (root / name).write_text('echo "$0 $*" >> calls')
            for stamp in ("20261223-2345","20261224-0000","20261224-0000","20261224-0300","20261224-1200"):
                subprocess.run(["sh","night"],cwd=root,env={"STAMP":stamp,"TZ":"MSK-3"},check=True,capture_output=True)
            self.assertEqual((root / "calls").read_text().splitlines(),
                             ["./github-update.sh daily","./core.sh check","./geo-update.sh "])

    def test_manager_rollback(self):
        import hashlib
        import json
        module = Path(__file__).resolve().parents[1] / "src/updates/manager.sh"
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            code = module.read_text()
            for prefix in ["/tmp/", "/etc/xray-smart/", "/usr/libexec/xray-smart/"]:
                code = code.replace(prefix, tmp + "/")
            code = code.replace("ROOT=/etc/xray-smart", "ROOT=" + tmp)
            code = code.replace("SYSTEM=/usr/libexec/xray-smart", "SYSTEM=" + tmp)
            (root / "runner").write_text(code)
            (root / "runtime.sh").write_text("""
smart_storage_ready() { :; }
smart_ports() { echo 0; }
smart_get() {
    case "$*" in *update.json*) src=manifest;; *) src=candidate;; esac
    while [ "$1" != -o ]; do shift; done
    cp "$src" "$2"
}
""")
            def run(*args):
                return subprocess.run(["sh", "runner", *args], cwd=tmp,
                                      capture_output=True, text=True, timeout=5)

            (root / "release-sequence").write_text("2")
            payload = 'echo 3 > release-sequence\necho invalid > installer.sh\nexit 1\n'
            (root / "candidate").write_text(payload)
            sha = hashlib.sha256(payload.encode()).hexdigest()
            for sequence in [1, 3]:
                (root / "manifest").write_text(json.dumps(dict(
                    schema=1, version="test", sequence=sequence, sha256=sha)))
                check = run("manual")
                self.assertEqual(check.returncode, int(sequence == 1), check.stderr)
                self.assertEqual((root / "github-offer.json").exists(), sequence == 3)
            (root / "xray-smart-web-job.lock").mkdir()
            (root / "installer.sh").write_text('cp "$0" installer.sh\n')
            result = run("install", sha)
            self.assertEqual(result.returncode, 1)
            self.assertIn("Возвращён прежний", result.stdout)
            self.assertEqual((root / "release-sequence").read_text().strip(), "2")
            self.assertFalse((root / "xray-smart-manager-update.lock").exists())

    def simulate(self, changed=False, enabled=True):
        code = SOURCE[SOURCE.index("service_signature() {"):SOURCE.index("\nuninstall() {")]
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for name in ("installed", "separate-config", "links.txt", "config.json",
                         "log-watch.sh", "interception"):
                (root / name).touch()
            (root / "links.txt").write_text("test-node")
            if enabled:
                (root / "enabled").touch()
            (root / "xray-smart-health.lock").mkdir()
            (root / "runtime.sh").write_text("""
smart_running() { return 0; }
smart_wait() { return 0; }
smart_detach() { rm -f interception; }
""")
            (root / "service").write_text("""#!/bin/sh
echo "$1 ${XS_RELOAD:-0}" >> calls
""")
            (root / "service").chmod(0o700)
            code = code.replace("/etc/init.d/xray-smart", "./service").replace("/tmp/", "./")
            stub = """
set -eu
ROOT=.
SYSTEM=.
CONF=./config.json
XRAY_SMART_UPDATER=1
XRAY_SNAPSHOT_DONE=1
XRAY_SMART_ROLLBACK=0
id() { echo 0; }
fail() { exit 1; }
migrate_service() { exit 2; }
check_nodes() { test -d xray-smart-health.lock || exit 3; echo busy >> calls; return 75; }
render() { test "$3" = staged; }
"""
            if changed:
                stub += 'render() { test "$3" = staged; echo changed > "$CONF"; }\n'
            for fn in ("remove_old_agent progress pkg_setup clear_previous_agent_default "
                       "install_components install_manager ensure_assets ensure_links install_web "
                       "install_service install_fw install_cron finish_migration").split():
                stub += fn + "() { :; }\n"
            (root / "update").write_text(stub + code + "\nrepair_components\n")
            result = subprocess.run(["sh", "update"], cwd=tmp, capture_output=True, text=True, timeout=5)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertTrue((root / "interception").exists())
            self.assertTrue((root / "xray-smart-health.lock").is_dir())
            self.assertFalse((root / "degraded").exists())
            calls = root / "calls"
            return calls.read_text().splitlines() if calls.exists() else []

    def test_running_unchanged(self):
        self.assertEqual(self.simulate(), ["enable 0"])

    def test_busy_after_config_change(self):
        self.assertEqual(self.simulate(changed=True), ["enable 0", "restart 1", "busy"])

    def test_disabled_stays_disabled(self):
        self.assertEqual(self.simulate(enabled=False), [])


if __name__ == "__main__":
    unittest.main()

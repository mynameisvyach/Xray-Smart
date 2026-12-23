"""Exercise the manager update path with an isolated service and a busy health check."""
from pathlib import Path
import subprocess
import tempfile
import unittest

SOURCE = (Path(__file__).resolve().parents[1] / "install.sh").read_text()


class UpdateTest(unittest.TestCase):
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

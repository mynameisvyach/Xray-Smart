"""Refresh the public update manifest after editing src/."""
from pathlib import Path
import hashlib
import json
import re
import subprocess
import sys

root = Path(__file__).resolve().parents[1]
script = root / 'install.sh'
subprocess.run([sys.executable, str(root / 'tools/build.py')], check=True)
subprocess.run(['node', '--check', str(root / 'src/web/status.js')], check=True)
subprocess.run([sys.executable, str(root / 'tools/test_runtime.py')], check=True)
subprocess.run(['node', str(root / 'tools/test_dashboard.js')], check=True)
subprocess.run([sys.executable, str(root / 'tools/test_profile.py')], check=True)
subprocess.run([sys.executable, str(root / 'tools/test_update.py')], check=True)
data = script.read_bytes()
if len(data) > 1048576 or b'\r' in data:
    raise SystemExit('Installer must be <= 1 MiB and use LF')
source = data.decode()
# Check public inputs without echoing any matched value.
patterns = (
    r'(?i)\b(?:vless|trojan|ss|vmess|hysteria2|happ)://[a-z0-9_%+-]{6,}',
    r'(?i)\b[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}\b',
    r'-----BEGIN [A-Z ]*PRIVATE KEY-----',
    r'\b(?:gh[pousr]_|github_pat_)[a-zA-Z0-9_]{16,}',
    r'(?i)https?://[^\s"\x27]+(?:[?&](?:token|auth|key|secret)=|/sub(?:scription)?/)[^\s"\x27]{6,}',
    r'(?i)"(?:publicKey|privateKey|shortId|password|token)"\s*:\s*"[a-z0-9_-]{6,}"',
)
loader = root / 'get.sh'
subprocess.run(['sh', '-n', str(loader)], check=True)
if hashlib.sha256(loader.read_bytes()).hexdigest() not in (root / 'README.md').read_text():
    raise SystemExit('Refresh the get.sh checksum in README.md')
for path in ('install.sh', 'get.sh', 'README.md', 'LICENSE', '.gitignore', 'tools/release.py', 'tools/build.py', 'tools/test_dashboard.js', 'tools/test_runtime.py', 'tools/test_profile.py', 'tools/test_update.py'):
    content = (root / path).read_text()
    if any(re.search(expr, content) for expr in patterns):
        raise SystemExit(f'Possible embedded credential in {path}. Review before publishing.')
version = re.search(r"var UI_VERSION='([A-Za-z0-9.-]{1,40})';", source)[1]
if f"""'{version}' > "$ROOT/version" """.strip() not in source:
    raise SystemExit('Manager and LuCI versions differ')
sequence = int(re.search(r'echo (\d+) > "\$ROOT/release-sequence"', source)[1])
target = root / 'update.json'
old = json.loads(target.read_text()) if target.exists() else {}
sha = hashlib.sha256(data).hexdigest()
if not 0 < sequence <= 2147483647:
    raise SystemExit('Invalid sequence')
if old and sha != old['sha256'] and (sequence <= old['sequence'] or version == old['version']):
    raise SystemExit('Bump both the sequence and version before publishing')
target.write_text(json.dumps(dict(schema=1, version=version, sequence=sequence, sha256=sha), indent=2)+'\n')
print(version, sequence, sha)

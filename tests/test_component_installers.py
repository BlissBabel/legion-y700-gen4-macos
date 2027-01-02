# SPDX-License-Identifier: BSD-2-Clause-Patent
import hashlib
from pathlib import Path
import shutil
import subprocess
import sys
import tarfile
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
QUARANTINE = "com.apple.quarantine"


def quarantine(*paths):
    for path in paths:
        subprocess.run(["/usr/bin/xattr", "-w", QUARANTINE, "0083;12345678;Test;123", path], check=True)


def attributes(path):
    return subprocess.check_output(["/usr/bin/xattr", "-rs", path], text=True)


@unittest.skipUnless(sys.platform == "darwin", "requires macOS xattrs and signed executables")
class ComponentInstallerTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)

    def test_runtime_quarantine(self):
        script = ROOT / "scripts/elden-install-runtime.sh"
        prefix = self.root / "install dir"
        archive = self.root / "runtime.tar.gz"
        digest = self.root / "runtime.sha256"
        tree = self.root / "python"
        (tree / "bin").mkdir(parents=True)
        executable = tree / "bin/python3.14"
        executable.write_text(
            '#!/bin/bash\n'
            '[[ "$1" = -IB && "$2" = -c ]] || exit 1\n'
            '[[ "$(/usr/bin/xattr -rs "$(dirname "$0")/..")" != *com.apple.quarantine* ]]\n'
        )
        executable.chmod(0o755)
        (tree / "bin/python3").symlink_to("python3.14")
        with tarfile.open(archive, "w:gz") as tar:
            tar.add(tree, "python")
        checksum = hashlib.sha256(archive.read_bytes()).hexdigest() + "  runtime.tar.gz\n"
        digest.write_text(checksum)
        quarantine(archive)
        cmd = ["/bin/bash", script, self.root, prefix]
        subprocess.run(cmd, check=True)
        installed = prefix / "python"
        binary = installed / "bin/python3.14"
        self.assertNotIn(QUARANTINE, attributes(installed))
        self.assertIn(QUARANTINE, attributes(archive))
        inode = binary.stat().st_ino
        subprocess.run(["/usr/bin/xattr", "-w", "org.elden.test", "ok", binary], check=True)
        quarantine(binary, installed)
        digest.write_text("0" * 64 + "  runtime.tar.gz\n")
        self.assertNotEqual(subprocess.run(cmd, capture_output=True).returncode, 0)
        self.assertIn(QUARANTINE, attributes(binary))
        digest.write_text(checksum)
        subprocess.run(cmd, check=True)
        self.assertEqual(inode, binary.stat().st_ino)
        self.assertNotIn(QUARANTINE, attributes(installed))
        self.assertIn("org.elden.test", attributes(binary))

        outside = self.root / "unrelated"
        outside.touch()
        quarantine(outside, binary)
        (installed / "extra").symlink_to(outside)
        subprocess.run(cmd, check=True)
        self.assertIn(QUARANTINE, attributes(outside))
        self.assertNotIn(QUARANTINE, attributes(installed))
        self.assertFalse((installed / "extra").is_symlink())

        entry = installed / "bin/python3"
        entry.unlink()
        entry.symlink_to("/usr/bin/true")
        subprocess.run(cmd, check=True)
        self.assertEqual(entry.resolve(), binary.resolve())

    def test_powerkey_registration(self):
        source = ROOT / "tools/EldenPowerKeySleep"
        label = "org.elden.powerkey-sleep"
        install_dir = self.root / "install dir"
        binary = install_dir / "libexec/elden-powerkey-sleep"
        plist = install_dir / f"LaunchDaemons/{label}.plist"
        marker = install_dir / f"Receipts/{label}.no-autostart"
        plist.parent.mkdir(parents=True)
        marker.parent.mkdir()
        src_bin = self.root / binary.name
        src_plist = self.root / plist.name
        shutil.copyfile("/usr/bin/true", src_bin)
        src_bin.chmod(0o755)
        src_plist.write_text((source / plist.name).read_text().replace("/usr/local/libexec/elden-powerkey-sleep", str(binary)))
        quarantine(src_bin, src_plist)
        # Keep all writes in the fixture, including the simulated service registry.
        script = self.root / "install_powerkey_sleep.sh"
        text = (source / script.name).read_text()
        text = text.replace("/usr/local/libexec/elden-powerkey-sleep", str(binary))
        text = text.replace("/Library/LaunchDaemons/org.elden.powerkey-sleep.plist", str(plist))
        text = text.replace("/Library/Application Support/org.elden.Toolbox/Receipts", str(marker.parent))
        stubs = r'''
id() { echo 0; }
chown() { :; }
sleep() { :; }
install() {
  if [ "$1" = -d ]; then mkdir -p "$4"; else cp "$7" "$8"; fi
}
launchctl() {
  case "$1" in
    print-disabled) cat "$DIR/disabled" ;;
    print) cat "$DIR/job" ;;
    bootout) echo "$1" >> "$DIR/actions"; rm "$DIR/job" ;;
    bootstrap|kickstart)
      echo "$1" >> "$DIR/actions"
      if /usr/bin/xattr -rs "$BIN_DST" "$PLIST_DST" | grep -q com.apple.quarantine; then return 5; fi
      echo "program = $BIN_DST" > "$DIR/job"
      echo "state = $SCENARIO" >> "$DIR/job"
      echo "state = running" >> "$DIR/job" ;;
    *) exit 99 ;;
  esac
}
'''
        script.write_text(text.replace("set -euo pipefail", "set -euo pipefail\nSCENARIO=$1\n" + stubs))
        actions = self.root / "actions"
        disabled = self.root / "disabled"
        disabled.touch()

        def run(scenario="running", success=True):
            actions.write_text("")
            result = subprocess.run(["/bin/bash", script, scenario], capture_output=True, text=True)
            self.assertEqual(result.returncode == 0, success, result.stdout + result.stderr)
            return actions.read_text().splitlines()

        marker.touch()
        self.assertEqual(run(), [])
        self.assertFalse(plist.exists())
        marker.unlink()
        self.assertEqual(run(), ["bootstrap"])
        self.assertIn(QUARANTINE, attributes(src_plist))
        self.assertIn(QUARANTINE, attributes(src_bin))
        inode = plist.stat().st_ino
        quarantine(binary, plist)
        (self.root / "job").unlink()
        self.assertEqual(run(), ["bootstrap"])
        self.assertEqual(run(), ["kickstart"])
        plist.write_text("outdated")
        self.assertEqual(run(), ["bootout", "bootstrap"])
        self.assertEqual(plist.stat().st_ino, inode)
        self.assertEqual(plist.read_bytes(), src_plist.read_bytes())
        self.assertEqual(run("waiting", success=False), ["kickstart"])
        quarantine(binary, plist)
        disabled.write_text(f'"{label}" => disabled\n')
        self.assertEqual(run(), [])
        self.assertNotIn(QUARANTINE, attributes(install_dir))
        original = src_plist.read_bytes()
        subprocess.run(["plutil", "-insert", "Program", "-string", "/usr/bin/true", src_plist], check=True)
        self.assertEqual(run(success=False), [])
        src_plist.write_bytes(original)
        src_bin.write_text("unsigned")
        self.assertEqual(run(success=False), [])
        self.assertEqual(binary.read_bytes(), Path("/usr/bin/true").read_bytes())

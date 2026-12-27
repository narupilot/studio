"""Run the complete Swift Testing suite after compilation. Keep a useful
diagnostic if a hosted macOS test runner hangs before SwiftPM flushes stdout.
"""
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile


def sample_tests(root):
    """Only inspect this command's test descendants on an ephemeral CI runner."""
    output = subprocess.check_output(["ps", "-axo", "pid=,ppid=,comm="], text=True, timeout=5)
    children = {}
    for row in output.splitlines():
        fields = row.split(maxsplit=2)
        if len(fields) == 3:
            pid, parent, path = fields
            children.setdefault(int(parent), []).append((int(pid), Path(path).name))
    pending = [root]
    while pending:
        for pid, name in children.get(pending.pop(), []):
            pending.append(pid)
            if not name.startswith(("swiftpm-testing", "NaruStudioPackageTests")):
                continue
            with tempfile.TemporaryDirectory() as folder:
                sample = Path(folder) / "test.sample"
                subprocess.run(["/usr/bin/sample", str(pid), "2", "10", "-file", str(sample)],
                               timeout=15, check=True)
                report = sample.read_text(errors="replace")
                stacks = report.partition("Call graph:")[2].partition("Binary Images:")[0]
                print(stacks[:64000], flush=True)


if __name__ == "__main__":
    command = ["swift", "test", "--skip-build", "--disable-xctest", "--enable-swift-testing", "--no-parallel"]
    with subprocess.Popen(command, start_new_session=True) as child:
        try:
            sys.exit(child.wait(timeout=120))
        except subprocess.TimeoutExpired:
            print("::error::Swift Testing did not exit within two minutes.", flush=True)
            try:
                if os.environ.get("RUNNER_ENVIRONMENT") == "github-hosted":
                    sample_tests(child.pid)
            finally:
                if child.poll() is None:
                    os.killpg(child.pid, signal.SIGTERM)
                    try:
                        child.wait(timeout=8)
                    except subprocess.TimeoutExpired:
                        os.killpg(child.pid, signal.SIGKILL)
            sys.exit(124)

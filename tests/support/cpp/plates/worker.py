"""Draws jobs one after another inside a held sandbox. Reads `<bytes>\\n<tar.xz>` frames and answers in JSON lines, each sheet as soon as it exists."""

import base64
import io
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tarfile

JOB = Path.home() / ".local/share/plates/job"
SHEETS = (".png", ".npz")


def said(**answer: object) -> None:
    print(json.dumps(answer), flush=True)


def delivered(name: str) -> None:
    for made in (JOB / f"{name}{kind}" for kind in SHEETS):
        if made.exists():
            said(file=made.name, data=base64.b64encode(made.read_bytes()).decode())
            made.unlink()


def streamed(command: list[str]) -> int:
    process = subprocess.Popen(command, cwd=JOB, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors="replace")
    for line in process.stdout:
        said(log=line.rstrip())
        if line.startswith("DRAWN "):
            delivered(line.split()[1])
    return process.wait()


def drawn(packed: bytes) -> int:
    shutil.rmtree(JOB, ignore_errors=True)
    JOB.mkdir(parents=True)
    with tarfile.open(fileobj=io.BytesIO(packed)) as held:
        held.extractall(JOB, filter="data")
    tools = JOB / "tests/support/cpp/plates"
    folders = json.loads((JOB / "folders.json").read_text())
    return streamed(["bash", str(tools / "build.sh"), *folders]) or streamed([sys.executable, str(tools / "plates.py"), str(JOB / "jobs.json")])


said(ready=os.environ["BOATPARTY_MEMBER"])
while size := sys.stdin.buffer.readline():
    try:
        status = drawn(sys.stdin.buffer.read(int(size)))
    except Exception as error:  # noqa: BLE001
        said(log=f"{type(error).__name__}: {error}")
        status = 1
    said(done=status)

"""Lays out the reference crops each subject compares with, or names the ones this machine lacks."""

import json
import os
from pathlib import Path
import shutil
import sys

JOB = Path(sys.argv[1])
KEPT = Path.home() / ".local/share/plates/crops"

subjects = json.loads((JOB / "jobs.json").read_text())
lacking = sorted({crop for subject in subjects for crop in subject["crops"].values() if not (KEPT / crop).is_dir()})
if lacking:
    print("LACKS", *lacking, flush=True)
    raise SystemExit(3)
for subject in subjects:
    folder = JOB / f"{subject['name']}-reference"
    for view, crop in subject["crops"].items():
        shutil.copytree(KEPT / crop, folder if view == "photograph" else folder / view, copy_function=os.link, dirs_exist_ok=True)

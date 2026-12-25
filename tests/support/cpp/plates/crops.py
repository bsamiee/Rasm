"""Keeps the reference crops of a job for later jobs and lays out the ones each subject compares with."""

import json
import os
from pathlib import Path
import shutil
import sys

JOB = Path(sys.argv[1])
KEPT = Path.home() / ".local/share/plates/crops"

KEPT.mkdir(parents=True, exist_ok=True)
for crop in (JOB / "crops").iterdir():
    if not (KEPT / crop.name).exists():
        shutil.move(crop, KEPT / crop.name)
subjects = json.loads((JOB / "jobs.json").read_text())
lacking = sorted({crop for subject in subjects for crop in subject["crops"].values() if not (KEPT / crop).exists()})
if lacking:
    raise SystemExit(print("LACKS", *lacking, flush=True) or 3)
for subject in subjects:
    for view, crop in subject["crops"].items():
        folder = JOB / f"{subject['name']}-reference"
        shutil.copytree(KEPT / crop, folder if view == "photograph" else folder / view, copy_function=os.link, dirs_exist_ok=True)
print("RECEIVED", flush=True)

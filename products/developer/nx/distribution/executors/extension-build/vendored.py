# /// script
# requires-python = ">=3.15"
# dependencies = ["vendorize"]
#
# [tool.uv]
# prerelease = "allow"
# ///
"""Unpacks wheels into a staged extension and rewrites absolute imports of their packages to relative ones."""

from pathlib import Path
import re
import sys
import zipfile

from vendorize.import_rewrite import rewrite_imports_in_module

# --- [COMPOSITION] ----------------------------------------------------------------------

stage, *wheels = map(Path, sys.argv[1:])
names = {path.name.partition(".")[0] for wheel in wheels for path in zipfile.Path(wheel).iterdir() if path.suffix not in {".dist-info", ".data"}}
for wheel in wheels:
    with zipfile.ZipFile(wheel) as archive:
        archive.extractall(stage, [name for name in archive.namelist() if re.split(r"[/.]", name, maxsplit=1)[0] in names])
for module in stage.rglob("*.py"):
    module.write_text(rewrite_imports_in_module(module.read_text(encoding="utf-8", newline=""), names, len(module.parent.relative_to(stage).parts)), encoding="utf-8", newline="")

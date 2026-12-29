"""Listing of the material shaders, and the library built from them."""

import os
from pathlib import Path
import subprocess
import sys

# --- [VALUES] ---------------------------------------------------------------------------

_ROOT = next(folder for folder in Path(__file__).resolve().parents if (folder / "nx.json").exists())

# --- [OPERATIONS] -----------------------------------------------------------------------


def material_listing(target: Path, package: str, /, *dependencies: str) -> Path:
    """Lists packages or headers under `libs/cpp` from their declarations, with no shader compiled."""
    include = _ROOT / "libs/cpp"
    environment = {name: value for name, value in os.environ.items() if name not in {"LD_LIBRARY_PATH", "DYLD_FALLBACK_LIBRARY_PATH"}}
    subprocess.run((include / "data/parameters/listing/listing.sh", target, include, package, *dependencies), check=True, env=environment)
    return target


def material_library() -> Path | None:
    """Finds the material library built last, that of the GPU on a Mac and of the processor elsewhere, as the path its files share."""
    project = "rasm-materials"
    name = project if sys.platform == "darwin" else f"{project}-processor"
    built = max(_ROOT.glob(f".artifacts/cmake/*/{project}/{name}.json"), key=lambda path: path.stat().st_mtime_ns, default=None)
    return None if built is None else built.with_suffix("")


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["material_library", "material_listing"]

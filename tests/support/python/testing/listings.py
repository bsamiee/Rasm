"""Listing of the material shaders, and the library built from them."""

from pathlib import Path
import subprocess
import sys

# --- [VALUES] ---------------------------------------------------------------------------

_ROOT = next(folder for folder in Path(__file__).resolve().parents if (folder / "nx.json").exists())

# --- [OPERATIONS] -----------------------------------------------------------------------


def material_listing(target: Path, /, *packages: str) -> Path:
    """Lists packages or headers under `libs/cpp` from their declarations, with no shader compiled."""
    include = _ROOT / "libs/cpp"
    enter = ("env", "-u", "LD_LIBRARY_PATH", "flakenv", "exec", "--dev-shell", "default", "--")
    subprocess.run((*enter, include / "graphics/shading/listing/listing.sh", target, include, *packages), check=True)
    return target


def material_library() -> Path | None:
    """Finds the material library built last, that of the GPU on a Mac and of the processor elsewhere, as the path its files share."""
    listing = "rasm-materials.json" if sys.platform == "darwin" else "rasm-materials-processor.json"
    built = max(_ROOT.glob(f".artifacts/cmake/*/rasm-materials/{listing}"), key=lambda path: path.stat().st_mtime, default=None)
    return None if built is None else built.with_suffix("")


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["material_library", "material_listing"]

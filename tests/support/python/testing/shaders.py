"""Listings and native libraries of the material shaders this workspace holds."""

from pathlib import Path
import subprocess

# --- [OPERATIONS] -----------------------------------------------------------------------

_ROOT = next(folder for folder in Path(__file__).resolve().parents if (folder / "nx.json").exists())


def material_listing(target: Path, /) -> Path:
    """Lists every material stage and property from its declarations, with no shader compiled."""
    folder = _ROOT / "libs/cpp/graphics/materials"
    subprocess.run(
        (
            "env",
            "-u",
            "LD_LIBRARY_PATH",
            "flakenv",
            "exec",
            "--dev-shell",
            "default",
            "--",
            folder / "listing.sh",
            target,
            _ROOT / "libs/cpp",
            folder / "materials.h",
            folder / "preview.h",
            folder / "composition.metal",
            *sorted(folder.glob("*/*.metal")),
        ),
        check=True,
    )
    return target


def material_library() -> tuple[Path, Path] | None:
    """Finds the native library built last and the shaders beside it."""
    built = max(_ROOT.glob(".artifacts/cmake/*/rasm-material-shaders/*.metallib"), key=lambda path: path.stat().st_mtime, default=None)
    return None if built is None else (built.with_name(f"lib{built.stem}.dylib"), built)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["material_library", "material_listing"]

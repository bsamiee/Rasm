"""Listings and native libraries of the material shaders this workspace holds."""

from pathlib import Path
import re
import subprocess

# --- [VALUES] ---------------------------------------------------------------------------

_ROOT = next(folder for folder in Path(__file__).resolve().parents if (folder / "nx.json").exists())

# --- [OPERATIONS] -----------------------------------------------------------------------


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
            *(unit for unit in sorted(folder.rglob("*.metal")) if re.search(r"^MATERIAL_(FIELD_STAGE|STAGE|JOIN)\(", unit.read_text(encoding="utf-8"), re.MULTILINE)),
        ),
        check=True,
    )
    return target


def material_library() -> tuple[Path, Path] | None:
    """Finds the native library built last and the shaders beside it."""
    built = max(_ROOT.glob(".artifacts/cmake/*/rasm-materials/*.metallib"), key=lambda path: path.stat().st_mtime, default=None)
    return None if built is None else (built.with_name(f"lib{built.stem}.dylib"), built)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["material_library", "material_listing"]

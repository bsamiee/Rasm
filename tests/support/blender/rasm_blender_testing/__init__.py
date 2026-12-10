"""In-Blender pytest runner, archive integrity verifier, host lifecycle fixtures, and EXR pixel matcher."""

from rasm_blender_testing.archive import ArchiveManifest, file_sha256, InstalledOrigins, read_manifest, verify_archive_members, verify_installed_archive
from rasm_blender_testing.pixels import assert_pixels_close, pixel_at, read_exr
from rasm_blender_testing.runner import BlenderProfile, GpuBackend, main, run_blender_pytest, RunMode, SessionOptions, SessionResult, SessionVerdict

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "ArchiveManifest",
    "BlenderProfile",
    "GpuBackend",
    "InstalledOrigins",
    "RunMode",
    "SessionOptions",
    "SessionResult",
    "SessionVerdict",
    "assert_pixels_close",
    "file_sha256",
    "main",
    "pixel_at",
    "read_exr",
    "read_manifest",
    "run_blender_pytest",
    "verify_archive_members",
    "verify_installed_archive",
]

"""Pure archive manifest reading and installed-extension SHA-256 integrity verification."""

from functools import partial
import hashlib
from importlib import import_module
from pathlib import Path
import sys
from types import ModuleType
from zipfile import BadZipFile, ZipExtFile, ZipFile

from expression import Error, Ok
from expression.extra.result import catch
import msgspec

from rasm_records import Fault, Outcome, Reason

# --- [MODELS] ---------------------------------------------------------------------------


class ArchiveManifest(msgspec.Struct, frozen=True, kw_only=True):
    """Minimal manifest fields read from a packed Blender extension archive."""

    id: str
    version: str
    name: str = ""


class InstalledOrigins(msgspec.Struct, frozen=True, kw_only=True):
    """Verified Blender host metadata and installed extension file origins."""

    blender_version: str
    blender_build_hash: str
    blender_binary: str
    archive: str
    archive_sha256: str
    extension_origin: str
    library_origin: str | None = None
    verified_members: int


# --- [OPERATIONS] -----------------------------------------------------------------------


def file_sha256(path: Path, /) -> str:
    """Computes the hex SHA-256 digest of a file on disk."""
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def read_manifest(archive: Path, /) -> Outcome[ArchiveManifest]:
    """Reads and decodes `blender_manifest.toml` from a packed extension archive."""
    try:
        with ZipFile(archive) as packed:
            manifest = msgspec.toml.decode(packed.read("blender_manifest.toml"), type=ArchiveManifest)
    except (OSError, KeyError, BadZipFile, msgspec.DecodeError) as error:
        return Error(Fault.of(Reason.UNREADABLE, archive, error))
    return Ok(manifest)


def archive_has_member(archive: Path, member: str, /) -> bool:
    """Returns whether `member` exists as a file entry inside `archive`."""
    with ZipFile(archive) as packed:
        return member in packed.namelist()


def verify_archive_members(archive: Path, installed: Path, /) -> Outcome[tuple[int, frozenset[str]]]:
    """Verifies every non-directory member in `archive` exists under `installed` with an identical SHA-256 digest.

    Returns:
        Count of verified members and their normalized archive names, or a fault on the first missing, escaping, or mismatched file.
    """
    root = installed.resolve()
    try:
        with ZipFile(archive) as packed:
            members = tuple(member for member in packed.infolist() if not member.is_dir())
            for member in members:
                target = (root / member.filename).resolve()
                if not target.is_relative_to(root):
                    return Error(Fault.of(Reason.OUTSIDE, target, member.filename, member=root))
                if not target.is_file():
                    return Error(Fault.of(Reason.ABSENT, root, member=member.filename))
                with packed.open(member) as stream:
                    if not isinstance(stream, ZipExtFile):
                        return Error(Fault.of(Reason.UNREADABLE, archive, member.filename))
                    expected = hashlib.file_digest(stream, "sha256").hexdigest()
                actual = file_sha256(target)
                if actual != expected:
                    return Error(Fault.of(Reason.INVALID, target, f"sha256 {actual} != {expected}"))
    except (OSError, BadZipFile) as error:
        return Error(Fault.of(Reason.UNREADABLE, archive, error))
    return Ok((len(members), frozenset(member.filename for member in members)))


def _module_origin(module: ModuleType, /) -> Outcome[Path]:
    match module.__file__:
        case str(location):
            return Ok(Path(location).resolve())
        case None:
            return Error(Fault.of(Reason.ABSENT, module.__name__, member="__file__"))


def verify_installed_archive(
    archive: Path,
    installed: Path,
    package: str,
    /,
    *,
    blender_version: str,
    blender_build_hash: str,
    blender_binary: str,
) -> Outcome[InstalledOrigins]:
    """Verifies that `package` is enabled from `installed`, matches `archive` byte-for-byte, and loads any vendored `rasm_extension` from `installed`."""
    root = installed.resolve()
    addon = sys.modules.get(package)
    if addon is None:
        return Error(Fault.of(Reason.ABSENT, "sys.modules", member=package))
    if vars(addon).get("__addon_enabled__") is not True:
        return Error(Fault.of(Reason.UNMET, package, member="__addon_enabled__"))

    def checked_origin(origin: Path) -> Outcome[Path]:
        expected = root / "__init__.py"
        return Ok(origin) if origin == expected else Error(Fault.of(Reason.OUTSIDE, package, origin, member=expected))

    def checked_members(origin: Path, verified: tuple[int, frozenset[str]]) -> Outcome[InstalledOrigins]:
        count, names = verified
        origin_rel = origin.relative_to(root).as_posix()
        if origin_rel not in names:
            return Error(Fault.of(Reason.ABSENT, archive, member=origin_rel))
        library_origin: str | None = None
        if "rasm_extension/__init__.py" in names:
            library_result = catch(import_module, exception=ImportError)(f"{package}.rasm_extension").map_error(partial(Fault.of, Reason.UNREADABLE, f"{package}.rasm_extension")).bind(_module_origin)
            match library_result:
                case Error(faults):
                    return Error(faults)
                case Ok(lib_path):
                    expected_lib = root / "rasm_extension" / "__init__.py"
                    if lib_path != expected_lib:
                        return Error(Fault.of(Reason.OUTSIDE, f"{package}.rasm_extension", lib_path, member=expected_lib))
                    library_origin = str(lib_path)
        return Ok(
            InstalledOrigins(
                blender_version=blender_version,
                blender_build_hash=blender_build_hash,
                blender_binary=blender_binary,
                archive=archive.name,
                archive_sha256=file_sha256(archive),
                extension_origin=str(origin),
                library_origin=library_origin,
                verified_members=count,
            )
        )

    return _module_origin(addon).bind(checked_origin).bind(lambda origin: verify_archive_members(archive, root).bind(lambda verified: checked_members(origin, verified)))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ArchiveManifest", "InstalledOrigins", "archive_has_member", "file_sha256", "read_manifest", "verify_archive_members", "verify_installed_archive"]

"""Read Blender extension archives and verify installed files and loaded origins."""

from collections import Counter
from collections.abc import Callable, Mapping
import hashlib
from io import BufferedReader
from itertools import chain
from lzma import LZMAError
from ntpath import splitdrive
from pathlib import Path
from stat import S_ISREG
import sys
from types import ModuleType
from zipfile import BadZipFile, ZipExtFile, ZipFile, ZipInfo
import zlib

from expression import Error, Ok
import msgspec

from rasm.records.faults import Fault, Faults, Outcome, Reason

# --- [VALUES] ---------------------------------------------------------------------------

_MANIFEST = "blender_manifest.toml"
_ENTRY_POINT = "__init__.py"
_ZIP_READ_ERRORS = (BadZipFile, EOFError, LZMAError, OSError, RuntimeError, ValueError, zlib.error)

# --- [TYPES] ----------------------------------------------------------------------------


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
    library_origins: Mapping[str, str]
    verified_members: int


# --- [OPERATIONS] -----------------------------------------------------------------------


def _selected_members(packed: ZipFile, archive: Path, /) -> Outcome[dict[str, ZipInfo]]:
    members = packed.infolist()
    prefixes = (
        ("",)
        if any(member.filename == _MANIFEST for member in members)
        else tuple(dict.fromkeys(name.removesuffix(_MANIFEST) for member in members if not (name := member.filename).startswith(".") and name.endswith(f"/{_MANIFEST}")))
    )
    match prefixes:
        case ():
            prefix = ""
        case (prefix,):
            pass
        case _:
            return Error(Fault.of(Reason.INVALID, archive, f"Multiple extension manifests in {', '.join(map(repr, prefixes))}"))

    selected = tuple((member.filename.removeprefix(prefix), member) for member in members if member.filename.startswith(prefix) and (not prefix or member.filename != prefix))
    invalid = next(
        (
            member
            for name, member in selected
            if "\0" in member.orig_filename
            or "\\" in member.orig_filename
            or splitdrive(member.filename)[0]
            or (prefix and splitdrive(name)[0])
            or any(part in {"", ".", ".."} for part in member.filename.removesuffix("/").split("/"))
        ),
        None,
    )
    entries = tuple((name, member) for name, member in selected if not member.is_dir())
    files = dict(entries)
    match invalid, len(files) == len(entries), _MANIFEST in files:
        case ZipInfo(orig_filename=name), _, _:
            return Error(Fault.of(Reason.OUTSIDE, archive, repr(name), member="relative ZIP member paths"))
        case None, False, _:
            counts = Counter(name for name, _ in entries)
            duplicates = (repr(name) for name, count in counts.items() if count > 1)
            return Error(Fault.of(Reason.INVALID, archive, f"Duplicate ZIP members {', '.join(duplicates)}"))
        case None, True, False:
            return Error(Fault.of(Reason.UNREADABLE, archive, f"Missing {_MANIFEST}"))
        case None, True, True:
            return Ok(files)


def _with_archive[T](archive: Path, inspect: Callable[[ZipFile, BufferedReader, dict[str, ZipInfo]], Outcome[T]], /) -> Outcome[T]:
    try:
        with archive.open("rb") as stream, ZipFile(stream) as packed:
            return _selected_members(packed, archive).bind(lambda files: inspect(packed, stream, files))
    except _ZIP_READ_ERRORS as error:
        return Error(Fault.of(Reason.UNREADABLE, archive, error))


def _manifest(packed: ZipFile, archive: Path, member: ZipInfo, /) -> Outcome[ArchiveManifest]:
    try:
        manifest = msgspec.toml.decode(packed.read(member), type=ArchiveManifest)
    except (msgspec.DecodeError, *_ZIP_READ_ERRORS) as error:
        return Error(Fault.of(Reason.UNREADABLE, f"{archive} member {member.filename!r}", error))
    match manifest.id:
        case name if name.isidentifier() and "__" not in name and not name.startswith("_") and not name.endswith("_"):
            return Ok(manifest)
        case name:
            return Error(Fault.of(Reason.INVALID, f"{archive} member {member.filename!r}", f"Invalid Blender extension ID {name!r}"))


def read_manifest(archive: Path, /) -> Outcome[ArchiveManifest]:
    """Read the manifest from the root Blender would install."""
    return _with_archive(archive, lambda packed, _, files: _manifest(packed, archive, files[_MANIFEST]))


def _member_fault(packed: ZipFile, archive: Path, root: Path, name: str, member: ZipInfo, /) -> Faults | None:
    target = root / name
    try:
        match target.resolve():
            case resolved if not resolved.is_relative_to(root):
                return Fault.of(Reason.OUTSIDE, target, resolved, member=root)
            case resolved if not S_ISREG(resolved.stat().st_mode):
                return Fault.of(Reason.INVALID, target, "Expected a regular file")
            case resolved:
                with resolved.open("rb") as stream:
                    actual = hashlib.file_digest(stream, hashlib.sha256).hexdigest()
    except (FileNotFoundError, NotADirectoryError):
        return Fault.of(Reason.ABSENT, root, member=name)
    except (OSError, ValueError) as error:
        return Fault.of(Reason.UNREADABLE, target, error)

    try:
        with packed.open(member) as stream:
            assert isinstance(stream, ZipExtFile)
            expected = hashlib.file_digest(stream, hashlib.sha256).hexdigest()
    except _ZIP_READ_ERRORS as error:
        return Fault.of(Reason.UNREADABLE, f"{archive} member {member.filename!r}", error)
    return None if actual == expected else Fault.of(Reason.INVALID, target, f"SHA-256 {actual} differs from archive SHA-256 {expected}")


def _verify_members(packed: ZipFile, archive: Path, root: Path, files: Mapping[str, ZipInfo], /) -> Outcome[None]:
    fault = next((fault for name, member in files.items() if (fault := _member_fault(packed, archive, root, name, member)) is not None), None)
    return Ok(None) if fault is None else Error(fault)


def verify_archive_members(archive: Path, installed: Path, /) -> Outcome[tuple[int, frozenset[str]]]:
    """Verify the digests of the archive files Blender installs and return their count and relative paths."""
    try:
        root = installed.resolve()
    except (OSError, ValueError) as error:
        return Error(Fault.of(Reason.UNREADABLE, installed, error))

    def inspect(packed: ZipFile, _: BufferedReader, files: dict[str, ZipInfo], /) -> Outcome[tuple[int, frozenset[str]]]:
        return _verify_members(packed, archive, root, files).map(lambda _: (len(files), frozenset(files)))

    return _with_archive(archive, inspect)


def enabled_module(package: str, /) -> Outcome[ModuleType]:
    """Read the module registered by Blender's add-on manager."""
    match sys.modules.get(package):
        case None:
            return Error(Fault.of(Reason.ABSENT, "sys.modules", member=package))
        case module if vars(module).get("__addon_enabled__") is True:
            return Ok(module)
        case _:
            return Error(Fault.of(Reason.UNMET, package, member="__addon_enabled__"))


def _enabled_origin(module: ModuleType, root: Path, /) -> Outcome[Path]:
    package = module.__name__
    match vars(module).get("__file__"):
        case str(location) if location:
            try:
                origin = Path(location).resolve()
            except (OSError, ValueError) as error:
                return Error(Fault.of(Reason.UNREADABLE, package, error, member="__file__"))
            expected = root / _ENTRY_POINT
            return Ok(origin) if origin == expected else Error(Fault.of(Reason.OUTSIDE, package, origin, member=expected))
        case None:
            return Error(Fault.of(Reason.ABSENT, package, member="__file__"))
        case invalid:
            return Error(Fault.of(Reason.INVALID, package, f"Invalid __file__ {invalid!r}"))


def verify_installed_archive(
    archive: Path, installed: Path, package: str, /, *, library_origins: Mapping[str, Path], blender_version: str, blender_build_hash: str, blender_binary: str
) -> Outcome[InstalledOrigins]:
    """Verify the loaded extension identity, origins, and installed bytes against one open archive."""
    try:
        root = installed.resolve()
    except (OSError, ValueError) as error:
        return Error(Fault.of(Reason.UNREADABLE, installed, error))

    def inspect(packed: ZipFile, stream: BufferedReader, files: dict[str, ZipInfo], /) -> Outcome[InstalledOrigins]:
        match _manifest(packed, archive, files[_MANIFEST]):
            case Error(faults):
                return Error(faults)
            case Ok(manifest):
                match package.split("."):
                    case ["bl_ext", repository, extension_id] if repository.isidentifier() and extension_id == manifest.id:
                        pass
                    case _:
                        return Error(Fault.of(Reason.OUTSIDE, package, package, member=f"bl_ext.<repository>.{manifest.id}"))
        match enabled_module(package).bind(lambda module: _enabled_origin(module, root)):
            case Error(faults):
                return Error(faults)
            case Ok(origin):
                pass
        try:
            resolved = {name: path.resolve() for name, path in library_origins.items()}
        except (OSError, ValueError) as error:
            return Error(Fault.of(Reason.UNREADABLE, package, error, member="vendored origins"))
        if (outside := next((path for path in resolved.values() if not path.is_relative_to(root)), None)) is not None:
            return Error(Fault.of(Reason.OUTSIDE, package, outside, member=root))
        names = chain((path.relative_to(root).as_posix() for path in resolved.values()), (_ENTRY_POINT,))
        if (missing := next((name for name in names if name not in files), None)) is not None:
            return Error(Fault.of(Reason.ABSENT, archive, member=missing))
        match _verify_members(packed, archive, root, files):
            case Error(faults):
                return Error(faults)
            case Ok():
                stream.seek(0)
                return Ok(
                    InstalledOrigins(
                        blender_version=blender_version,
                        blender_build_hash=blender_build_hash,
                        blender_binary=blender_binary,
                        archive=archive.name,
                        archive_sha256=hashlib.file_digest(stream, hashlib.sha256).hexdigest(),
                        extension_origin=str(origin),
                        library_origins={name: str(path) for name, path in resolved.items()},
                        verified_members=len(files),
                    )
                )

    return _with_archive(archive, inspect)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ArchiveManifest", "InstalledOrigins", "enabled_module", "read_manifest", "verify_archive_members", "verify_installed_archive"]

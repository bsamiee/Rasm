"""Pure archive manifest reading and installed-extension SHA-256 integrity verification."""

from collections.abc import Mapping
from functools import partial
import hashlib
from pathlib import Path
import sys
from types import ModuleType
from zipfile import BadZipFile, ZipExtFile, ZipFile, ZipInfo

from expression import Error, Ok, option
from expression.extra.result import catch
import msgspec

from rasm.records import Fault, Outcome, Reason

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
    library_origins: Mapping[str, str]
    verified_members: int


# --- [OPERATIONS] -----------------------------------------------------------------------


def file_sha256(path: Path, /) -> str:
    """Computes the hex SHA-256 digest of a file on disk."""
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def read_manifest(archive: Path, /) -> Outcome[ArchiveManifest]:
    """Reads and decodes `blender_manifest.toml` from a packed extension archive."""

    @catch(exception=OSError)
    @catch(exception=BadZipFile)
    @catch(exception=KeyError)
    @catch(exception=msgspec.DecodeError)
    def decoded() -> ArchiveManifest:
        with ZipFile(archive) as packed:
            return msgspec.toml.decode(packed.read("blender_manifest.toml"), type=ArchiveManifest)

    return decoded().map_error(partial(Fault.of, Reason.UNREADABLE, archive))


def verify_archive_members(archive: Path, installed: Path, /) -> Outcome[tuple[int, frozenset[str]]]:
    """Verifies every non-directory member in `archive` exists under `installed` with an identical SHA-256 digest.

    Returns:
        Count of verified members and their normalized archive names, or a fault on the first missing, escaping, or mismatched file.
    """
    root = installed.resolve()

    @catch(exception=OSError)
    @catch(exception=BadZipFile)
    def verified() -> Outcome[tuple[int, frozenset[str]]]:
        def verify(packed: ZipFile, member: ZipInfo) -> Outcome[str]:
            target = (root / member.filename).resolve()

            def _check_digest(resolved: Path) -> Outcome[str]:
                with packed.open(member) as stream:
                    match stream:
                        case ZipExtFile():
                            expected = hashlib.file_digest(stream, "sha256").hexdigest()
                        case _:
                            return Error(Fault.of(Reason.UNREADABLE, archive, member.filename))
                actual = file_sha256(resolved)
                return Ok(member.filename) if actual == expected else Error(Fault.of(Reason.INVALID, resolved, f"sha256 {actual} != {expected}"))

            return (
                Ok(target)
                .filter_with(lambda path: path.is_relative_to(root), lambda path: Fault.of(Reason.OUTSIDE, path, member.filename, member=root))
                .filter_with(Path.is_file, lambda _: Fault.of(Reason.ABSENT, root, member=member.filename))
                .bind(_check_digest)
            )

        with ZipFile(archive) as packed:
            members = tuple(member for member in packed.infolist() if not member.is_dir())
            first_error = next((outcome for member in members if isinstance(outcome := verify(packed, member), Error)), None)
            return first_error if first_error is not None else Ok((len(members), frozenset(member.filename for member in members)))

    return verified().map_error(lambda error: Fault.of(Reason.UNREADABLE, archive, error) if isinstance(error, (OSError, BadZipFile)) else error)


def _module_origin(module: ModuleType, /) -> Outcome[Path]:
    match module.__file__:
        case str(location):
            return Ok(Path(location).resolve())
        case None:
            return Error(Fault.of(Reason.ABSENT, module.__name__, member="__file__"))


def verify_installed_archive(
    archive: Path, installed: Path, package: str, /, *, library_origins: Mapping[str, Path], blender_version: str, blender_build_hash: str, blender_binary: str
) -> Outcome[InstalledOrigins]:
    """Verifies the enabled extension and the origins recorded before loading runner dependencies against the archive."""
    root = installed.resolve()
    expected_origin = root / "__init__.py"

    def _assemble(origin: Path, verified: tuple[int, frozenset[str]]) -> Outcome[InstalledOrigins]:
        count, names = verified
        invalid = (candidate for candidate in (origin, *library_origins.values()) if not candidate.is_relative_to(root) or candidate.relative_to(root).as_posix() not in names)
        match next(invalid, None):
            case None:
                return Ok(
                    InstalledOrigins(
                        blender_version=blender_version,
                        blender_build_hash=blender_build_hash,
                        blender_binary=blender_binary,
                        archive=archive.name,
                        archive_sha256=file_sha256(archive),
                        extension_origin=str(origin),
                        library_origins={name: str(path) for name, path in library_origins.items()},
                        verified_members=count,
                    )
                )
            case candidate if candidate.is_relative_to(root):
                return Error(Fault.of(Reason.ABSENT, archive, member=candidate))
            case candidate:
                return Error(Fault.of(Reason.OUTSIDE, candidate, member=root))

    return (
        option
        .of_optional(sys.modules.get(package))
        .to_result_with(lambda: Fault.of(Reason.ABSENT, "sys.modules", member=package))
        .filter_with(lambda addon: vars(addon).get("__addon_enabled__") is True, lambda _: Fault.of(Reason.UNMET, package, member="__addon_enabled__"))
        .bind(_module_origin)
        .filter_with(expected_origin.__eq__, lambda found: Fault.of(Reason.OUTSIDE, package, found, member=expected_origin))
        .bind(lambda origin: verify_archive_members(archive, root).bind(partial(_assemble, origin)))
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ArchiveManifest", "InstalledOrigins", "file_sha256", "read_manifest", "verify_archive_members", "verify_installed_archive"]

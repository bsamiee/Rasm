"""Record files, atomic writes, content hashes, and mirror paths."""

from collections.abc import Callable, Generator, Iterable
from contextlib import ExitStack
from datetime import datetime
import errno
from functools import partial
import hashlib
from itertools import chain, starmap
import os
from pathlib import Path
import shutil
import sys
import tempfile
from typing import Annotated, Final, Protocol

import cbor2
from expression import Error, NOTHING, Ok, Option, Some
from expression.collections import seq
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.records.faults import accumulated, Fault, Outcome, Reason

if sys.platform == "darwin":
    import fcntl

# --- [VALUES] ---------------------------------------------------------------------------

_DIGEST_SIZE: Final = 16

# --- [TYPES] ----------------------------------------------------------------------------

type ContentHash = Annotated[bytes, msgspec.Meta(min_length=_DIGEST_SIZE, max_length=_DIGEST_SIZE)]


class Provider(Protocol):
    """Package whose name and version a content hash holds."""

    @property
    def __name__(self) -> str:
        """Import name of the package."""

    @property
    def __version__(self) -> str:
        """Release version of the package."""


class RecordFile[T](msgspec.Struct, frozen=True, kw_only=True):
    """Atomic record file with caller-supplied codecs or JSON and TOML defaults.

    A callable decoder reports invalid input with `msgspec.DecodeError`. A JSON
    decoder supplies the schema and settings for TOML when the path ends in `.toml`.
    """

    path: Path
    decoder: msgspec.json.Decoder[T] | Callable[[bytes], T]
    encoder: Callable[[T], bytes] | None = None

    def read(self) -> Outcome[T]:
        """Decodes and validates the record.

        Returns:
            Ok(record), `UNREADABLE` fault for a missing or unreadable file, `INVALID` for a refused decode.
        """
        match self.decoder:
            case msgspec.json.Decoder() as decoder if self.path.suffix.casefold() == ".toml":
                decode = partial(msgspec.toml.decode, type=decoder.type, strict=decoder.strict, dec_hook=decoder.dec_hook)
            case msgspec.json.Decoder() as decoder:
                decode = decoder.decode
            case decode:
                pass
        return read(self.path).bind(lambda data: catch(decode, exception=msgspec.DecodeError)(data).map_error(partial(Fault.of, Reason.INVALID, self.path)))

    def found(self) -> Outcome[Option[T]]:
        """Decodes and validates the record a present file holds.

        Returns:
            Ok(Some(record)), Ok(NOTHING) while no file sits at the path, `UNREADABLE` fault for an unreadable file, `INVALID` for a refused decode.
        """
        match self.read().map(Some):
            case Error((Fault(cause=FileNotFoundError()),)):
                return Ok(NOTHING)
            case outcome:
                return outcome

    def written(self, value: T, *, place: Callable[[Path, Path], None] = os.replace) -> Outcome[Path]:
        """Writes the record in sorted key order through one atomic commit.

        Args:
            value: Record to encode. The defaults encode deterministic key order.
            place: Atomic rename onto the path, `no_clobber_move` refusing a held file.

        Returns:
            Ok(path), `UNWRITABLE` fault for a refused write.
        """
        match self.encoder:
            case None:
                encode = msgspec.toml.encode if self.path.suffix.casefold() == ".toml" else msgspec.json.encode
                data = encode(value, order="deterministic")
            case encoder:
                data = encoder(value)
        return committed(self.path, data, place=place)

    def revised(self, change: Callable[[T], T]) -> Outcome[T]:
        """Writes change of the held record.

        Args:
            change: Pure update of the decoded record.

        Returns:
            Ok(changed record), `UNREADABLE` or `UNWRITABLE` fault.
        """
        return self.read().map(change).bind(lambda value: self.written(value).map(lambda _: value))


# --- [OPERATIONS] -----------------------------------------------------------------------


def read(path: Path, /) -> Outcome[bytes]:
    """Reads one file's bytes, `UNREADABLE` fault for a failed read."""
    return catch(Path.read_bytes, exception=OSError)(path).map_error(partial(Fault.of, Reason.UNREADABLE, path))


def _written(act: Callable[[Path], object], path: Path, /) -> Outcome[Path]:
    return catch(act, exception=OSError)(path).map(lambda _: path).map_error(partial(Fault.of, Reason.UNWRITABLE, path))


folder_made: Final = partial(_written, partial(Path.mkdir, parents=True, exist_ok=True))
removed: Final = partial(_written, partial(Path.unlink, missing_ok=True))


def _flushed(paths: Iterable[Path], /) -> None:
    """Holds each file and POSIX folder through power loss, `F_FULLFSYNC` past the drive cache on macOS, Windows opening no folder descriptor and syncing only a writable one."""
    posix = os.name == "posix"

    def synced(path: Path, /) -> None:
        descriptor = os.open(path, os.O_RDONLY if posix else os.O_RDWR)
        try:
            match sys.platform:
                case "darwin":
                    fcntl.fcntl(descriptor, fcntl.F_FULLFSYNC)
                case _:
                    os.fsync(descriptor)
        finally:
            os.close(descriptor)

    seq.iter(synced)(path for path in paths if path.is_file(follow_symlinks=False) or (posix and path.is_dir(follow_symlinks=False)))


def _flushed_tree(path: Path, /) -> None:
    def refused(error: OSError) -> None:
        raise error

    if path.is_dir(follow_symlinks=False):
        for folder, _, files in path.walk(top_down=False, on_error=refused):
            _flushed(chain((folder / name for name in files), (folder,)))
    else:
        _flushed((path,))


def no_clobber_move(source: Path, target: Path, /) -> None:
    """Moves an entry onto a free target, including case-only renames and moves between filesystems."""
    move, copy, remove = (
        (_directory_moved, partial(shutil.copytree, symlinks=True), shutil.rmtree) if source.is_dir(follow_symlinks=False) else (_linked, partial(shutil.copy2, follow_symlinks=False), Path.unlink)
    )

    try:
        move(source, target)
    except FileExistsError:
        names = {source.name, target.name}
        if (
            source.name.casefold() != target.name.casefold()
            or not source.parent.samefile(target.parent)
            or not os.path.samestat(source.lstat(), target.lstat())
            or sum(entry.name in names for entry in source.parent.iterdir()) > 1
        ):
            raise
        source.replace(target)
    except OSError as refused:
        if refused.errno != errno.EXDEV:
            raise
        with tempfile.TemporaryDirectory(dir=target.parent) as folder:
            staged = Path(folder) / target.name
            copy(source, staged)
            _flushed_tree(staged)
            move(staged, target)
        remove(source)
    _flushed({source.parent, target.parent})


def _directory_moved(source: Path, target: Path, /) -> None:
    match os.name:
        case "nt":
            source.rename(target)
        case _:
            target.mkdir()
            with ExitStack() as rollback:
                rollback.callback(target.rmdir)
                source.replace(target)
                rollback.pop_all()


def _linked(source: Path, target: Path, /) -> None:
    with ExitStack() as rollback:
        if source.is_symlink():
            target.symlink_to(source.readlink(), target_is_directory=source.is_dir())
        else:
            target.hardlink_to(source)
        rollback.callback(target.unlink)
        source.unlink()
        rollback.pop_all()


def committed(path: Path, write: bytes | Callable[[Path], Outcome[object]], /, *, place: Callable[[Path, Path], None] = os.replace) -> Outcome[Path]:
    """Writes `path` whole through a stage beside it, replacing it in one atomic step.

    Args:
        path: File or folder to replace, its parent folder created.
        write: Bytes the file holds, or writer of the stage, a path named as `path` in a temporary sibling folder removed on every path.
        place: Atomic rename of the stage onto `path`, `no_clobber_move` refusing a held file with `FileExistsError` as fault cause.

    Returns:
        Ok(path), writer faults, or `UNWRITABLE` fault for folder creation or replacement. A held folder leaves for the stage folder by two renames, renamed back when the second fails.
    """
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=path.parent) as name:
            folder = Path(name)
            stage = folder / path.name
            match Ok(stage.write_bytes(write)) if isinstance(write, bytes) else write(stage):
                case Error() as refused:
                    return refused
                case Ok():
                    _placed(place, stage, path)
                    return Ok(path)
    except OSError as cause:
        return Error(Fault.of(Reason.UNWRITABLE, path, cause))


def _placed(place: Callable[[Path, Path], None], stage: Path, path: Path, /) -> None:
    _flushed_tree(stage)
    with ExitStack() as staged, ExitStack() as undo:
        if place is not no_clobber_move and stage.is_dir(follow_symlinks=False) and path.is_dir(follow_symlinks=False):
            prior = Path(staged.enter_context(tempfile.TemporaryDirectory(dir=stage.parent))) / path.name
            path.replace(prior)
            undo.callback(prior.replace, path)
        place(stage, path)
        undo.pop_all()
    _flushed((path.parent,))


def files_copied(pairs: Iterable[tuple[Path, Path]]) -> Outcome[tuple[Path, ...]]:
    """Copies distinct pairs in source order, breaking ties by target path, and returns their targets in that order."""

    def copy(source: Path, target: Path) -> object:
        return target if target.exists() and target.samefile(source) else shutil.copytree(source, target, dirs_exist_ok=True) if source.is_dir() else shutil.copy2(source, target)

    def one(source: Path, target: Path) -> Outcome[Path]:
        return folder_made(target.parent).bind(lambda _: _written(partial(copy, source), target))

    return accumulated(starmap(one, sorted(frozenset(pairs))))


def content_hash(
    scope: type[object],
    *records: object,
    arrays: tuple[
        NDArray[numpy.bool | numpy.int8 | numpy.int16 | numpy.int32 | numpy.int64 | numpy.uint8 | numpy.uint16 | numpy.uint32 | numpy.uint64 | numpy.float16 | numpy.float32 | numpy.float64], ...
    ] = (),
    providers: tuple[Provider, ...] = (),
) -> ContentHash:
    """Hashes records, arrays, and providers.

    Args:
        scope: Type naming content domain by its qualified name, so a hash holds across module moves and extension install locations.
        *records: Native values or records with naive or aware datetimes, excluding MessagePack Raw and Ext.
        arrays: Fixed-width real arrays hashed with shape and canonical bytes.
        providers: Modules hashed by name and version.

    Returns:
        Framed BLAKE2b digest.
    """
    hasher = hashlib.blake2b((1 + len(records) + 2 * len(arrays) + len(providers)).to_bytes(4), digest_size=_DIGEST_SIZE)
    encoders: dict[type[object], cbor2.EncoderHook] = {
        memoryview: lambda encoder, value: encoder.encode_bytes(bytes(value)),
        datetime: lambda encoder, value: encoder.encode(msgspec.to_builtins(value)) if value.tzinfo is None else encoder.encode_datetime(value),
    }

    def framed(value: object) -> tuple[bytes, bytes]:
        data = cbor2.dumps(value, canonical=True, encoders=encoders)
        return len(data).to_bytes(8), data

    def buffered(array: "numpy.ndarray[tuple[int, ...], numpy.dtype[numpy.generic[object]]]", /) -> Generator[bytes | memoryview]:
        dtype = numpy.promote_types(array.dtype, numpy.int64 if numpy.can_cast(array.dtype, numpy.int64) else numpy.uint64).newbyteorder("<")
        yield from framed((dtype.str, array.shape))
        yield (array.size * dtype.itemsize).to_bytes(8)
        with numpy.nditer(array, flags=("external_loop", "buffered", "zerosize_ok"), op_flags=("readonly",), op_dtypes=dtype, order="C") as chunks:
            yield from (memoryview(numpy.ascontiguousarray(chunk)) for chunk in chunks)

    data = chain(
        framed((scope.__qualname__, len(records), len(arrays), len(providers))),
        (part for record in records for part in framed(msgspec.to_builtins(record, builtin_types=(bytes, bytearray, memoryview, datetime), order="deterministic"))),
        chain.from_iterable(map(buffered, arrays)),
        (part for module in providers for part in framed((module.__name__, module.__version__))),
    )
    seq.iter(hasher.update)(data)
    return hasher.digest()


def mirrored(root: Path, path: Path) -> Path:
    """Returns path under mirror root, drive kept as directory."""
    normal = Path(os.path.abspath(path))
    return root / normal.drive.strip(f":{os.sep}") / normal.relative_to(normal.anchor)


def existing(path: Path) -> Path:
    """Returns deepest existing folder on absolute path."""
    return next(filter(Path.is_dir, (path, *path.parents)))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ContentHash", "Provider", "RecordFile", "committed", "content_hash", "existing", "files_copied", "folder_made", "mirrored", "no_clobber_move", "read", "removed"]

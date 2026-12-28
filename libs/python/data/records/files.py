"""Record files, and file operations that finish whole or leave the path as it was."""

from collections.abc import Callable, Iterable
from contextlib import ExitStack
import errno
from functools import partial
from itertools import chain, starmap
import os
from pathlib import Path
import shutil
import sys
import tempfile

from expression import Error, NOTHING, Ok, Option, Some
from expression.collections import seq
from expression.extra.result import catch
import msgspec

from rasm.records.faults import accumulated, Fault, Outcome, Reason

if sys.platform == "darwin":
    import fcntl

# --- [TYPES] ----------------------------------------------------------------------------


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
        return read_bytes(self.path).bind(lambda data: catch(decode, exception=msgspec.DecodeError)(data).map_error(partial(Fault.of, Reason.INVALID, self.path)))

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

    def written(self, value: T, *, overwrite: bool = True) -> Outcome[Path]:
        """Writes the record through one atomic replacement, the JSON and TOML defaults in sorted key order.

        Args:
            value: Record to encode.
            overwrite: Whether a file already at the path gives way.

        Returns:
            Ok(path), `UNWRITABLE` fault for a refused write, its cause `FileExistsError` where a held file stays.
        """
        match self.encoder:
            case None:
                encode = msgspec.toml.encode if self.path.suffix.casefold() == ".toml" else msgspec.json.encode
                data = encode(value, order="deterministic")
            case encoder:
                data = encoder(value)
        return atomic_write(self.path, data, overwrite=overwrite)

    def revised(self, change: Callable[[T], T]) -> Outcome[T]:
        """Writes change of the held record.

        Args:
            change: Pure update of the decoded record.

        Returns:
            Ok(changed record), `UNREADABLE` or `UNWRITABLE` fault.
        """
        return self.read().map(change).bind(lambda value: self.written(value).map(lambda _: value))


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [CONTENT]


def read_bytes(path: Path, /) -> Outcome[bytes]:
    """Reads a file, `UNREADABLE` fault for a failed read."""
    return catch(Path.read_bytes, exception=OSError)(path).map_error(partial(Fault.of, Reason.UNREADABLE, path))


def atomic_write(path: Path, write: bytes | Callable[[Path], Outcome[object]], /, *, overwrite: bool = True) -> Outcome[Path]:
    """Writes a file or folder whole, readers seeing the entry before or after and never a part.

    Args:
        path: File or folder to write, its parent folders created.
        write: Bytes the file holds, or a function writing the entry at the path it receives, a sibling of `path` with the same name that is removed on every way out.
        overwrite: Whether an entry already at the path gives way.

    Returns:
        Ok(path), the faults of `write`, or an `UNWRITABLE` fault, its cause `FileExistsError` where a held entry stays. A folder that fails to replace a held one leaves the held one in place.
    """
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=path.parent) as folder:
            stage = Path(folder) / path.name
            match Ok(stage.write_bytes(write)) if isinstance(write, bytes) else write(stage):
                case Error() as refused:
                    return refused
                case Ok():
                    _flushed_tree(stage)
                    (_replaced if overwrite else _moved)(stage, path)
                    return Ok(path)
    except OSError as cause:
        return Error(Fault.of(Reason.UNWRITABLE, path, cause))


def _replaced(stage: Path, path: Path, /) -> None:
    with ExitStack() as staged, ExitStack() as undo:
        if stage.is_dir(follow_symlinks=False) and path.is_dir(follow_symlinks=False):
            prior = Path(staged.enter_context(tempfile.TemporaryDirectory(dir=stage.parent))) / path.name
            path.replace(prior)
            undo.callback(prior.replace, path)
        stage.replace(path)
        undo.pop_all()
    _flushed((path.parent,))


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


# --- [ENTRIES]


def _changed(act: Callable[[Path], object], path: Path, /) -> Outcome[Path]:
    return catch(act, exception=OSError)(path).map(lambda _: path).map_error(partial(Fault.of, Reason.UNWRITABLE, path))


def make_folder(path: Path, /) -> Outcome[Path]:
    """Creates a folder and its parents, or keeps the one already there."""
    return _changed(partial(Path.mkdir, parents=True, exist_ok=True), path)


def remove_file(path: Path, /) -> Outcome[Path]:
    """Removes a file, an absent one already removed."""
    return _changed(partial(Path.unlink, missing_ok=True), path)


def move(source: Path, target: Path, /) -> Outcome[Path]:
    """Moves a file or folder onto a free path, case-only renames and moves between filesystems included, `UNWRITABLE` fault with cause `FileExistsError` where the target is held."""
    return _changed(partial(_moved, source), target)


def _moved(source: Path, target: Path, /) -> None:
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


def copy_files(pairs: Iterable[tuple[Path, Path]], /) -> Outcome[tuple[Path, ...]]:
    """Copies each distinct source file or folder to its target, folders merging into a held one, and returns the targets ordered by source and then target."""

    def copy(source: Path, target: Path) -> object:
        return target if target.exists() and target.samefile(source) else shutil.copytree(source, target, dirs_exist_ok=True) if source.is_dir() else shutil.copy2(source, target)

    def one(source: Path, target: Path) -> Outcome[Path]:
        return make_folder(target.parent).bind(lambda _: _changed(partial(copy, source), target))

    return accumulated(starmap(one, sorted(frozenset(pairs))))


# --- [PATHS]


def mirror_path(root: Path, path: Path, /) -> Path:
    """Returns where path sits in a mirror of the filesystem under root, its drive kept as a folder."""
    normal = Path(os.path.abspath(path))
    return root / normal.drive.strip(f":{os.sep}") / normal.relative_to(normal.anchor)


def nearest_folder(path: Path, /) -> Path:
    """Returns the deepest folder on an absolute path that exists."""
    return next(filter(Path.is_dir, (path, *path.parents)))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["RecordFile", "atomic_write", "copy_files", "make_folder", "mirror_path", "move", "nearest_folder", "read_bytes", "remove_file"]

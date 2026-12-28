"""Record files, and file operations that finish whole or leave the path as it was, on local and network drives."""

__lazy_modules__ = ("tenacity", "rasm.records.locks")

from collections.abc import Callable, Iterable
from contextlib import ExitStack
from datetime import timedelta
import errno
from functools import partial
from itertools import chain, starmap, takewhile
import os
from pathlib import Path
import shutil
import sys
import tempfile
from typing import Final
import unicodedata

from expression import Error, NOTHING, Ok, Option, Some
from expression.collections import seq
from expression.extra.result import catch
import msgspec
from tenacity import retry_if_exception, Retrying, stop_after_delay, wait_exponential_jitter

from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.locks import with_lock

if sys.platform == "darwin":
    import fcntl

# --- [VALUES] ---------------------------------------------------------------------------

_NO_FULL_SYNC: Final = frozenset((errno.ENOTSUP, errno.ENOTTY, errno.EINVAL))
_NO_FOLDER_SYNC: Final = frozenset((errno.EINVAL, errno.EBADF, errno.ENOTSUP))
_NO_HARD_LINK: Final = frozenset((errno.ENOTSUP, errno.EOPNOTSUPP, errno.EPERM, errno.ENOSYS, errno.EMLINK))

# --- [TYPES] ----------------------------------------------------------------------------


class Update[T](msgspec.Struct, frozen=True, kw_only=True):
    """Record an update read and the one it wrote."""

    before: T
    after: T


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

    def write(self, value: T, *, overwrite: bool = True) -> Outcome[Path]:
        """Writes the record through one atomic replacement, the JSON and TOML defaults in sorted key order.

        Args:
            value: Record to encode, which replaces whatever another process wrote meanwhile. A record that changes the held one goes through `update`.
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

    def update(self, change: Callable[[T], Outcome[T]], *, initial: T | None = None, timeout: timedelta | None = timedelta(seconds=30)) -> Outcome[Update[T]]:
        """Reads the record, changes it and writes it back before another process or thread updates the same file, so no change is lost.

        A hidden lock file stays beside the record.

        Args:
            change: Answers the record to write. A fault leaves the file as it is.
            initial: Record to change while no file sits at the path, an `UNREADABLE` fault without one.
            timeout: Longest wait for other updates. `None` waits without a limit.

        Returns:
            Ok(record before and after), the faults of the read, change or write, or a `LOCKED` fault when the wait ends first.
        """

        def updated() -> Outcome[Update[T]]:
            held = self.read() if initial is None else self.found().map(lambda found: found.default_value(initial))
            return held.bind(lambda before: change(before).bind(lambda after: self.write(after).map(lambda _: Update(before=before, after=after))))

        return with_lock(self.path.with_name(f".{self.path.name}.lock"), updated, timeout=timeout)


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [CONTENT]


def read_with[T](read: Callable[[Path], T], path: Path, /) -> Outcome[T]:
    """Runs a reader on a file, once more where an NFS drive reports that another machine replaced the file it had opened."""
    attempt = catch(read, exception=OSError)
    return attempt(path).or_else_with(lambda refused: attempt(path) if refused.errno == errno.ESTALE else Error(refused)).map_error(partial(Fault.of, Reason.UNREADABLE, path))


def read_bytes(path: Path, /) -> Outcome[bytes]:
    """Reads a file, `UNREADABLE` fault for a failed read."""
    return read_with(Path.read_bytes, path)


def atomic_write(path: Path, write: bytes | Callable[[Path], Outcome[object]], /, *, overwrite: bool = True) -> Outcome[Path]:
    """Writes a file or folder whole, so readers never see a part of it.

    A held folder is away for the moment between two renames, as is a held file on an SMB drive mounted by macOS.

    Args:
        path: File or folder to write, its parent folders created.
        write: Bytes the file holds, or a function writing the entry at the path it receives, which has the same name in a hidden folder beside `path` that is removed on every way out.
        overwrite: Whether an entry already at the path gives way.

    Returns:
        Ok(path), the faults of `write`, or an `UNWRITABLE` fault, its cause `FileExistsError` where a held entry stays. A folder that fails to replace a held one leaves the held one in place.
    """
    try:
        _create_folder(path.parent)
        with _hidden_folder(path.parent) as folder:
            stage = Path(folder, path.name)
            match Ok(stage.write_bytes(write)) if isinstance(write, bytes) else write(stage):
                case Error() as refused:
                    return refused
                case Ok():
                    _sync_tree(stage)
                    (_replace if overwrite else _take)(stage, path)
                    return Ok(path)
    except OSError as cause:
        return Error(Fault.of(Reason.UNWRITABLE, path, cause))


def _hidden_folder(parent: Path, /) -> tempfile.TemporaryDirectory[str]:
    """Holds what is on its way in or out of a folder. An entry another machine still has open can outlive it, which fails no finished write."""
    return tempfile.TemporaryDirectory(dir=parent, prefix=".", ignore_cleanup_errors=True)


def _replace(stage: Path, path: Path, /) -> None:
    with ExitStack() as staged, ExitStack() as undo:
        if stage.is_dir(follow_symlinks=False) and path.is_dir(follow_symlinks=False):
            prior = Path(staged.enter_context(_hidden_folder(stage.parent)), path.name)
            _rename(path, prior)
            undo.callback(prior.replace, path)
        _rename(stage, path)
        undo.pop_all()
    _sync((path.parent,))


def _rename(source: Path, target: Path, /) -> None:
    """Renames onto a target, tried again for a second while a reader holds it open on Windows or an SMB drive, which both refuse meanwhile."""

    def held(refused: BaseException) -> bool:
        return isinstance(refused, OSError) and (refused.errno == errno.EBUSY or (os.name == "nt" and isinstance(refused, PermissionError)))

    Retrying(retry=retry_if_exception(held), stop=stop_after_delay(1.0), wait=wait_exponential_jitter(initial=0.01, max=0.2, jitter=0.01), reraise=True)(source.replace, target)


# --- [DURABILITY]


def _sync(paths: Iterable[Path], /) -> None:
    """Holds each file and POSIX folder through power loss. Windows opens no folder and syncs only a writable file."""
    posix = os.name == "posix"

    def synced(path: Path, /) -> None:
        folder = path.is_dir()
        descriptor = os.open(path, os.O_RDONLY if posix else os.O_RDWR)
        try:
            _sync_descriptor(descriptor)
        except OSError as refused:
            if not folder or refused.errno not in _NO_FOLDER_SYNC:
                raise
        finally:
            os.close(descriptor)

    seq.iter(synced)(path for path in paths if path.is_file(follow_symlinks=False) or (posix and path.is_dir(follow_symlinks=False)))


def _sync_descriptor(descriptor: int, /) -> None:
    """Syncs past the drive cache on macOS, where SMB drives take a plain sync alone."""
    if sys.platform == "darwin":
        try:
            fcntl.fcntl(descriptor, fcntl.F_FULLFSYNC)
        except OSError as refused:
            if refused.errno not in _NO_FULL_SYNC:
                raise
        else:
            return
    os.fsync(descriptor)


def _sync_tree(path: Path, /) -> None:
    def refused(error: OSError) -> None:
        raise error

    if path.is_dir(follow_symlinks=False):
        for folder, _, files in path.walk(top_down=False, on_error=refused):
            _sync(chain((folder / name for name in files), (folder,)))
    else:
        _sync((path,))


# --- [ENTRIES]


def _changed(act: Callable[[Path], object], path: Path, /) -> Outcome[Path]:
    return catch(act, exception=OSError)(path).map(lambda _: path).map_error(partial(Fault.of, Reason.UNWRITABLE, path))


def make_folder(path: Path, /) -> Outcome[Path]:
    """Creates a folder and its parents, or keeps the one already there."""
    return _changed(_create_folder, path)


def _create_folder(path: Path, /) -> None:
    created = tuple(takewhile(lambda folder: not folder.is_dir(), (path, *path.parents)))
    path.mkdir(parents=True, exist_ok=True)
    _sync(folder.parent for folder in created)


def remove_file(path: Path, /) -> Outcome[Path]:
    """Removes a file, an absent one already removed."""
    return _changed(partial(Path.unlink, missing_ok=True), path)


def remove_folder(path: Path, /) -> Outcome[Path]:
    """Removes a folder with everything in it, an absent one already removed. It leaves its path at once, before its files go."""

    def remove(path: Path) -> None:
        if path.is_dir():
            with tempfile.TemporaryDirectory(dir=path.parent, prefix=".") as folder:
                _rename(path, Path(folder, path.name))
        elif path.exists(follow_symlinks=False):
            raise NotADirectoryError(errno.ENOTDIR, os.strerror(errno.ENOTDIR), str(path))

    return _changed(remove, path).or_else_with(lambda faults: Ok(path) if isinstance(faults[0].cause, FileNotFoundError) else Error(faults))


def move(source: Path, target: Path, /) -> Outcome[Path]:
    """Moves a file or folder onto a free path, over a copy when the target is on another drive.

    A name that differs only in case or in how its accents are encoded is renamed in place. On a drive without hard
    links another process can meet an empty file at the target for a moment.

    Returns:
        Ok(target), `UNWRITABLE` fault, its cause `FileExistsError` where the target is held.
    """
    return _changed(partial(_take, source), target)


def _take(source: Path, target: Path, /) -> None:
    folder = source.is_dir(follow_symlinks=False)
    copy, remove = (partial(shutil.copytree, symlinks=True), shutil.rmtree) if folder else (partial(shutil.copy2, follow_symlinks=False), Path.unlink)
    take = Path.rename if os.name == "nt" else partial(_claim, Path.mkdir, Path.rmdir) if folder else _link

    try:
        take(source, target)
    except FileExistsError:
        name = _comparable_name(source)
        if name != _comparable_name(target) or not source.parent.samefile(target.parent) or sum(_comparable_name(entry) == name for entry in source.parent.iterdir()) > 1:
            raise
        source.replace(target)
    except OSError as refused:
        if refused.errno != errno.EXDEV:
            raise
        with _hidden_folder(target.parent) as beside:
            staged = Path(beside, target.name)
            copy(source, staged)
            _sync_tree(staged)
            take(staged, target)
        remove(source)
    _sync({source.parent, target.parent})


def _comparable_name(path: Path, /) -> str:
    """Name of an entry as a drive compares it that ignores case and the encoding of accents."""
    return unicodedata.normalize("NFC", path.name).casefold()


def _claim(create: Callable[[Path], object], release: Callable[[Path], object], source: Path, target: Path, /) -> None:
    """Takes a free path with an empty entry, which every drive lets one process create, and renames the source over it."""
    create(target)
    try:
        source.replace(target)
    except FileExistsError:
        raise
    except BaseException:
        release(target)
        raise


def _link(source: Path, target: Path, /) -> None:
    """Gives a file a second name at a free path, then takes away the first."""
    try:
        if source.is_symlink():
            target.symlink_to(source.readlink())
        else:
            target.hardlink_to(source)
    except OSError as refused:
        if refused.errno not in _NO_HARD_LINK:
            raise
        _claim(partial(Path.touch, exist_ok=False), partial(Path.unlink, missing_ok=True), source, target)
        return
    with ExitStack() as undo:
        undo.callback(target.unlink)
        source.unlink()
        undo.pop_all()


def copy_files(pairs: Iterable[tuple[Path, Path]], /) -> Outcome[tuple[Path, ...]]:
    """Copies each distinct source file or folder to its target, each file whole and folders merging into a held one, and returns the targets ordered by source and then target."""

    def file(source: str | Path, target: str | Path) -> None:
        match atomic_write(Path(target), lambda stage: Ok(shutil.copy2(source, stage))):
            case Error((Fault(cause=OSError() as cause), *_)):
                raise cause
            case _:
                return

    def copy(source: Path, target: Path) -> None:
        if target.exists() and target.samefile(source):
            return
        if source.is_dir():
            shutil.copytree(source, target, dirs_exist_ok=True, copy_function=file)
        else:
            file(source, target)

    return accumulated(starmap(lambda source, target: _changed(partial(copy, source), target), sorted(frozenset(pairs))))


# --- [PATHS]


def mirror_path(root: Path, path: Path, /) -> Path:
    """Returns where path sits in a mirror of the filesystem under root, its drive kept as a folder."""
    normal = Path(os.path.abspath(path))
    return root / normal.drive.strip(f":{os.sep}") / normal.relative_to(normal.anchor)


def nearest_folder(path: Path, /) -> Path:
    """Returns the deepest folder on an absolute path that exists, its root while the drive is away."""
    return next(filter(Path.is_dir, (path, *path.parents)), Path(path.anchor))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["RecordFile", "Update", "atomic_write", "copy_files", "make_folder", "mirror_path", "move", "nearest_folder", "read_bytes", "remove_file", "remove_folder"]

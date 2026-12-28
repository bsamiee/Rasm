"""Record files, and file operations that finish whole or leave the path as it was, on local and network drives."""

__lazy_modules__ = ("tenacity", "rasm.records.locks")

from collections.abc import Callable, Iterable
from contextlib import ExitStack
from datetime import timedelta
import errno
from functools import partial
from itertools import starmap, takewhile
import os
from pathlib import Path
import shutil
import stat
import sys
import tempfile
import time
from typing import Final
import unicodedata
from uuid import uuid4

from expression import Error, identity, NOTHING, Ok, Option, Some
from expression.collections import seq
from expression.extra.result import catch
import msgspec
from tenacity import retry_if_exception, retry_if_result, Retrying, stop_before_delay, wait_exponential_jitter

from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.locks import with_lock

if sys.platform == "darwin":
    import fcntl

# --- [VALUES] ---------------------------------------------------------------------------

_NO_FULL_SYNC: Final = frozenset((errno.ENOTSUP, errno.ENOTTY, errno.EINVAL))
_NO_FOLDER_SYNC: Final = frozenset((errno.EINVAL, errno.EBADF, errno.ENOTSUP))
_NO_HARD_LINK: Final = frozenset((errno.ENOTSUP, errno.EOPNOTSUPP, errno.EPERM, errno.ENOSYS, errno.EMLINK))
_HELD_OPEN: Final = frozenset((errno.EBUSY, errno.EACCES))
_DRIVE_AWAY: Final = frozenset((errno.EIO, errno.ENXIO, errno.ENODEV, errno.ESTALE, errno.ENOTCONN, errno.EHOSTDOWN, errno.EHOSTUNREACH, errno.ENETDOWN, errno.ENETUNREACH))
_READER_WAIT: Final = timedelta(seconds=1)
_REMOVED: Final = ".removed-"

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
        return read_bytes(self.path).bind(self._decoded)

    def found(self) -> Outcome[Option[T]]:
        """Decodes and validates the record a present file holds.

        Returns:
            Ok(Some(record)), Ok(NOTHING) for a missing or empty file, `UNREADABLE` fault for an unreadable one, `INVALID` for a refused decode.
        """
        return self._content().bind(lambda content: self._decoded(content).map(Some) if content else Ok(NOTHING))

    def write(self, value: T, *, overwrite: bool = True, timeout: timedelta = _READER_WAIT) -> Outcome[Path]:
        """Writes the record through one atomic replacement, the JSON and TOML defaults in sorted key order.

        Args:
            value: Record to encode, which replaces whatever another process wrote meanwhile. A record that changes the held one goes through `update`.
            overwrite: Whether a file already at the path gives way.
            timeout: Longest wait for a reader that holds the file open, as in `atomic_write`.

        Returns:
            Ok(path), `UNWRITABLE` fault for a refused write, its cause `FileExistsError` where a held file stays.
        """
        return atomic_write(self.path, self._encoded(value), overwrite=overwrite, timeout=timeout)

    def update(self, change: Callable[[T], Outcome[T]], *, initial: T | None = None, timeout: timedelta = timedelta(seconds=30)) -> Outcome[Update[T]]:
        """Reads the record, changes it and writes it back before another process or thread updates the same file, so no change is lost.

        A hidden lock file stays beside the record. The update starts over once a network drive that went away is back,
        and when another machine wrote the record after the server gave this one's lock away. A write whose answer got
        lost with the drive counts once.

        Args:
            change: Answers the record to write, a fault leaving the file as it is. An update that starts over calls it again with the newer record, so it can have no effect besides its answer.
            initial: Record to change while the file is missing or empty. A missing one is an `UNREADABLE` fault without it, and neither its folder nor a lock file is made.
            timeout: Longest wait for other updates, for readers holding the file open and for the drive. Zero tries once, `timedelta.max` waits without a limit.

        Returns:
            Ok(record before and after), the faults of the read, change or write, or a `LOCKED` fault when the wait for other updates ends first.
        """
        started = time.monotonic()
        sent: tuple[bytes, Update[T]] | None = None

        def left() -> timedelta:
            return max(timeout - timedelta(seconds=time.monotonic() - started), timedelta())

        def changed(content: bytes) -> Outcome[Outcome[Update[T]]]:
            nonlocal sent

            def place(stage: Path, path: Path) -> None:
                if not content and not path.exists():
                    _take(stage, path)
                elif path.read_bytes() == content:
                    _replace(stage, path, timeout=left())
                else:
                    raise FileExistsError(errno.EEXIST, os.strerror(errno.EEXIST), str(path))

            if sent is not None and content == sent[0]:
                return Ok(Ok(sent[1]))
            held = Ok(initial) if initial is not None and not content else self._decoded(content)
            match held.bind(lambda before: change(before).map(lambda after: Update(before=before, after=after))):
                case Ok(update) as answer:
                    sent = self._encoded(update.after), update
                    return Ok(answer) if sent[0] == content else _written(self.path, sent[0], place).map(lambda _: answer)
                case refused:
                    return Ok(refused)

        def attempt() -> Outcome[Outcome[Update[T]]]:
            read, present = (partial(read_bytes, self.path), read_with(Path.stat, self.path)) if initial is None else (self._content, Ok(None))
            return present.bind(lambda _: with_lock(self.path.with_name(f".{self.path.name}.lock"), lambda: read().bind(changed), timeout=left()))

        return Retrying(
            retry=retry_if_result(_interrupted),
            stop=stop_before_delay(timeout),
            wait=wait_exponential_jitter(multiplier=0.05, max=1.0, jitter=0.05),
            retry_error_callback=lambda state: state.outcome and state.outcome.result(),
        )(attempt).bind(identity)

    def _content(self) -> Outcome[bytes]:
        """Reads the file, a missing one as empty. An empty file holds no record, as a claim of the path a crash cut short leaves one."""
        match read_bytes(self.path):
            case Error((Fault(cause=FileNotFoundError()),)):
                return Ok(b"")
            case content:
                return content

    def _decoded(self, content: bytes) -> Outcome[T]:
        match self.decoder:
            case msgspec.json.Decoder() as decoder if self.path.suffix.casefold() == ".toml":
                decode = partial(msgspec.toml.decode, type=decoder.type, strict=decoder.strict, dec_hook=decoder.dec_hook)
            case msgspec.json.Decoder() as decoder:
                decode = decoder.decode
            case decode:
                pass
        return catch(decode, exception=msgspec.DecodeError)(content).map_error(partial(Fault.of, Reason.INVALID, self.path))

    def _encoded(self, value: T) -> bytes:
        match self.encoder:
            case None:
                return (msgspec.toml.encode if self.path.suffix.casefold() == ".toml" else msgspec.json.encode)(value, order="deterministic")
            case encoder:
                return encoder(value)


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [CONTENT]


def read_with[T](read: Callable[[Path], T], path: Path, /) -> Outcome[T]:
    """Runs a reader on a file or folder, once more where an NFS drive reports that another machine replaced the one it had opened, `UNREADABLE` fault for a failed read."""
    attempt = catch(read, exception=OSError)
    return attempt(path).or_else_with(lambda refused: attempt(path) if refused.errno == errno.ESTALE else Error(refused)).map_error(partial(Fault.of, Reason.UNREADABLE, path))


def read_bytes(path: Path, /) -> Outcome[bytes]:
    """Reads a file, `UNREADABLE` fault for a failed read."""
    return read_with(Path.read_bytes, path)


def atomic_write(path: Path, write: bytes | Callable[[Path], Outcome[object]], /, *, overwrite: bool = True, timeout: timedelta = _READER_WAIT) -> Outcome[Path]:
    """Writes a file or folder whole, so readers never see a part of it.

    A held folder is away for the moment between two renames, as is a held file on an SMB drive mounted by macOS.

    Args:
        path: File or folder to write, its parent folders created.
        write: Bytes the file holds, or a function writing the entry at the path it receives, which has the same name in a hidden folder beside `path` that is removed on every way out.
        overwrite: Whether an entry already at the path gives way.
        timeout: Longest wait for a reader that holds the entry open, which Windows and SMB drives refuse to replace meanwhile. Zero tries once.

    Returns:
        Ok(path), the faults of `write`, or an `UNWRITABLE` fault, its cause `FileExistsError` where a held entry stays. A folder that fails to replace a held one leaves the held one in place.
    """
    return _written(path, write, partial(_replace, timeout=timeout) if overwrite else _take)


def _written(path: Path, write: bytes | Callable[[Path], Outcome[object]], place: Callable[[Path, Path], None], /) -> Outcome[Path]:
    try:
        _create_folder(path.parent)
        with _hidden_folder(path.parent) as folder:
            stage = Path(folder, path.name)
            match Ok(stage.write_bytes(write)) if isinstance(write, bytes) else write(stage):
                case Error() as refused:
                    return refused
                case Ok():
                    _sync_tree(stage)
                    place(stage, path)
                    return Ok(path)
    except OSError as cause:
        return Error(Fault.of(Reason.UNWRITABLE, path, cause))


def _interrupted(outcome: Outcome[object], /) -> bool:
    """Whether an update met a drive that is away, or a record another machine wrote or removed since it was read."""
    match outcome:
        case Error((Fault(cause=ConnectionError() | TimeoutError()), *_)) | Error((Fault(reason=Reason.UNWRITABLE, cause=FileExistsError() | FileNotFoundError()), *_)):
            return True
        case Error((Fault(cause=OSError(errno=code)), *_)):
            return code in _DRIVE_AWAY
        case _:
            return False


def _hidden_folder(parent: Path, /) -> tempfile.TemporaryDirectory[str]:
    """Holds what is on its way in or out of a folder. An entry another machine still has open can outlive it, which fails no finished write."""
    return tempfile.TemporaryDirectory(dir=parent, prefix=".", ignore_cleanup_errors=True)


def _replace(stage: Path, path: Path, /, *, timeout: timedelta) -> None:
    with ExitStack() as staged, ExitStack() as undo:
        if stage.is_dir(follow_symlinks=False) and path.is_dir(follow_symlinks=False):
            prior = Path(staged.enter_context(_hidden_folder(stage.parent)), path.name)
            _rename(path, prior, timeout=timeout)
            undo.callback(prior.replace, path)
        _rename(stage, path, timeout=timeout)
        undo.pop_all()
    _sync(path.parent)


def _rename(source: Path, target: Path, /, *, timeout: timedelta = _READER_WAIT) -> None:
    """Renames onto a target, tried again while a reader holds it open. A rename that arrived counts as done where a network drive lost the answer."""
    entry = source.lstat()
    held = retry_if_exception(lambda refused: isinstance(refused, OSError) and refused.errno in _HELD_OPEN)
    try:
        Retrying(retry=held, stop=stop_before_delay(timeout), wait=wait_exponential_jitter(multiplier=0.01, max=0.2, jitter=0.01), reraise=True)(source.replace, target)
    except OSError:
        if not catch(target.lstat, exception=OSError)().map(partial(os.path.samestat, entry)).default_value(value=False):
            raise


def _sync_tree(path: Path, /) -> None:
    seq.iter(_sync)(entry for entry in (path, *path.rglob("*")) if not entry.is_symlink())


def _sync(path: Path, /) -> None:
    """Holds a file or POSIX folder through power loss. Windows opens no folder and syncs only a writable file."""
    kind, posix = path.stat().st_mode, os.name == "posix"
    if not (stat.S_ISREG(kind) or (posix and stat.S_ISDIR(kind))):
        return
    descriptor = os.open(path, os.O_RDONLY if posix else os.O_RDWR)
    try:
        _sync_descriptor(descriptor)
    except OSError as refused:
        if stat.S_ISREG(kind) or refused.errno not in _NO_FOLDER_SYNC:
            raise
    finally:
        os.close(descriptor)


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


# --- [ENTRIES]


def _changed(act: Callable[[Path], object], path: Path, /) -> Outcome[Path]:
    return catch(act, exception=OSError)(path).map(lambda _: path).map_error(partial(Fault.of, Reason.UNWRITABLE, path))


def make_folder(path: Path, /) -> Outcome[Path]:
    """Creates a folder and its parents, or keeps the one already there."""
    return _changed(_create_folder, path)


def _create_folder(path: Path, /) -> None:
    created = tuple(takewhile(lambda folder: not folder.is_dir(), (path, *path.parents)))
    path.mkdir(parents=True, exist_ok=True)
    seq.iter(_sync)(folder.parent for folder in created)


def remove_file(path: Path, /) -> Outcome[Path]:
    """Removes a file, an absent one already removed."""
    return _changed(partial(Path.unlink, missing_ok=True), path)


def remove_folder(path: Path, /) -> Outcome[Path]:
    """Removes a folder with everything in it, an absent one already removed. It leaves its path at once, before its files go, and files an earlier removal beside it left when it was cut short go too. One of those that cannot go stays for the next removal."""

    def remove(path: Path) -> None:
        if path.is_dir():
            removed = path.with_name(f"{_REMOVED}{uuid4().hex}")
            _rename(path, removed)
            shutil.rmtree(removed)
        elif path.exists(follow_symlinks=False):
            raise NotADirectoryError(errno.ENOTDIR, os.strerror(errno.ENOTDIR), str(path))

    removed = _changed(remove, path).or_else_with(lambda faults: Ok(path) if isinstance(faults[0].cause, FileNotFoundError) else Error(faults))
    earlier = removed.bind(lambda _: accumulated(_changed(shutil.rmtree, left) for left in path.parent.glob(f"{_REMOVED}*")))
    return earlier.map(lambda _: path).or_else(removed)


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
    seq.iter(_sync)({source.parent, target.parent})


def _comparable_name(path: Path, /) -> str:
    """Name of an entry as a drive compares it that ignores case and the encoding of accents."""
    return unicodedata.normalize("NFC", path.name).casefold()


def _claim(create: Callable[[Path], object], release: Callable[[Path], object], source: Path, target: Path, /) -> None:
    """Takes a free path with an empty entry, which every drive lets one process create, and renames the source over it. A refused rename gives the path back while nothing else has come there."""
    create(target)
    claimed = target.lstat()
    try:
        _rename(source, target, timeout=timedelta())
    except BaseException:
        if catch(target.lstat, exception=OSError)() == Ok(claimed):
            release(target)
        raise


def _link(source: Path, target: Path, /) -> None:
    """Gives a file a second name at a free path, then takes away the first. A second name that came counts where a network drive lost the answer."""
    names = source.lstat().st_nlink
    try:
        if source.is_symlink():
            target.symlink_to(source.readlink())
        else:
            target.hardlink_to(source)
    except OSError as refused:
        if refused.errno in _NO_HARD_LINK:
            _claim(partial(Path.touch, exist_ok=False), Path.unlink, source, target)
            return
        if source.lstat().st_nlink == names:
            raise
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
        (partial(shutil.copytree, dirs_exist_ok=True, copy_function=file) if source.is_dir() else file)(source, target)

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

__all__ = ["RecordFile", "Update", "atomic_write", "copy_files", "make_folder", "mirror_path", "move", "nearest_folder", "read_bytes", "read_with", "remove_file", "remove_folder"]

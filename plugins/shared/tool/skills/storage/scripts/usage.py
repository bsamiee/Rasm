#!/usr/bin/env -S uv run --locked --script
# /// script
# requires-python = ">=3.15"
# dependencies = ["anyio>=4.14", "expression", "more-itertools", "msgspec", "xxhash"]
#
# [tool.uv]
# prerelease = "allow"
#
# [tool.ty.environment]
# python-platform = "darwin"
#
# [tool.ty.project-manager]
# script = "uv"
#
# [tool.ty.rules]
# all = "error"
# ///
"""Reports one APFS tree's bytes, clones, duplicates, litter, and refused paths, or clones its duplicates."""

from contextlib import contextmanager, ExitStack
from enum import CONFORM, IntFlag
from functools import cache, partial, reduce
import os
import stat
import struct
import sys
from typing import override
lazy import argparse
lazy from collections import Counter
lazy from collections.abc import Callable, Generator, Iterable, Sequence
lazy import ctypes
lazy from datetime import datetime
lazy import errno
lazy import fcntl
lazy import hashlib
lazy import heapq
lazy from itertools import accumulate, batched, chain, groupby, repeat
lazy from pathlib import Path
lazy from queue import Queue, ShutDown
lazy import re
lazy import secrets
lazy import shlex
lazy import shutil
lazy import time
lazy from types import TracebackType

import anyio
from expression.extra.result import catch
import msgspec
lazy from expression import Error, NOTHING, Ok, Option, Some
lazy from expression.collections import Map, Seq
lazy from more_itertools import consume, map_reduce, partition
lazy import xxhash

match sys.platform:
    case "darwin":
        pass
    case _:
        raise SystemExit("APFS storage inspection requires macOS")

# --- [TYPES] ----------------------------------------------------------------------------


class _Flag(IntFlag, boundary=CONFORM):
    MAY_SHARE_BLOCKS = 0x1
    PURGEABLE = 0x8
    SPARSE = 0x10
    SHARES_ALL_BLOCKS = 0x40
    COMPRESSED = stat.UF_COMPRESSED << 32
    DATALESS = stat.SF_DATALESS << 32


class _Bytes(int):
    @classmethod
    def parse(cls, raw: str, /) -> _Bytes:
        match re.fullmatch(r"\s*(\d*\.?\d+)\s*(?:([kmgtpe])(ib|b)?|b)?\s*", raw, re.IGNORECASE):
            case re.Match() as hit:
                scalar, prefix, unit = hit.groups()
            case None:
                raise argparse.ArgumentTypeError(f"invalid byte size: {raw!r}")
        scale = (1024 if unit and len(unit) == 2 else 1000) ** ("kmgtpe".index(prefix.lower()) + 1) if prefix else 1
        whole, _, fraction = scalar.partition(".")
        match catch(int, exception=ValueError)(whole + fraction):
            case Ok(value):
                return cls(value * scale // 10 ** len(fraction))
            case Error():
                raise argparse.ArgumentTypeError(f"byte size overflow: {raw!r}") from None

    @override
    def __str__(self) -> str:
        return f"{self / (1 << (s * 10)):.1f}{('B', 'KiB', 'MiB', 'GiB', 'TiB', 'PiB', 'EiB')[s]}" if (s := min(max(abs(self).bit_length() - 1, 0) // 10, 6)) else f"{self:d}B"


# --- [CONSTANTS] ------------------------------------------------------------------------

_TOP, _WORKERS, _HEAD = 40, 4, 1 << 20
_TREE_REQUEST = struct.pack("<HHIIIII", 5, 0, 0xA2060401, 0, 0x4, 0x7, 0x1308)
_NAME, _OBJECT, _U32, _FILE = map(struct.Struct, ("<I16xIIiI", "<q8xIIQ", "<I", "<IqqqQQI"))
_CLONE_ID, _PRIVATE_SIZE = 0x100, 0x8
_READ_FLAGS = os.O_RDONLY | os.O_NOFOLLOW_ANY | os.O_NONBLOCK
_COPYFILE_METADATA, _RENAME_SWAP, _ACL_TYPE_EXTENDED = 0x7, 0x12, 0x100
_BIRTH_REQUEST = struct.pack("<HHIIIII", 5, 0, 0x200, 0, 0, 0, 0)
_TIMES_REQUEST = struct.pack("<HHIIIII", 5, 0, 0x1600, 0, 0, 0, 0)
_RESOURCE_FORK = b"com.apple.ResourceFork"
_HELD_FLAGS = stat.UF_IMMUTABLE | stat.SF_IMMUTABLE | stat.UF_APPEND | stat.SF_APPEND | stat.UF_COMPRESSED | stat.SF_DATALESS

# --- [MODELS] ---------------------------------------------------------------------------


class _Usage(msgspec.Struct, frozen=True, gc=False):
    files: int = 0
    allocated: int = 0
    private: int = 0
    logical: int = 0
    purgeable: int = 0
    dataless: int = 0
    empty_files: int = 0
    broken_links: int = 0
    empty_folders: int = 0

    def __add__(self, other: _Usage, /) -> _Usage:
        return _Usage(*map(int.__add__, msgspec.structs.astuple(self), msgspec.structs.astuple(other), strict=True))

    @staticmethod
    def file(allocated: int, private: int, logical: int, flags: int, /, *, regular: bool, broken: bool) -> tuple[int, ...]:
        return 1, allocated, private, logical, allocated * bool(flags & _Flag.PURGEABLE), logical * bool(flags & _Flag.DATALESS), regular and not logical, broken

    @classmethod
    def over(cls, rows: Iterable[tuple[int, ...]], /) -> _Usage:
        return sum((cls(*map(sum, zip(*batch, strict=True))) for batch in batched(rows, 256)), start=cls())


class _File(msgspec.Struct, frozen=True, gc=False):
    path: str
    modified: int
    flags: int
    fileid: int
    links: int
    logical: int
    allocated: int
    private: int
    clone: int
    regular: bool
    broken: bool
    clone_links: int

    @property
    def parent(self) -> str:
        return self.path.rpartition("/")[0] or "/"

    @property
    def size(self) -> int:
        return max(self.allocated, self.logical)

    @property
    def stream(self) -> tuple[bool, int]:
        return (True, self.clone) if self.clone else (False, self.fileid)

    @property
    def usage(self) -> tuple[int, ...]:
        return _Usage.file(self.allocated, self.private, self.logical, self.flags, regular=self.regular, broken=self.broken)


class _Folder(msgspec.Struct, frozen=True, gc=False):
    path: str
    usage: _Usage = _Usage()
    subfolders: tuple[str, ...] = ()
    files: tuple[_File, ...] = ()
    linked: tuple[_File, ...] = ()
    clones: tuple[tuple[int, int, int, int], ...] = ()
    refused: tuple[tuple[str, int], ...] = ()


# --- [SERVICES] -------------------------------------------------------------------------


@cache
def _libc() -> ctypes.CDLL:
    libc, ci, vp = ctypes.CDLL(None, use_errno=True), ctypes.c_int, ctypes.c_void_p
    path, size, flags, attr_opts = ctypes.c_char_p, ctypes.c_size_t, ctypes.c_uint32, ctypes.c_ulong
    libc.getattrlistbulk.argtypes = ci, vp, vp, size, ctypes.c_uint64
    libc.getattrlist.argtypes = path, vp, vp, size, attr_opts
    libc.fgetattrlist.argtypes = libc.fsetattrlist.argtypes = ci, vp, vp, size, attr_opts
    libc.fclonefileat.argtypes = ci, ci, path, flags
    libc.fcopyfile.argtypes = ci, ci, vp, flags
    libc.renameatx_np.argtypes = ci, path, ci, path, flags
    libc.flistxattr.argtypes, libc.flistxattr.restype = (ci, vp, size, ci), ctypes.c_ssize_t
    libc.fgetxattr.argtypes, libc.fgetxattr.restype = (ci, path, vp, size, flags, ci), ctypes.c_ssize_t
    libc.acl_get_fd_np.argtypes, libc.acl_get_fd_np.restype = (ci, ci), vp
    libc.acl_free.argtypes = (vp,)
    libc.acl_size.argtypes, libc.acl_size.restype = (vp,), ctypes.c_ssize_t
    libc.acl_copy_ext.argtypes, libc.acl_copy_ext.restype = (vp, vp, ctypes.c_ssize_t), ctypes.c_ssize_t
    return libc


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [WALK]


async def _walk(root: str, floor: int, /) -> tuple[_Folder, ...]:
    folders, pending, bulk = list[_Folder](), Queue[str](), _libc().getattrlistbulk
    pending.put(root)

    def visit(buffer: ctypes.Array[ctypes.c_char], view: memoryview, path: str, /) -> None:
        prefix = f"{path.rstrip('/')}/"

        def named(position: int, offset: int, length: int, /) -> str:
            start = position + _NAME.size - 8 + offset
            return prefix + str(view[start : start + length - 1], "utf-8", "surrogateescape")

        def decoded(position: int, /) -> _File | str | tuple[str, int] | None:
            _, extended_attributes, error, offset, name_length = _NAME.unpack_from(view, position)
            match error:
                case 0:
                    attributes = position + _NAME.size
                case _:
                    return named(position, offset, name_length), int(error)
            modified, mode, flags, fileid = _OBJECT.unpack_from(view, attributes)
            data = attributes + _OBJECT.size
            match stat.S_ISDIR(mode):
                case True:
                    return None if _U32.unpack_from(view, data)[0] & 0x3 else named(position, offset, name_length)
                case False:
                    links, logical, allocated, private, clone, extended, refcount = _FILE.unpack_from(view, data)
            clone = clone if extended_attributes & _CLONE_ID else 0
            own = max(private, allocated * bool(not extended_attributes & _PRIVATE_SIZE or (flags & stat.UF_COMPRESSED and not extended & _Flag.SHARES_ALL_BLOCKS)))
            symlink, regular = stat.S_ISLNK(mode), stat.S_ISREG(mode)
            entry = named(position, offset, name_length) if links and (links > 1 or max(allocated, logical) >= floor or symlink) else ""
            broken = bool(entry) and symlink and not Path(entry).exists()
            clone_links = refcount if refcount > 1 and extended & _Flag.SHARES_ALL_BLOCKS else 0
            return _File(entry, modified, extended | flags << 32, fileid, links, logical, allocated, own, clone, regular, broken, clone_links)

        def read(fd: int | None, /) -> Option[tuple[_Folder, int | None]]:
            count = int(bulk(fd, _TREE_REQUEST, buffer, len(buffer), 0x28)) if fd is not None else 0
            match count:
                case 0:
                    return NOTHING
                case n if n < 0:
                    return Some((_Folder(path, refused=((path, ctypes.get_errno()),)), None))
                case _:
                    entries = tuple(map(decoded, accumulate(repeat(None, count - 1), lambda position, _: position + _U32.unpack_from(view, position)[0], initial=0)))
                    files = tuple(entry for entry in entries if isinstance(entry, _File))
                    return Some((
                        _Folder(
                            path,
                            _Usage.over(item.usage for item in files if item.links == 1),
                            tuple(entry for entry in entries if isinstance(entry, str)),
                            tuple(item for item in files if item.links == 1 and item.size >= floor),
                            tuple(item for item in files if item.links > 1),
                            tuple((item.clone, item.allocated - item.private, item.fileid, item.clone_links) for item in files if item.clone and item.flags & _Flag.MAY_SHARE_BLOCKS),
                            tuple(entry for entry in entries if entry is not None and not isinstance(entry, _File | str)),
                        ),
                        fd,
                    ))

        with ExitStack() as task:
            task.callback(pending.task_done)
            with ExitStack() as opened:
                match catch(opened.enter_context, exception=OSError)(_opened(path, None, _READ_FLAGS | os.O_DIRECTORY)):
                    case Error(error):
                        batches = (_Folder(path, refused=((path, error.errno or 0),)),)
                    case Ok(descriptor):
                        batches = tuple(Seq.unfold(read, descriptor))
            usage = sum((item.usage for item in batches), start=_Usage())
            subfolders = tuple(chain.from_iterable(item.subfolders for item in batches))
            linked = tuple(chain.from_iterable(item.linked for item in batches))
            refused = tuple(chain.from_iterable(item.refused for item in batches))
            folders.append(
                _Folder(
                    path,
                    msgspec.structs.replace(usage, empty_folders=int(not (subfolders or usage.files or linked or refused))),
                    subfolders,
                    tuple(chain.from_iterable(item.files for item in batches)),
                    linked,
                    tuple(chain.from_iterable(item.clones for item in batches)),
                    refused,
                )
            )
            consume(map(pending.put, subfolders))

    def stop(_: type[BaseException] | None, error: BaseException | None, __: TracebackType | None, /) -> bool:
        match error:
            case ShutDown():
                return True
            case BaseException():
                pending.shutdown(immediate=True)
            case None:
                pass
        return False

    def worker() -> None:
        with ExitStack() as worker_tasks:
            worker_tasks.push(stop)
            buffer = ctypes.create_string_buffer(1 << 18)
            view = memoryview(buffer).cast("B")
            consume(map(partial(visit, buffer, view), iter(pending.get, None)))

    async with anyio.create_task_group() as group:
        with ExitStack() as workers:
            workers.callback(pending.shutdown, immediate=True)
            consume(group.start_soon(anyio.to_thread.run_sync, worker) for _ in range(_WORKERS))
            await anyio.to_thread.run_sync(pending.join)
    return tuple(folders)


# --- [DUPLICATES]


def _redundant(group: tuple[_File, ...], /) -> int:
    return sum((allocated := {item.stream: item.allocated for item in group}).values()) - max(allocated.values())


@contextmanager
def _opened(path: str, directory: int | None = None, flags: int = _READ_FLAGS, /) -> Generator[int]:
    with ExitStack() as closing:
        descriptor = os.open(path, flags, dir_fd=directory)
        closing.callback(os.close, descriptor)
        yield descriptor


def _matches(entry: _File, current: os.stat_result, /) -> bool:
    return (
        stat.S_ISREG(current.st_mode)
        and current.st_ino == entry.fileid
        and current.st_nlink == entry.links
        and current.st_mtime_ns // 10**9 == entry.modified
        and not current.st_flags & stat.SF_DATALESS
    )


def _revision(current: os.stat_result, /) -> tuple[int, int, int, int, int]:
    return current.st_dev, current.st_ino, current.st_size, current.st_mtime_ns, current.st_ctime_ns


def _stable[T](read: Callable[[int], T], entry: _File, /) -> T | None:
    @catch(exception=OSError)
    def sampled() -> T | None:
        with _opened(entry.path) as descriptor:
            before = os.fstat(descriptor)
            value = read(descriptor) if _matches(entry, before) else None
            return value if _revision(os.fstat(descriptor)) == _revision(before) else None

    return sampled().default_value(None)


def _checked(result: int, /) -> int:
    match result:
        case unsuccessful if unsuccessful < 0:
            code = ctypes.get_errno()
            raise OSError(code, os.strerror(code))
        case _:
            return result


def _same_attribute(left: int, right: int, name: bytes, /) -> bool:
    read = _libc().fgetxattr

    def length(descriptor: int, /) -> int:
        value = read(descriptor, name, None, 0, 0, 0)
        return -1 if value < 0 and ctypes.get_errno() == errno.ENOATTR else _checked(value)

    size = length(left)
    match size == length(right), size > 0:
        case False, _:
            return False
        case True, False:
            return True
        case True, True:
            chunk = min(size, _HEAD) if name == _RESOURCE_FORK else size
            a, b = ctypes.create_string_buffer(chunk), ctypes.create_string_buffer(chunk)
            return all(
                _checked(read(left, name, a, count, offset, 0)) == count and _checked(read(right, name, b, count, offset, 0)) == count and a[:count] == b[:count]
                for offset in range(0, size, chunk)
                for count in (min(chunk, size - offset),)
            )


def _equal(left: int, right: int, /) -> bool:
    size = os.fstat(left).st_size
    return (
        size == os.fstat(right).st_size
        and all(len(block := os.pread(left, length, offset)) == length and block == os.pread(right, length, offset) for offset in range(0, size, _HEAD) for length in (min(_HEAD, size - offset),))
        and _same_attribute(left, right, _RESOURCE_FORK)
    )


def _confirmed(group: tuple[_File, ...], /) -> tuple[tuple[_File, ...], ...]:
    def selected(pending: tuple[_File, ...], /) -> Option[tuple[tuple[_File, ...], tuple[_File, ...]]]:
        match pending:
            case ():
                return NOTHING
            case _:
                first, rest = pending[0], pending[1:]
                compared = _stable(lambda source: tuple((entry, _stable(partial(_equal, source), entry)) for entry in rest), first)
                return Some(((), rest) if compared is None else ((first, *(entry for entry, equal in compared if equal is True)), tuple(entry for entry, equal in compared if equal is False)))

    return tuple(matching for matching in Seq.unfold(selected, group) if len({item.stream for item in matching}) > 1)


async def _duplicates(files: Iterable[_File], /) -> tuple[tuple[tuple[_File, ...], ...], int]:
    def grouped(items: Iterable[_File], digests: dict[tuple[bool, int], bytes], /) -> tuple[tuple[_File, ...], ...]:
        buckets = map_reduce(items, keyfunc=lambda item: (item.logical, digests.get(item.stream, b"")))
        return tuple(tuple(sorted(group, key=lambda item: item.path)) for group in buckets.values() if len({item.stream for item in group}) > 1)

    async def mapped[T, R](work: Callable[[T], R], items: Iterable[T]) -> tuple[R, ...]:
        async def apply(item: T) -> R:
            return await anyio.to_thread.run_sync(work, item)

        return tuple(chain.from_iterable([await anyio.amap(apply, chunk) for chunk in batched(items, _WORKERS)]))

    async def refined(head: int | None, groups: tuple[tuple[_File, ...], ...], /) -> tuple[tuple[tuple[_File, ...], ...], int]:
        def hashed(descriptor: int, /) -> bytes:
            with os.fdopen(descriptor, "rb", closefd=False) as stream:
                return hashlib.file_digest(stream, xxhash.xxh3_128).digest() if head is None else xxhash.xxh3_128(stream.read(head)).digest()

        def digest(entries: Sequence[_File], /) -> tuple[tuple[bool, int], bytes]:
            return entries[0].stream, next(filter(None, (_stable(hashed, item) for item in entries)), b"")

        streams = map_reduce(chain.from_iterable(groups), keyfunc=lambda item: item.stream)
        digests = dict(await mapped(digest, streams.values()))
        return grouped((item for item in chain.from_iterable(groups) if digests[item.stream]), digests), sum(not digest for digest in digests.values())

    candidates = grouped((item for item in files if item.regular and item.logical and not item.flags & _Flag.DATALESS), {})
    leading, head_unread = await refined(_HEAD, candidates)
    short, long = partition(lambda group: group[0].logical > _HEAD, leading)
    full, tail_unread = await refined(None, tuple(long))
    matches = chain.from_iterable(await mapped(_confirmed, chain(short, full)))
    return tuple(sorted(matches, key=lambda group: (-_redundant(group), group[0].path))), head_unread + tail_unread


# --- [REPORT]


def _row(reference: str, sized: _Usage | _File | None = None, /, **fields: int | str) -> str:
    sizes = {} if sized is None else {"allocated": _Bytes(sized.allocated), "private": _Bytes(sized.private), "logical": _Bytes(sized.logical)}
    return " ".join((reference, *(f"{label}={value!s}" for label, value in (sizes | fields).items() if value)))


# --- [CLONES]


def _acl(descriptor: int, /) -> bytes:
    libc = _libc()
    match libc.acl_get_fd_np(descriptor, _ACL_TYPE_EXTENDED):
        case None:
            match ctypes.get_errno():
                case errno.ENOENT | errno.ENOATTR:
                    return b""
                case code:
                    raise OSError(code, os.strerror(code))
        case acl:
            with ExitStack() as closing:
                closing.callback(libc.acl_free, acl)
                size = _checked(libc.acl_size(acl))
                buffer = ctypes.create_string_buffer(size)
                _checked(libc.acl_copy_ext(buffer, acl, size))
                return buffer.raw


def _attributes(descriptor: int, /) -> frozenset[bytes]:
    read = _libc().flistxattr
    match _checked(read(descriptor, None, 0, 0)):
        case 0:
            return frozenset()
        case size:
            buffer = ctypes.create_string_buffer(size)
            received = _checked(read(descriptor, buffer, size, 0))
            return frozenset(buffer.raw[:received].split(b"\0")[:-1])


def _birth(descriptor: int, /) -> bytes:
    buffer = ctypes.create_string_buffer(20)
    _checked(_libc().fgetattrlist(descriptor, _BIRTH_REQUEST, buffer, len(buffer), 0))
    return buffer.raw[4:]


def _discard_stage(directory: int, created: os.stat_result, /) -> None:
    match catch(os.stat, exception=FileNotFoundError)("file", dir_fd=directory, follow_symlinks=False):
        case Ok(current) if (current.st_dev, current.st_ino) == (created.st_dev, created.st_ino):
            os.unlink("file", dir_fd=directory)


@catch(exception=OSError)
def _clone_file(kept: _File, item: _File, /) -> None:
    libc, name = _libc(), Path(item.path).name
    encoded = os.fsencode(name)
    with _opened(kept.path) as source, _opened(item.parent, None, _READ_FLAGS | os.O_DIRECTORY) as parent, _opened(name, parent) as original:
        fcntl.flock(original, fcntl.LOCK_EX | fcntl.LOCK_NB)
        before, source_info = os.fstat(original), os.fstat(source)
        match _matches(kept, source_info) and _matches(item, before) and not (before.st_flags | source_info.st_flags) & _HELD_FLAGS:
            case False:
                raise OSError("clone source or destination changed since the walk")
            case _:
                pass
        stage = f".clone-{secrets.token_hex(16)}"
        os.mkdir(stage, 0o700, dir_fd=parent)

        def fields(info: os.stat_result, /) -> tuple[int, ...]:
            return info.st_uid, info.st_gid, info.st_mode, info.st_flags, info.st_atime_ns, info.st_mtime_ns

        @catch(exception=OSError)
        def cloned() -> None:
            with _opened(stage, parent, _READ_FLAGS | os.O_DIRECTORY) as directory, ExitStack() as discard:
                _checked(libc.fclonefileat(source, directory, b"file", 0))
                discard.callback(_discard_stage, directory, os.stat("file", dir_fd=directory, follow_symlinks=False))
                staged = discard.enter_context(_opened("file", directory, os.O_RDWR | os.O_NOFOLLOW_ANY))
                match _equal(staged, original):
                    case False:
                        raise OSError("clone source and destination differ")
                    case _:
                        pass
                birth = _birth(original)
                _checked(libc.fcopyfile(original, staged, None, _COPYFILE_METADATA))
                times = birth + struct.pack("<qqqq", *divmod(before.st_mtime_ns, 10**9), *divmod(before.st_atime_ns, 10**9))
                _checked(libc.fsetattrlist(staged, _TIMES_REQUEST, times, len(times), 0))
                match (
                    fields(before) == fields(os.fstat(staged))
                    and birth == _birth(staged)
                    and _acl(original) == _acl(staged)
                    and (attributes := _attributes(original)) == _attributes(staged)
                    and all(_same_attribute(original, staged, attribute) for attribute in attributes)
                ):
                    case False:
                        raise OSError("clone could not preserve destination metadata")
                    case _:
                        pass
                restored, current = os.fstat(staged), os.stat(name, dir_fd=parent, follow_symlinks=False)
                match _revision(current) == _revision(before) and current.st_nlink == 1:
                    case False:
                        raise OSError("clone destination changed during preparation")
                    case _:
                        pass
                _checked(libc.renameatx_np(directory, b"file", parent, encoded, _RENAME_SWAP))
                displaced = os.stat("file", dir_fd=directory, follow_symlinks=False)
                match _revision(displaced)[:-1] == _revision(before)[:-1] and displaced.st_nlink == 1:
                    case True:
                        os.unlink("file", dir_fd=directory)
                    case False:
                        published = os.stat(name, dir_fd=parent, follow_symlinks=False)
                        match _revision(published)[:-1] == _revision(restored)[:-1] and published.st_nlink == 1:
                            case True:
                                _checked(libc.renameatx_np(directory, b"file", parent, encoded, _RENAME_SWAP))
                            case _:
                                pass
                        raise OSError("clone destination changed during exchange")

        match cloned(), catch(os.rmdir, exception=OSError)(stage, dir_fd=parent):
            case Error(error), Error():
                raise OSError(f"{error}. Inspect {Path(item.parent) / stage} for preserved files") from error
            case (Error(error), _) | (_, Error(error)):
                raise error
            case Ok(), Ok():
                return


# --- [COMPOSITION] ----------------------------------------------------------------------


def main(argv: Sequence[str] | None = None, /) -> int:
    """Report a tree, or clone its duplicates on APFS."""
    parser = argparse.ArgumentParser(description=main.__doc__)
    parser.add_argument("target", nargs="?", default="/System/Volumes/Data", help="Folder to walk.")
    parser.add_argument("floor", nargs="?", type=_Bytes.parse, default=_Bytes(_HEAD), help="Smallest file of the files and duplicates rows and of a clone.")
    parser.add_argument("--clone", action=argparse.BooleanOptionalAction, default=False, help="Clone single-link copies outside hidden, Library, and package folders from one kept file.")
    args = parser.parse_args(argv)
    consume(_libc().setiopolicy_np(policy, 0, 1) for policy in (2, 3, 5))
    floor, root, started = args.floor, os.path.realpath(args.target), time.monotonic()
    folders, seconds = anyio.run(_walk, root, floor), time.monotonic() - started
    linked = tuple(tuple(links) for _, links in groupby(sorted(chain.from_iterable(folder.linked for folder in folders), key=lambda item: (item.fileid, item.path)), key=lambda item: item.fileid))
    files = (*chain.from_iterable(folder.files for folder in folders), *(links[0] for links in linked if links[0].size >= floor))
    groups, unread = anyio.run(_duplicates, files)
    status, relative = int(any(path == root for path, _ in folders[0].refused)), partial(os.path.relpath, start=root)
    match args.clone:
        case True:
            sys.stdout.write(f"{_row(f'clone: {root}', groups=len(groups), unread=unread)}\n")
            cf, vp = ctypes.CDLL("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation"), ctypes.c_void_p
            cf.CFURLCreateFromFileSystemRepresentation.argtypes, cf.CFURLCreateFromFileSystemRepresentation.restype = (vp, ctypes.c_char_p, ctypes.c_long, ctypes.c_uint8), vp
            cf.CFURLCopyResourcePropertyForKey.argtypes, cf.CFURLCopyResourcePropertyForKey.restype, cf.CFRelease.argtypes = (vp, vp, ctypes.POINTER(vp), vp), ctypes.c_bool, (vp,)
            key, cf_true = vp.in_dll(cf, "kCFURLIsPackageKey"), vp.in_dll(cf, "kCFBooleanTrue")

            @cache
            def is_package(path: Path, /) -> bool:
                encoded, value = os.fsencode(path), ctypes.c_void_p()
                url = cf.CFURLCreateFromFileSystemRepresentation(None, encoded, len(encoded), 1)
                with ExitStack() as closing:
                    closing.callback(lambda: consume(map(cf.CFRelease, filter(None, (url, value.value)))))
                    return url is None or not cf.CFURLCopyResourcePropertyForKey(url, key, ctypes.byref(value), None) or value.value == cf_true.value

            def clone_group(group: tuple[_File, ...], /) -> int:
                movable = tuple(
                    item
                    for item in group
                    if item.links == 1 and not item.flags >> 32 & _HELD_FLAGS
                    for path in (Path(item.path),)
                    if not any(part.startswith(".") or part == "Library" for part in path.parts) and not any(map(is_package, path.parents))
                )
                kept = next(iter(movable), group[0])
                copies = tuple(item for item in movable if item.stream != kept.stream)
                row = partial(_row, f"  {relative(kept.path)}", size=_Bytes(kept.logical), copies=len(copies), held=len(group) - len(movable) - (kept not in movable))
                free = shutil.disk_usage(root).free if copies else 0
                errors = tuple((relative(item.path), result.error) for item in copies if isinstance(result := _clone_file(kept, item), Error))
                sys.stdout.write(f"{row(cloned=len(copies) - len(errors), freed=_Bytes(shutil.disk_usage(root).free - free), status=int(bool(errors))) if copies else row()}\n")
                sys.stdout.writelines(f"    {path}: {error}\n" for path, error in errors)
                return int(bool(errors))

            return max(map(clone_group, groups), default=status) | status
        case _:
            link_places = {links[0].fileid: os.path.commonpath(item.parent for item in links) if len(links) == max(item.links for item in links) else None for links in linked}
            clones = map_reduce(((folder.path, clone) for folder in folders for clone in folder.clones), keyfunc=lambda entry: entry[1][0])
            shared = {clone: max(value for _, (_, value, _, _) in entries) for clone, entries in clones.items()}
            members = ((clone, {fileid: (refcount, link_places.get(fileid, path)) for path, (_, _, fileid, refcount) in entries if refcount}) for clone, entries in clones.items())
            whole_clones = {
                clone: os.path.commonpath(paths)
                for clone, held in members
                if len(held) == max((refcount for refcount, _ in held.values()), default=-1) and len(paths := tuple(path for _, path in held.values() if path is not None)) == len(held)
            }
            added = map_reduce(
                chain(
                    ((first.parent, _Usage.over((first.usage,)) + _Usage(private=-first.private)) for first, *_ in linked),
                    ((place, _Usage(private=first.private)) for first, *_ in linked if (place := link_places[first.fileid]) is not None),
                    ((path, _Usage(private=shared[clone])) for clone, path in whole_clones.items()),
                ),
                keyfunc=lambda row: row[0],
                valuefunc=lambda row: row[1],
                reducefunc=lambda rows: sum(rows, start=_Usage()),
            )

            def measured(totals: Map[str, _Usage], folder: _Folder, /) -> Map[str, _Usage]:
                return totals.add(folder.path, sum((totals[path] for path in folder.subfolders), start=folder.usage + added.get(folder.path, _Usage())))

            totals = reduce(measured, reversed(folders), Map.empty())

            def ranked(measure: Callable[[_Usage], int], /) -> tuple[tuple[str, _Usage], ...]:
                scores = ((measure(totals[f.path]) - max((measure(totals[p]) for p in f.subfolders), default=0), f.path) for f in folders[1:])
                return tuple((p, totals[p]) for p in sorted(p for _, p in heapq.nlargest(_TOP, (s for s in scores if s[0] > 0))))

            whole, refused = totals[root], sorted(chain.from_iterable(folder.refused for folder in folders))
            physical = whole.private + sum(value for clone, value in shared.items() if clone not in whole_clones) + sum(links[0].private for links in linked if link_places[links[0].fileid] is None)
            get, enc, buf = _libc().getattrlist, os.fsencode(root), ctypes.create_string_buffer(12)
            mounted = not get(enc, struct.pack("<HHIIIII", 5, 0, 0, 0, 0x4, 0, 0), buf, 8, 0) and (m := struct.unpack_from("<II", buf))[0] >= 8 and m[1] & 0x1
            length, used = struct.unpack_from("<Iq", buf) if mounted and not get(enc, struct.pack("<HHIIIII", 5, 0, 0, 0x80800000, 0, 0, 0), buf, 12, 0) else (0, 0)
            codes = Counter(errno.errorcode.get(code, str(code)) for _, code in refused)
            top_folders, litter = ranked(lambda usage: usage.allocated), ranked(lambda usage: usage.empty_files + usage.empty_folders + usage.broken_links)
            sys.stdout.writelines(
                f"{line}\n"
                for line in chain(
                    (
                        _row(
                            f"usage: {root}",
                            whole,
                            physical=_Bytes(physical),
                            purgeable=_Bytes(whole.purgeable),
                            dataless=_Bytes(whole.dataless),
                            folders=len(folders),
                            files=whole.files,
                            unread=unread,
                            seconds=f"{seconds:.1f}",
                        ),
                    ),
                    (_row("volume:", used=_Bytes(used), gap=_Bytes(used - physical)),) if length >= 12 and used > 0 else (),
                    (
                        _row(f"refused: {len(refused)}", **codes, rerun=f"`{shlex.join(('sudo', '-H', sys.executable, *sys.argv))}`" if codes["EACCES"] else ""),
                        *(_row(f"  {relative(path)}", code=errno.errorcode.get(code, str(code))) for path, code in refused[:_TOP]),
                    )
                    if refused
                    else (),
                    (f"folders: {len(top_folders)} of {len(folders)}", *(_row(f"  {relative(path)}", usage) for path, usage in top_folders)) if top_folders else (),
                    (
                        f"files: {min(_TOP, len(files))} of {whole.files}",
                        *(
                            _row(f"  {relative(f.path)}", f, modified=f"{datetime.fromtimestamp(f.modified).astimezone():%F}", flags=",".join(f"{fl.name}".lower() for fl in _Flag(f.flags)))
                            for f in heapq.nlargest(_TOP, files, key=lambda f: f.allocated)
                        ),
                    )
                    if files
                    else (),
                    (
                        _row(f"duplicates: {min(_TOP, len(groups))} of {len(groups)}", redundant=_Bytes(sum(map(_redundant, groups))), floor=floor),
                        *(
                            line
                            for group in groups[:_TOP]
                            for streams in ({stream: index for index, stream in enumerate(dict.fromkeys(item.stream for item in group), 1)},)
                            for line in (
                                _row(f"  {relative(group[0].path)}", size=_Bytes(group[0].logical), copies=len(group), streams=len(streams), redundant=_Bytes(_redundant(group))),
                                *(_row(f"    {relative(item.path)}", stream=streams[item.stream]) for item in group[1:]),
                            )
                        ),
                    )
                    if groups
                    else (),
                    (
                        _row(f"litter: {len(litter)} of {len(folders)}", empty_files=whole.empty_files, empty_folders=whole.empty_folders, broken_links=whole.broken_links),
                        *(_row(f"  {relative(path)}", empty_files=usage.empty_files, empty_folders=usage.empty_folders, broken_links=usage.broken_links) for path, usage in litter),
                    )
                    if litter
                    else (),
                )
            )
            return status


if __name__ == "__main__":
    sys.exit(main())

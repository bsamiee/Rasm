#!/usr/bin/env -S uv run --locked --script
# /// script
# requires-python = ">=3.15"
# dependencies = ["msgspec", "xxhash"]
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

from contextlib import contextmanager
from enum import CONFORM, IntFlag
from functools import cache, partial
import os
import stat
import struct
import sys
from typing import override
lazy import argparse
lazy from collections import Counter, defaultdict
lazy from collections.abc import Callable, Generator, Iterable, Iterator, Sequence
lazy import ctypes
lazy from datetime import datetime
lazy import errno
lazy import fcntl
lazy import hashlib
lazy import heapq
lazy from itertools import batched, chain, groupby
lazy from pathlib import Path
lazy import queue
lazy import re
lazy import secrets
lazy import shlex
lazy import shutil
lazy from threading import Lock, Thread
lazy import time

import msgspec
lazy import xxhash

if sys.platform != "darwin":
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
        if (hit := re.fullmatch(r"\s*(\d*\.?\d+)\s*(?:([kmgtpe])(ib|b)?|b)?\s*", raw, re.IGNORECASE)) is None:
            raise argparse.ArgumentTypeError(f"invalid byte size: {raw!r}")
        scalar, prefix, unit = hit.groups()
        scale = (1024 if unit and len(unit) == 2 else 1000) ** ("kmgtpe".index(prefix.lower()) + 1) if prefix else 1
        whole, _, fraction = scalar.partition(".")
        try:
            return cls(int(whole + fraction) * scale // 10 ** len(fraction))
        except ValueError:
            raise argparse.ArgumentTypeError(f"byte size overflow: {raw!r}") from None

    @override
    def __str__(self) -> str:
        return f"{self / (1 << (s * 10)):.1f}{('B', 'KiB', 'MiB', 'GiB', 'TiB', 'PiB', 'EiB')[s]}" if (s := min(max(abs(self).bit_length() - 1, 0) // 10, 6)) else f"{self:d}B"


# --- [CONSTANTS] ------------------------------------------------------------------------

_TOP, _WORKERS, _HEAD = 40, 4, 1 << 20
_TREE_REQUEST = struct.pack("<HHIIIII", 5, 0, 0xA2060401, 0, 0x4, 0x7, 0x1308)
_NAME, _OBJECT, _MOUNT, _FILE = map(struct.Struct, ("<I16xIIiI", "<q8xIIQ", "<I", "<IqqqQQI"))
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
        return 1, allocated, private, logical, allocated * bool(flags & int(_Flag.PURGEABLE)), logical * bool(flags & int(_Flag.DATALESS)), regular and not logical, broken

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


def _folder(floor: int, buffer: ctypes.Array[ctypes.c_char], view: memoryview, path: str, /) -> _Folder:
    try:
        descriptor = os.open(path, _READ_FLAGS | os.O_DIRECTORY)
    except OSError as error:
        return _Folder(path, refused=((path, error.errno or 0),))
    subfolders, kept, linked, clones, refused = list[str](), list[_File](), list[_File](), list[tuple[int, int, int, int]](), list[tuple[str, int]]()

    prefix = f"{path.rstrip('/')}/"

    def batch(count: int, /) -> Iterator[tuple[int, ...]]:
        position = 0
        for _ in range(count):
            length, extended_attributes, error, offset, name_length = _NAME.unpack_from(view, position)
            start = position + _NAME.size - 8 + offset
            attributes = position + _NAME.size
            position += length
            if error:
                refused.append((prefix + str(view[start : start + name_length - 1], "utf-8", "surrogateescape"), error))
                continue
            modified, mode, flags, fileid = _OBJECT.unpack_from(view, attributes)
            data = attributes + _OBJECT.size
            if stat.S_ISDIR(mode):
                if not _MOUNT.unpack_from(view, data)[0] & 0x3:
                    subfolders.append(prefix + str(view[start : start + name_length - 1], "utf-8", "surrogateescape"))
                continue
            links, logical, allocated, private, clone, extended, refcount = _FILE.unpack_from(view, data)
            clone = clone if extended_attributes & _CLONE_ID else 0
            own = max(private, allocated * bool(not extended_attributes & _PRIVATE_SIZE or (flags & stat.UF_COMPRESSED and not extended & _Flag.SHARES_ALL_BLOCKS)))
            if clone and extended & _Flag.MAY_SHARE_BLOCKS:
                clones.append((clone, allocated - own, fileid, refcount if refcount > 1 and extended & _Flag.SHARES_ALL_BLOCKS else 0))
            if not links:
                continue
            symlink, regular = stat.S_ISLNK(mode), stat.S_ISREG(mode)
            retain = links > 1 or max(allocated, logical) >= floor
            entry = prefix + str(view[start : start + name_length - 1], "utf-8", "surrogateescape") if retain or symlink else ""
            broken, flags = symlink and not Path(entry).exists(), extended | flags << 32
            if retain:
                (linked if links > 1 else kept).append(_File(entry, modified, flags, fileid, links, logical, allocated, own, clone, regular, broken))
            if links == 1:
                yield _Usage.file(allocated, own, logical, flags, regular=regular, broken=broken)

    def singles() -> Iterator[tuple[int, ...]]:
        bulk = _libc().getattrlistbulk
        while (count := int(bulk(descriptor, _TREE_REQUEST, buffer, len(buffer), 0x28))) > 0:
            yield from batch(count)
        if count < 0:
            refused.append((path, ctypes.get_errno()))

    try:
        usage = _Usage.over(singles())
    finally:
        os.close(descriptor)
    empty_folders = int(not (subfolders or usage.files or linked or refused))
    return _Folder(path, msgspec.structs.replace(usage, empty_folders=empty_folders), tuple(subfolders), tuple(kept), tuple(linked), tuple(clones), tuple(refused))


def _walk(root: str, floor: int, /) -> tuple[_Folder, ...]:
    folders, pending, errors = list[_Folder](), queue.Queue[str](), list[BaseException]()

    def worker() -> None:
        try:
            buffer = ctypes.create_string_buffer(1 << 18)
            view = memoryview(buffer).cast("B")
            while True:
                path = pending.get()
                try:
                    folders.append(folder := _folder(floor, buffer, view, path))
                    for subfolder in folder.subfolders:
                        pending.put(subfolder)
                finally:
                    pending.task_done()
        except queue.ShutDown:
            return
        except BaseException as error:
            errors.append(error)
            pending.shutdown(immediate=True)
            raise

    pending.put(root)
    workers = tuple(Thread(target=worker) for _ in range(_WORKERS))
    for thread in workers:
        thread.start()
    try:
        pending.join()
    finally:
        pending.shutdown(immediate=True)
        for thread in workers:
            thread.join()
    if errors:
        raise BaseExceptionGroup("walk workers failed", errors)
    return tuple(folders)


# --- [DUPLICATES]


def _redundant(group: tuple[_File, ...], /) -> int:
    return sum((allocated := {item.stream: item.allocated for item in group}).values()) - max(allocated.values())


@contextmanager
def _opened(path: str, directory: int | None = None, flags: int = _READ_FLAGS, /) -> Generator[int]:
    descriptor = os.open(path, flags, dir_fd=directory)
    try:
        yield descriptor
    finally:
        os.close(descriptor)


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


def _digest(head: int | None, entry: _File, /) -> bytes:
    try:
        with _opened(entry.path) as descriptor:
            before = os.fstat(descriptor)
            if not _matches(entry, before):
                return b""
            with os.fdopen(descriptor, "rb", closefd=False) as stream:
                digest = hashlib.file_digest(stream, xxhash.xxh3_128).digest() if head is None else xxhash.xxh3_128(stream.read(head)).digest()
            return digest if _revision(os.fstat(descriptor)) == _revision(before) else b""
    except OSError:
        return b""


def _equal(left: int, right: int, /) -> bool:
    size = os.fstat(left).st_size
    return size == os.fstat(right).st_size and all(
        len(block := os.pread(left, length, offset)) == length and block == os.pread(right, length, offset) for offset in range(0, size, _HEAD) for length in (min(_HEAD, size - offset),)
    )


def _checked(result: int, /) -> int:
    if result < 0:
        code = ctypes.get_errno()
        raise OSError(code, os.strerror(code))
    return result


def _same_attribute(left: int, right: int, name: bytes, /) -> bool:
    read = _libc().fgetxattr

    def length(descriptor: int, /) -> int:
        value = read(descriptor, name, None, 0, 0, 0)
        return -1 if value < 0 and ctypes.get_errno() == errno.ENOATTR else _checked(value)

    size = length(left)
    if size != length(right):
        return False
    if size <= 0:
        return True
    chunk = min(size, _HEAD) if name == _RESOURCE_FORK else size
    a, b = ctypes.create_string_buffer(chunk), ctypes.create_string_buffer(chunk)
    return all(
        _checked(read(left, name, a, count, offset, 0)) == count and _checked(read(right, name, b, count, offset, 0)) == count and a[:count] == b[:count]
        for offset in range(0, size, chunk)
        for count in (min(chunk, size - offset),)
    )


def _compare(source: int, entry: _File, /) -> bool | None:
    try:
        with _opened(entry.path) as copy:
            before = os.fstat(copy)
            if not _matches(entry, before):
                return None
            equal = _equal(source, copy) and _same_attribute(source, copy, _RESOURCE_FORK)
            return equal if _revision(os.fstat(copy)) == _revision(before) else None
    except OSError:
        return None


def _partition(first: _File, pending: Sequence[_File], /) -> tuple[tuple[_File, ...], tuple[_File, ...]]:
    try:
        with _opened(first.path) as source:
            before = os.fstat(source)
            if not _matches(first, before):
                return (), tuple(pending)
            compared = tuple((entry, _compare(source, entry)) for entry in pending)
            if _revision(os.fstat(source)) != _revision(before):
                return (), tuple(pending)
    except OSError:
        return (), tuple(pending)
    return (first, *(entry for entry, equal in compared if equal is True)), tuple(entry for entry, equal in compared if equal is False)


def _confirmed(group: tuple[_File, ...], /) -> tuple[tuple[_File, ...], ...]:
    groups = list[tuple[_File, ...]]()
    pending = group
    while pending:
        matching, pending = _partition(pending[0], pending[1:])
        if len({item.stream for item in matching}) > 1:
            groups.append(matching)
    return tuple(groups)


def _parallel[T, R](transform: Callable[[T], R], items: Iterable[T], /) -> tuple[R, ...]:
    pending, lock, results, errors = iter(items), Lock(), list[R](), list[BaseException]()

    def worker() -> None:
        try:
            while True:
                with lock:
                    item = next(pending)
                results.append(transform(item))
        except StopIteration:
            return
        except BaseException as error:
            errors.append(error)
            raise

    workers = tuple(Thread(target=worker) for _ in range(_WORKERS))
    for thread in workers:
        thread.start()
    for thread in workers:
        thread.join()
    if errors:
        raise BaseExceptionGroup("duplicate workers failed", errors)
    return tuple(results)


def _duplicates(files: Iterable[_File], /) -> tuple[tuple[tuple[_File, ...], ...], int]:
    def grouped(items: Iterable[_File], digests: dict[tuple[bool, int], bytes], /) -> tuple[tuple[_File, ...], ...]:
        buckets = defaultdict[tuple[int, bytes], list[_File]](list)
        for item in items:
            buckets[item.logical, digests.get(item.stream, b"")].append(item)
        return tuple(tuple(sorted(group, key=lambda item: item.path)) for group in buckets.values() if len({item.stream for item in group}) > 1)

    groups = grouped((item for item in files if item.regular and item.logical and not item.flags & _Flag.DATALESS), {})
    confirmed, unread = tuple[tuple[_File, ...], ...](), 0
    for head in (_HEAD, None):
        streams = defaultdict[tuple[bool, int], list[_File]](list)
        for item in chain.from_iterable(groups):
            streams[item.stream].append(item)
        digests = dict(_parallel(lambda entries: (entries[0].stream, next((digest for item in entries if (digest := _digest(head, item))), b"")), streams.values()))
        unread += sum(not digest for digest in digests.values())
        groups = grouped((item for item in chain.from_iterable(groups) if digests[item.stream]), digests)
        if head is not None:
            confirmed, groups = tuple(group for group in groups if group[0].logical <= head), tuple(group for group in groups if group[0].logical > head)
    matches = chain.from_iterable(_parallel(_confirmed, (*confirmed, *groups)))
    return tuple(sorted(matches, key=lambda group: (-_redundant(group), group[0].path))), unread


# --- [REPORT]


def _row(reference: str, sized: _Usage | _File | None = None, /, **fields: int | str) -> str:
    sizes = {} if sized is None else {"allocated": _Bytes(sized.allocated), "private": _Bytes(sized.private), "logical": _Bytes(sized.logical)}
    return " ".join((reference, *(f"{label}={value!s}" for label, value in (sizes | fields).items() if value)))


def _report(
    root: str, floor: _Bytes, folders: Sequence[_Folder], linked: Sequence[tuple[_File, ...]], files: tuple[_File, ...], groups: Sequence[tuple[_File, ...]], /, **read: int | str
) -> Iterator[str]:
    added = defaultdict[str, _Usage](_Usage)
    link_places: dict[int, str | None] = {}
    for links in linked:
        first = links[0]
        added[first.parent] += _Usage.over((first.usage,)) + _Usage(private=-first.private)
        place = os.path.commonpath(item.parent for item in links) if len(links) == max(item.links for item in links) else None
        link_places[first.fileid] = place
        if place is not None:
            added[place] += _Usage(private=first.private)
    shared, members, totals = dict[int, int](), defaultdict[int, dict[int, tuple[int, str | None]]](dict), dict[str, _Usage]()
    for folder, (clone, value, fileid, refcount) in ((f, c) for f in folders for c in f.clones):
        shared[clone] = max(value, shared.get(clone, value))
        if refcount:
            members[clone][fileid] = refcount, link_places.get(fileid, folder.path)
    whole_clones = {
        clone: os.path.commonpath(paths)
        for clone, held in members.items()
        if len(held) == max(refcount for refcount, _ in held.values()) and len(paths := tuple(path for _, path in held.values() if path is not None)) == len(held)
    }
    for clone, path in whole_clones.items():
        added[path] += _Usage(private=shared[clone])
    for folder in reversed(folders):
        totals[folder.path] = sum((totals[p] for p in folder.subfolders), start=folder.usage + added.get(folder.path, _Usage()))

    def ranked(measure: Callable[[_Usage], int], /) -> tuple[tuple[str, _Usage], ...]:
        scores = ((measure(totals[f.path]) - max((measure(totals[p]) for p in f.subfolders), default=0), f.path) for f in folders[1:])
        return tuple((p, totals[p]) for p in sorted(p for _, p in heapq.nlargest(_TOP, (s for s in scores if s[0] > 0))))

    whole = totals[root]
    physical = whole.private + sum(value for clone, value in shared.items() if clone not in whole_clones) + sum(links[0].private for links in linked if link_places[links[0].fileid] is None)
    refused, relative = sorted([*folder.refused for folder in folders]), partial(os.path.relpath, start=root)
    yield _row(f"usage: {root}", whole, physical=_Bytes(physical), purgeable=_Bytes(whole.purgeable), dataless=_Bytes(whole.dataless), folders=len(folders), files=whole.files, **read)
    get, enc, buf = _libc().getattrlist, os.fsencode(root), ctypes.create_string_buffer(12)
    is_mnt = not get(enc, struct.pack("<HHIIIII", 5, 0, 0, 0, 0x4, 0, 0), buf, 8, 0) and (m := struct.unpack_from("<II", buf))[0] >= 8 and m[1] & 0x1
    if is_mnt and not get(enc, struct.pack("<HHIIIII", 5, 0, 0, 0x80800000, 0, 0, 0), buf, 12, 0) and (v := struct.unpack_from("<Iq", buf))[0] >= 12 and v[1] > 0:
        yield _row("volume:", used=_Bytes(v[1]), gap=_Bytes(v[1] - physical))
    if refused:
        codes = Counter(errno.errorcode.get(code, str(code)) for _, code in refused)
        yield _row(f"refused: {len(refused)}", **codes, rerun=f"`{shlex.join(('sudo', '-H', sys.executable, *sys.argv))}`" if codes["EACCES"] else "")
        yield from (_row(f"  {relative(path)}", code=errno.errorcode.get(code, str(code))) for path, code in refused[:_TOP])
    if top_folders := ranked(lambda usage: usage.allocated):
        yield f"folders: {len(top_folders)} of {len(folders)}"
        yield from (_row(f"  {relative(path)}", usage) for path, usage in top_folders)
    if files:
        yield f"files: {min(_TOP, len(files))} of {whole.files}"
        top = heapq.nlargest(_TOP, files, key=lambda f: f.allocated)
        yield from (_row(f"  {relative(f.path)}", f, modified=f"{datetime.fromtimestamp(f.modified).astimezone():%F}", flags=",".join(f"{fl.name}".lower() for fl in _Flag(f.flags))) for f in top)
    if groups:
        yield _row(f"duplicates: {min(_TOP, len(groups))} of {len(groups)}", redundant=_Bytes(sum(map(_redundant, groups))), floor=floor)
        for group in groups[:_TOP]:
            streams = {stream: idx for idx, stream in enumerate(dict.fromkeys(item.stream for item in group), 1)}
            yield _row(f"  {relative(group[0].path)}", size=_Bytes(group[0].logical), copies=len(group), streams=len(streams), redundant=_Bytes(_redundant(group)))
            yield from (_row(f"    {relative(item.path)}", stream=streams[item.stream]) for item in group[1:])
    if litter := ranked(lambda usage: usage.empty_files + usage.empty_folders + usage.broken_links):
        yield _row(f"litter: {len(litter)} of {len(folders)}", empty_files=whole.empty_files, empty_folders=whole.empty_folders, broken_links=whole.broken_links)
        yield from (_row(f"  {relative(path)}", empty_files=usage.empty_files, empty_folders=usage.empty_folders, broken_links=usage.broken_links) for path, usage in litter)


# --- [CLONES]


def _acl(descriptor: int, /) -> bytes:
    libc = _libc()
    if not (acl := libc.acl_get_fd_np(descriptor, _ACL_TYPE_EXTENDED)):
        if ctypes.get_errno() in {errno.ENOENT, errno.ENOATTR}:
            return b""
        _checked(-1)
    try:
        size = _checked(libc.acl_size(acl))
        buffer = ctypes.create_string_buffer(size)
        _checked(libc.acl_copy_ext(buffer, acl, size))
        return buffer.raw
    finally:
        libc.acl_free(acl)


def _attributes(descriptor: int, /) -> frozenset[bytes]:
    read = _libc().flistxattr
    size = _checked(read(descriptor, None, 0, 0))
    if not size:
        return frozenset()
    buffer = ctypes.create_string_buffer(size)
    received = _checked(read(descriptor, buffer, size, 0))
    return frozenset(buffer.raw[:received].split(b"\0")[:-1])


def _birth(descriptor: int, /) -> bytes:
    buffer = ctypes.create_string_buffer(20)
    _checked(_libc().fgetattrlist(descriptor, _BIRTH_REQUEST, buffer, len(buffer), 0))
    return buffer.raw[4:]


def _restore(original: int, staged: int, before: os.stat_result, /) -> None:
    libc = _libc()
    birth = _birth(original)
    _checked(libc.fcopyfile(original, staged, None, _COPYFILE_METADATA))
    times = birth + struct.pack("<qqqq", *divmod(before.st_mtime_ns, 10**9), *divmod(before.st_atime_ns, 10**9))
    _checked(libc.fsetattrlist(staged, _TIMES_REQUEST, times, len(times), 0))
    after = os.fstat(staged)
    fields = ("st_uid", "st_gid", "st_mode", "st_flags", "st_atime_ns", "st_mtime_ns")
    if (
        any(getattr(before, field) != getattr(after, field) for field in fields)
        or birth != _birth(staged)
        or _acl(original) != _acl(staged)
        or (names := _attributes(original)) != _attributes(staged)
        or not all(_same_attribute(original, staged, name) for name in names)
    ):
        raise OSError("clone could not preserve destination metadata")


def _publish(directory: int, parent: int, name: str, before: os.stat_result, staged: os.stat_result, /) -> None:
    libc = _libc()
    current = os.stat(name, dir_fd=parent, follow_symlinks=False)
    if _revision(current) != _revision(before) or current.st_nlink != 1:
        raise OSError("clone destination changed during preparation")
    encoded = os.fsencode(name)
    _checked(libc.renameatx_np(directory, b"file", parent, encoded, _RENAME_SWAP))
    displaced = os.stat("file", dir_fd=directory, follow_symlinks=False)
    if _revision(displaced)[:-1] != _revision(before)[:-1] or displaced.st_nlink != 1:
        published = os.stat(name, dir_fd=parent, follow_symlinks=False)
        if _revision(published)[:-1] == _revision(staged)[:-1] and published.st_nlink == 1:
            _checked(libc.renameatx_np(directory, b"file", parent, encoded, _RENAME_SWAP))
        raise OSError("clone destination changed during exchange")
    os.unlink("file", dir_fd=directory)


def _discard_stage(directory: int, created: os.stat_result, /) -> None:
    try:
        current = os.stat("file", dir_fd=directory, follow_symlinks=False)
    except FileNotFoundError:
        return
    if (current.st_dev, current.st_ino) == (created.st_dev, created.st_ino):
        os.unlink("file", dir_fd=directory)


def _stage_clone(source: int, original: int, directory: int, parent: int, name: str, before: os.stat_result, /) -> None:
    _checked(_libc().fclonefileat(source, directory, b"file", 0))
    created = os.stat("file", dir_fd=directory, follow_symlinks=False)
    try:
        with _opened("file", directory, os.O_RDWR | os.O_NOFOLLOW_ANY) as staged:
            if not _equal(staged, original) or not _same_attribute(staged, original, _RESOURCE_FORK):
                raise OSError("clone source and destination differ")
            _restore(original, staged, before)
            _publish(directory, parent, name, before, os.fstat(staged))
    finally:
        _discard_stage(directory, created)


def _clone_file(kept: _File, item: _File, /) -> None:
    name = Path(item.path).name
    with _opened(kept.path) as source, _opened(item.parent, None, _READ_FLAGS | os.O_DIRECTORY) as parent, _opened(name, parent) as original:
        fcntl.flock(original, fcntl.LOCK_EX | fcntl.LOCK_NB)
        before, source_info = os.fstat(original), os.fstat(source)
        if not (_matches(kept, source_info) and _matches(item, before)) or (before.st_flags | source_info.st_flags) & _HELD_FLAGS:
            raise OSError("clone source or destination changed since the walk")
        stage = f".clone-{secrets.token_hex(16)}"
        os.mkdir(stage, 0o700, dir_fd=parent)
        try:
            with _opened(stage, parent, _READ_FLAGS | os.O_DIRECTORY) as directory:
                _stage_clone(source, original, directory, parent, name, before)
        except OSError as error:
            try:
                os.rmdir(stage, dir_fd=parent)
            except OSError:
                raise OSError(f"{error}. Inspect {Path(item.parent) / stage} for preserved files") from error
            raise
        else:
            os.rmdir(stage, dir_fd=parent)


def _clone(root: str, groups: Sequence[tuple[_File, ...]], unread: int, status: int, /) -> int:
    sys.stdout.write(f"{_row(f'clone: {root}', groups=len(groups), unread=unread)}\n")
    if not groups:
        return status
    cf, vp = ctypes.CDLL("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation"), ctypes.c_void_p
    cf.CFURLCreateFromFileSystemRepresentation.argtypes, cf.CFURLCreateFromFileSystemRepresentation.restype = (vp, ctypes.c_char_p, ctypes.c_long, ctypes.c_uint8), vp
    cf.CFURLCopyResourcePropertyForKey.argtypes, cf.CFURLCopyResourcePropertyForKey.restype, cf.CFRelease.argtypes = (vp, vp, ctypes.POINTER(vp), vp), ctypes.c_bool, (vp,)
    key, cf_true = vp.in_dll(cf, "kCFURLIsPackageKey"), vp.in_dll(cf, "kCFBooleanTrue")

    @cache
    def is_package(path: Path, /) -> bool:
        if not (url := cf.CFURLCreateFromFileSystemRepresentation(None, enc := os.fsencode(path), len(enc), 1)):
            return True
        value = ctypes.c_void_p()
        try:
            return not cf.CFURLCopyResourcePropertyForKey(url, key, ctypes.byref(value), None) or value.value == cf_true.value
        finally:
            if value.value is not None:
                cf.CFRelease(value)
            cf.CFRelease(url)

    for group in groups:
        movable = tuple(
            item
            for item in group
            if item.links == 1 and not item.flags >> 32 & _HELD_FLAGS
            for path in (Path(item.path),)
            if not any(part.startswith(".") or part == "Library" for part in path.parts) and not any(map(is_package, path.parents))
        )
        kept = next(iter(movable), group[0])
        copies = tuple(item for item in movable if item.stream != kept.stream)
        row = partial(_row, f"  {os.path.relpath(kept.path, root)}", size=_Bytes(kept.logical), copies=len(copies), held=len(group) - len(movable) - (kept not in movable))
        if not copies:
            sys.stdout.write(f"{row()}\n")
            continue
        free = shutil.disk_usage(root).free
        errors = []
        for item in copies:
            try:
                _clone_file(kept, item)
            except OSError as error:
                errors.append((os.path.relpath(item.path, root), error))
        result = int(bool(errors))
        sys.stdout.write(f"{row(cloned=len(copies) - len(errors), freed=_Bytes(shutil.disk_usage(root).free - free), status=result)}\n")
        sys.stdout.writelines(f"    {path}: {error}\n" for path, error in errors)
        status |= result
    return status


# --- [COMPOSITION] ----------------------------------------------------------------------


def main(argv: Sequence[str] | None = None, /) -> int:
    """Report a tree, or clone its duplicates on APFS."""
    parser = argparse.ArgumentParser(description=main.__doc__)
    parser.add_argument("target", nargs="?", default="/System/Volumes/Data", help="Folder to walk.")
    parser.add_argument("floor", nargs="?", type=_Bytes.parse, default=_Bytes(_HEAD), help="Smallest file of the files and duplicates rows and of a clone.")
    parser.add_argument("--clone", action=argparse.BooleanOptionalAction, default=False, help="Clone single-link copies outside hidden, Library, and package folders from one kept file.")
    args = parser.parse_args(argv)
    for policy in (2, 3, 5):
        _libc().setiopolicy_np(policy, 0, 1)
    floor, root, started = args.floor, os.path.realpath(args.target), time.monotonic()
    folders, seconds = _walk(root, floor), time.monotonic() - started
    linked = tuple(tuple(links) for _, links in groupby(sorted(chain.from_iterable(folder.linked for folder in folders), key=lambda item: (item.fileid, item.path)), key=lambda item: item.fileid))
    files = (*chain.from_iterable(folder.files for folder in folders), *(links[0] for links in linked if links[0].size >= floor))
    groups, unread = _duplicates(files)
    status = int(any(path == root for path, _ in folders[0].refused))
    if args.clone:
        return _clone(root, groups, unread, status)
    sys.stdout.writelines(f"{line}\n" for line in _report(root, floor, folders, linked, files, groups, unread=unread, seconds=f"{seconds:.1f}"))
    return status


if __name__ == "__main__":
    sys.exit(main())

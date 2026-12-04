#!/usr/bin/env -S uv run --locked --script
# /// script
# requires-python = ">=3.15"
# dependencies = ["anyio", "cyclopts", "msgspec", "pydantic", "rubicon-objc"]
#
# [tool.uv]
# prerelease = "allow"
# ///
"""Reports one APFS tree's bytes, clones, duplicates, litter, and refused paths, or clones its duplicates."""

from collections import Counter, defaultdict
import ctypes
from datetime import datetime
from enum import CONFORM, IntFlag
import errno
from functools import cache, partial
import hashlib
import heapq
from io import BytesIO
from itertools import batched, groupby
import operator
import os
from pathlib import Path
import plistlib
import shlex
import shutil
import stat
import struct
import subprocess
import sys
import time
lazy from collections.abc import Callable, Iterable, Iterator, Mapping, Sequence

import anyio
import anyio.to_thread
import cyclopts
import msgspec
from pydantic import ByteSize
from rubicon.objc import ObjCClass
from rubicon.objc.runtime import load_library

# --- [TYPES] ----------------------------------------------------------------------------


class _Flag(IntFlag, boundary=CONFORM):
    MAY_SHARE_BLOCKS = 0x1
    PURGEABLE = 0x8
    SPARSE = 0x10
    SHARES_ALL_BLOCKS = 0x40
    COMPRESSED = stat.UF_COMPRESSED << 32
    DATALESS = stat.SF_DATALESS << 32


# --- [CONSTANTS] ------------------------------------------------------------------------

_REQUEST = ctypes.create_string_buffer(struct.pack("<HHIIIII", 5, 0, 0xA2060401, 0, 0x4, 0x7, 0x1308))
_NAME, _OBJECT, _MOUNT, _FILE = map(struct.Struct, ("<I20xIiI", "<q8xIIQ", "<I", "<IqqqQQI"))
_FLOOR = ByteSize(1 << 20)
_TOP = 40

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
        return _Usage(*map(operator.add, msgspec.structs.astuple(self), msgspec.structs.astuple(other), strict=True))

    @classmethod
    def over(cls, files: Iterable[_File], /) -> _Usage:
        rows = (
            (1, item.allocated, item.private, item.logical, item.allocated * bool(item.flags & _Flag.PURGEABLE), item.logical * bool(item.flags & _Flag.DATALESS), item.empty, item.broken)
            for item in files
        )
        return cls(*map(sum, zip(*rows, strict=True)))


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
    refcount: int
    regular: bool
    broken: bool

    @property
    def empty(self) -> bool:
        return self.regular and not self.logical

    @property
    def parent(self) -> str:
        return self.path.rpartition("/")[0] or "/"

    @property
    def size(self) -> int:
        return max(self.allocated, self.logical)


class _Folder(msgspec.Struct, frozen=True, gc=False):
    path: str
    usage: _Usage = _Usage()
    subfolders: tuple[str, ...] = ()
    files: tuple[_File, ...] = ()
    linked: tuple[_File, ...] = ()
    clones: tuple[tuple[int, int, int, int], ...] = ()
    refused: tuple[tuple[str, int], ...] = ()


# --- [SERVICES] -------------------------------------------------------------------------

_LIBC = ctypes.CDLL(None, use_errno=True)
_LIBC.getattrlistbulk.argtypes = (ctypes.c_int, ctypes.c_void_p, ctypes.c_void_p, ctypes.c_size_t, ctypes.c_uint64)

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [WALK]


def _entries(descriptor: int, buffer: ctypes.Array[ctypes.c_char], prefix: str, /) -> Iterator[_File | tuple[str, int] | str]:
    view = memoryview(buffer).cast("B")
    while (count := int(_LIBC.getattrlistbulk(descriptor, _REQUEST, buffer, len(buffer), 0x28))) > 0:
        at = 0
        for _ in range(count):
            size, error, offset, length = _NAME.unpack_from(view, at)
            path = prefix + str(view[at + 28 + offset : at + 27 + offset + length], "utf-8", "surrogateescape")
            rest = at + _NAME.size + _OBJECT.size
            if error:
                yield path, int(error)
            elif not stat.S_ISDIR((held := _OBJECT.unpack_from(view, at + _NAME.size))[1]):
                modified, mode, flags, fileid = held
                links, logical, allocated, private, clone, extended, refcount = _FILE.unpack_from(view, rest)
                own = max(private, allocated * bool(flags & stat.UF_COMPRESSED and not extended & _Flag.SHARES_ALL_BLOCKS))
                broken = stat.S_ISLNK(mode) and not Path(path).exists()
                yield _File(path, modified, extended | flags << 32, fileid, links, logical, allocated, own, clone, refcount, stat.S_ISREG(mode), broken)
            elif not _MOUNT.unpack_from(view, rest)[0] & 0x3:
                yield path
            at += size
    if count < 0:
        raise OSError(ctypes.get_errno(), os.strerror(ctypes.get_errno()))


def _folder(floor: int, buffer: ctypes.Array[ctypes.c_char], path: str, /) -> _Folder:
    subfolders: list[str] = []
    files: list[_File] = []
    refused: list[tuple[str, int]] = []
    try:
        descriptor = os.open(path, os.O_RDONLY)
    except OSError as error:
        return _Folder(path=path, refused=((path, error.errno or 0),))
    try:
        for entry in _entries(descriptor, buffer, f"{path.rstrip('/')}/"):
            match entry:
                case str():
                    subfolders.append(entry)
                case _File():
                    files.append(entry)
                case refusal:
                    refused.append(refusal)
    except OSError as error:
        refused.append((path, error.errno or 0))
    finally:
        os.close(descriptor)
    single, linked = tuple(item for item in files if item.links == 1), tuple(item for item in files if item.links > 1)
    return _Folder(
        path=path,
        usage=msgspec.structs.replace(_Usage.over(single), empty_folders=int(not (subfolders or files or refused))),
        subfolders=tuple(subfolders),
        files=tuple(item for item in single if item.size >= floor),
        linked=linked,
        clones=tuple(
            (item.clone, item.allocated - item.private, item.fileid, item.refcount if item.refcount > 1 and item.flags & _Flag.SHARES_ALL_BLOCKS else 0)
            for item in files
            if item.flags & _Flag.MAY_SHARE_BLOCKS
        ),
        refused=tuple(refused),
    )


# --- [TOTALS]


def _totals(folders: Sequence[_Folder], linked: Iterable[_File], /) -> tuple[frozendict[str, _Usage], int]:
    added: defaultdict[str, _Usage] = defaultdict(_Usage)
    for parent, group in groupby(sorted(linked, key=lambda item: item.parent), key=lambda item: item.parent):
        added[parent] += _Usage.over(group)
    shared = dict(sorted(((clone, value) for folder in folders for clone, value, _, _ in folder.clones), key=lambda pair: pair[1]))
    members: defaultdict[int, dict[int, tuple[int, str]]] = defaultdict(dict)
    for folder in folders:
        for clone, _, fileid, refcount in folder.clones:
            if refcount:
                members[clone][fileid] = refcount, folder.path
    whole = {clone: os.path.commonpath([path for _, path in held.values()]) for clone, held in members.items() if len(held) == max(refcount for refcount, _ in held.values())}
    for clone, path in whole.items():
        added[path] += _Usage(private=shared[clone])
    totals: dict[str, _Usage] = {}
    for folder in reversed(folders):
        totals[folder.path] = sum((totals[path] for path in folder.subfolders), start=folder.usage + added[folder.path])
    return frozendict(totals), totals[folders[0].path].private + sum(value for clone, value in shared.items() if clone not in whole)


def _ranked(folders: Sequence[_Folder], totals: frozendict[str, _Usage], measure: Callable[[_Usage], int], /) -> tuple[tuple[str, _Usage], ...]:
    scores = ((measure(totals[folder.path]) - max((measure(totals[path]) for path in folder.subfolders), default=0), folder.path) for folder in folders[1:])
    return tuple((path, totals[path]) for path in sorted(path for _, path in heapq.nlargest(_TOP, (score for score in scores if score[0] > 0))))


# --- [DUPLICATES]


def _digest(head: int, path: str, /) -> bytes:
    try:
        with Path(path).open("rb") as stream:
            return hashlib.file_digest(BytesIO(stream.read(head)) if head else stream, "sha256").digest()
    except OSError:
        return b""


def _grouped(files: Iterable[_File], digests: Mapping[int, bytes], /) -> tuple[tuple[_File, ...], ...]:
    def key(item: _File, /) -> tuple[int, bytes]:
        return item.logical, digests.get(item.clone, b"")

    groups = (tuple(sorted(group, key=lambda item: item.path)) for _, group in groupby(sorted(files, key=key), key=key))
    return tuple(group for group in groups if len({item.clone for item in group}) > 1)


def _redundant(group: tuple[_File, ...], /) -> int:
    return (len({item.clone for item in group}) - 1) * max(item.allocated for item in group)


# --- [REPORT]


def _row(reference: str, sized: _Usage | _File | None = None, /, **fields: int | str) -> str:
    sizes = {} if sized is None else {"allocated": ByteSize(sized.allocated), "private": ByteSize(sized.private), "logical": ByteSize(sized.logical)}
    return " ".join((reference, *(f"{label}={value.human_readable() if isinstance(value, ByteSize) else value}" for label, value in (sizes | fields).items() if value)))


def _report(root: str, floor: ByteSize, folders: Sequence[_Folder], linked: tuple[_File, ...], files: tuple[_File, ...], groups: Sequence[tuple[_File, ...]], /, **read: int | str) -> Iterator[str]:
    totals, physical = _totals(folders, linked)
    whole, refused = totals[root], sorted([*folder.refused for folder in folders])
    relative = partial(os.path.relpath, start=root)
    yield _row(f"usage: {root}", whole, physical=ByteSize(physical), purgeable=ByteSize(whole.purgeable), dataless=ByteSize(whole.dataless), folders=len(folders), files=whole.files, **read)
    if Path(root).is_mount():
        used = plistlib.loads(subprocess.run(("diskutil", "info", "-plist", root), stdout=subprocess.PIPE, check=True).stdout)["CapacityInUse"]
        yield _row("volume:", used=ByteSize(used), gap=ByteSize(used - physical))
    if refused:
        codes = Counter(errno.errorcode[code] for _, code in refused)
        yield _row(f"refused: {len(refused)}", **codes, rerun=f"`{shlex.join(('sudo', '-H', sys.executable, *sys.argv))}`" if codes["EACCES"] else "")
        yield from (_row(f"  {relative(path)}", code=errno.errorcode[code]) for path, code in refused[:_TOP])
    if ranked := _ranked(folders, totals, lambda usage: usage.allocated):
        yield f"folders: {len(ranked)} of {len(folders)}"
        yield from (_row(f"  {relative(path)}", usage) for path, usage in ranked)
    if files:
        yield f"files: {min(_TOP, len(files))} of {whole.files}"
        yield from (
            _row(f"  {relative(item.path)}", item, modified=f"{datetime.fromtimestamp(item.modified).astimezone():%F}", flags=",".join(f"{flag.name}".lower() for flag in _Flag(item.flags)))
            for item in heapq.nlargest(_TOP, files, key=lambda item: item.allocated)
        )
    if groups:
        yield _row(f"duplicates: {min(_TOP, len(groups))} of {len(groups)}", redundant=ByteSize(sum(map(_redundant, groups))), floor=floor)
        for group in groups[:_TOP]:
            streams = tuple(dict.fromkeys(item.clone for item in group))
            yield _row(f"  {relative(group[0].path)}", size=ByteSize(group[0].logical), copies=len(group), streams=len(streams), redundant=ByteSize(_redundant(group)))
            yield from (_row(f"    {relative(item.path)}", stream=streams.index(item.clone) + 1) for item in group[1:])
    if litter := _ranked(folders, totals, lambda usage: usage.empty_files + usage.empty_folders + usage.broken_links):
        yield _row(f"litter: {len(litter)} of {len(folders)}", empty_files=whole.empty_files, empty_folders=whole.empty_folders, broken_links=whole.broken_links)
        yield from (_row(f"  {relative(path)}", empty_files=usage.empty_files, empty_folders=usage.empty_folders, broken_links=usage.broken_links) for path, usage in litter)


# --- [CLONES]


@cache
def _package(path: Path, /) -> bool:
    load_library("AppKit")
    return bool(ObjCClass("NSWorkspace").sharedWorkspace.isFilePackageAtPath(f"{path}"))


def _movable(item: _File, /) -> bool:
    path = Path(item.path)
    return item.links == 1 and not any(part.startswith(".") or part == "Library" for part in path.parts) and not any(map(_package, path.parents))


# --- [COMPOSITION] ----------------------------------------------------------------------


async def usage(target: Path = Path("/System/Volumes/Data"), floor: ByteSize = _FLOOR, /, *, clone: bool = False) -> int:
    """Report a tree, or clone its duplicates through jdupes.

    Args:
        target: Folder to walk.
        floor: Smallest file of the files and duplicates rows and of a clone.
        clone: Clone single-link copies outside hidden, Library, and package folders from one kept file.

    Returns:
        1 for an unreadable target, else the highest jdupes status.
    """
    for policy in (2, 3, 5):
        _LIBC.setiopolicy_np(policy, 0, 1)
    root, started = f"{await anyio.Path(target).resolve()}", time.monotonic()
    limiter = anyio.CapacityLimiter(4)
    folders: list[_Folder] = []

    def read(paths: tuple[str, ...], /) -> tuple[_Folder, ...]:
        return tuple(map(partial(_folder, floor, ctypes.create_string_buffer(1 << 18)), paths))

    async def descend(paths: tuple[str, ...], /) -> None:
        folders.extend(found := await anyio.to_thread.run_sync(read, paths, limiter=limiter))
        for batch in batched([*folder.subfolders for folder in found], 128, strict=False):
            tasks.start_soon(descend, batch)

    async with anyio.create_task_group() as tasks:
        await descend((root,))
    seconds = time.monotonic() - started
    linked = tuple({item.fileid: item for item in sorted([*folder.linked for folder in folders], key=lambda item: item.path, reverse=True)}.values())
    files = (*(*folder.files for folder in folders), *(item for item in linked if item.size >= floor))
    groups, unread = _grouped((item for item in files if item.regular and item.logical and not item.flags & _Flag.DATALESS), {}), 0
    for head in (1 << 20, 0):
        streams = {item.clone: item.path for group in groups for item in group}
        digests = dict(zip(streams, await anyio.amap(partial(anyio.to_thread.run_sync, _digest, head, limiter=anyio.CapacityLimiter(os.process_cpu_count() or 1)), streams.values()), strict=True))
        unread += sum(not value for value in digests.values())
        groups = _grouped((item for group in groups for item in group if digests[item.clone]), digests)
    groups, status = sorted(groups, key=_redundant, reverse=True), int(any(path == root for path, _ in folders[0].refused))
    if not clone:
        sys.stdout.writelines(f"{line}\n" for line in _report(root, floor, folders, linked, files, groups, unread=unread, seconds=f"{seconds:.1f}"))
        return status
    sys.stdout.write(f"{_row(f'clone: {root}', groups=len(groups), unread=unread)}\n")
    for group in groups:
        movable = tuple(filter(_movable, group))
        kept = next(iter(movable), group[0])
        copies = tuple(item for item in movable if item.clone != kept.clone)
        row = partial(_row, f"  {Path(kept.path).relative_to(root)}", size=ByteSize(kept.logical), copies=len(copies), held=len(group) - len(movable) - (kept not in movable))
        if not copies:
            sys.stdout.write(f"{row()}\n")
            continue
        places = dict.fromkeys(item.parent for item in (kept, *copies))
        others = (item.path for folder in folders if folder.path in places for item in (*folder.files, *folder.linked) if item.logical == kept.logical and item not in {kept, *copies})
        free = shutil.disk_usage(root).free
        run = await anyio.run_process(
            ("jdupes", "--dedupe", "--param-order", f"--ext-filter=size=:{kept.logical}", *(f"--ext-filter=nostr:{path}" for path in others), *places), check=False, stdout=subprocess.DEVNULL
        )
        held = {entry.path: entry.inode() for place in places for entry in os.scandir(place)}
        cloned = sum(held.get(item.path, item.fileid) != item.fileid for item in copies)
        sys.stdout.write(f"{row(cloned=cloned, freed=ByteSize(shutil.disk_usage(root).free - free), status=run.returncode)}\n")
        sys.stdout.writelines(f"    {line}\n" for line in run.stderr.decode(errors="surrogateescape").splitlines())
        status = max(status, run.returncode)
    return status


if __name__ == "__main__":
    cyclopts.run(usage)

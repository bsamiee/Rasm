#!/usr/bin/env -S uv run --locked --script
# /// script
# requires-python = ">=3.15"
# dependencies = ["msgspec", "xxhash"]
#
# [tool.uv]
# prerelease = "allow"
# ///
"""Reports one APFS tree's bytes, clones, duplicates, litter, and refused paths, or clones its duplicates."""

from enum import CONFORM, IntFlag
from functools import cache, partial
import os
import stat
import sys
from typing import override
lazy import argparse
lazy from collections import Counter, defaultdict
lazy from collections.abc import Callable, Iterable, Iterator, Sequence
lazy import ctypes
lazy from datetime import datetime
lazy import errno
lazy import hashlib
lazy import heapq
lazy from itertools import groupby
lazy from pathlib import Path
lazy import queue
lazy import re
lazy import shlex
lazy import shutil
lazy import struct
lazy import subprocess
lazy import threading
lazy import time

import msgspec
lazy import xxhash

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

    @classmethod
    def over(cls, files: Iterable[_File], /) -> _Usage:
        rows = ((1, f.allocated, f.private, f.logical, f.allocated * bool(f.flags & _Flag.PURGEABLE), f.logical * bool(f.flags & _Flag.DATALESS), f.regular and not f.logical, f.broken) for f in files)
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
    regular: bool
    broken: bool

    @property
    def parent(self) -> str:
        return self.path.rpartition("/")[0] or "/"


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
    libc.getattrlistbulk.argtypes, libc.getattrlist.argtypes = (ci, vp, vp, ctypes.c_size_t, ctypes.c_uint64), (ctypes.c_char_p, vp, vp, ctypes.c_size_t, ctypes.c_uint32)
    return libc


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [WALK]


def _dispatch[T](seeds: Iterable[T], steps: Sequence[Callable[[T, Callable[[T], None]], None]], /) -> None:
    pending, errors = queue.Queue[T](), list[BaseException]()
    for seed in seeds:
        pending.put(seed)

    def worker(step: Callable[[T, Callable[[T], None]], None], /) -> None:
        try:
            while True:
                item = pending.get()
                try:
                    step(item, pending.put)
                except BaseException as error:
                    errors.extend(() if isinstance(error, queue.ShutDown) else (error,))
                    pending.shutdown(immediate=True)
                    raise
                finally:
                    pending.task_done()
        except queue.ShutDown:
            return

    for thread in (threads := tuple(threading.Thread(target=worker, args=(step,), daemon=True) for step in steps)):
        thread.start()
    try:
        pending.join()
    finally:
        pending.shutdown(immediate=True)
    for thread in threads:
        thread.join()
    if errors:
        raise errors[0]


def _walk(root: str, floor: int, /) -> tuple[_Folder, ...]:
    bulk, req, oflags = _libc().getattrlistbulk, struct.pack("<HHIIIII", 5, 0, 0xA2060401, 0, 0x4, 0x7, 0x1308), os.O_RDONLY | int(getattr(os, "O_DIRECTORY", 0)) | int(getattr(os, "O_NOFOLLOW", 0))
    name_u, obj_u, mnt_u, file_u, folders = *(s.unpack_from for s in map(struct.Struct, ("<I20xIiI", "<q8xIIQ", "<I", "<IqqqQQI"))), list[_Folder]()

    def visit(buf: ctypes.Array[ctypes.c_char], view: memoryview, path: str, enqueue: Callable[[str], None], /) -> None:
        try:
            fd = os.open(path, oflags)
        except OSError as error:
            folders.append(_Folder(path, refused=((path, error.errno or 0),)))
            return
        subs, kept, linked, clones, refused = list[str](), list[_File](), list[_File](), list[tuple[int, int, int, int]](), list[tuple[str, int]]()
        prefix, n, al, pr, lo, pu, dl, em, br = f"{path.rstrip('/')}/", 0, 0, 0, 0, 0, 0, 0, 0
        try:
            while (count := int(bulk(fd, req, buf, len(buf), 0x28))) > 0:
                at = 0
                for _ in range(count):
                    size, err, off, ln = name_u(view, at)
                    pos, at = at, at + size
                    if err:
                        refused.append((prefix + str(view[pos + 28 + off : pos + 27 + off + ln], "utf-8", "surrogateescape"), err))
                        continue
                    modified, mode, flags, fileid = obj_u(view, pos + 36)
                    if (kind := stat.S_IFMT(mode)) == stat.S_IFDIR and not mnt_u(view, pos + 68)[0] & 0x3:
                        subs.append(prefix + str(view[pos + 28 + off : pos + 27 + off + ln], "utf-8", "surrogateescape"))
                    if kind == stat.S_IFDIR:
                        continue
                    links, logical, allocated, private, clone, ext, refcount = file_u(view, pos + 68)
                    own = max(private, allocated * bool(flags & stat.UF_COMPRESSED and not ext & _Flag.SHARES_ALL_BLOCKS))
                    if ext & _Flag.MAY_SHARE_BLOCKS:
                        clones.append((clone, allocated - own, fileid, refcount * bool(refcount > 1 and ext & _Flag.SHARES_ALL_BLOCKS)))
                    reg, is_link, keep = kind == stat.S_IFREG, kind == stat.S_IFLNK, bool(links) and (links > 1 or max(allocated, logical) >= floor)
                    name = prefix + str(view[pos + 28 + off : pos + 27 + off + ln], "utf-8", "surrogateescape") if keep or (links and is_link) else ""
                    broken, target = bool(links) and is_link and not Path(name).exists(), linked if links > 1 else kept
                    if keep:
                        target.append(_File(name, modified, ext | (flags << 32), fileid, links, logical, allocated, own, clone, reg, broken))
                    if links == 1:
                        n, al, pr, lo = n + 1, al + allocated, pr + own, lo + logical
                        pu, dl, em, br = pu + allocated * bool(ext & _Flag.PURGEABLE), dl + logical * bool(flags & stat.SF_DATALESS), em + (reg and not logical), br + broken
            if count < 0:
                refused.append((path, ctypes.get_errno()))
        finally:
            os.close(fd)
        folders.append(_Folder(path, _Usage(n, al, pr, lo, pu, dl, em, br, int(not (subs or n or linked or refused))), tuple(subs), tuple(kept), tuple(linked), tuple(clones), tuple(refused)))
        for sub in subs:
            enqueue(sub)

    _dispatch((root,), tuple(partial(visit, buf, memoryview(buf).cast("B")) for buf in (ctypes.create_string_buffer(1 << 18) for _ in range(_WORKERS))))
    return tuple(folders)


# --- [DUPLICATES]


def _redundant(group: tuple[_File, ...], /) -> int:
    return (len({item.clone for item in group}) - 1) * max(item.allocated for item in group)


def _duplicates(files: Iterable[_File], /) -> tuple[tuple[tuple[_File, ...], ...], int]:
    def grouped(items: Iterable[_File], digests: dict[int, bytes], /) -> tuple[tuple[_File, ...], ...]:
        buckets: defaultdict[tuple[int, bytes], list[_File]] = defaultdict(list)
        for item in items:
            buckets[item.logical, digests.get(item.clone, b"")].append(item)
        return tuple(tuple(sorted(group, key=lambda item: item.path)) for group in buckets.values() if len(group) > 1 and len({item.clone for item in group}) > 1)

    groups, confirmed, unread = grouped((f for f in files if f.regular and f.logical and not f.flags & _Flag.DATALESS), {}), tuple[tuple[_File, ...], ...](), 0
    for head in (_HEAD, 0):
        streams, digests = {f.clone: f.path for g in groups for f in g}, dict[int, bytes]()
        if not streams:
            break

        def read(pair: tuple[int, str], _: Callable[[tuple[int, str]], None], /) -> None:
            try:
                with Path(pair[1]).open("rb") as stream:
                    digests[pair[0]] = xxhash.xxh3_128(stream.read(head)).digest() if head else hashlib.file_digest(stream, xxhash.xxh3_128).digest()
            except OSError:
                digests[pair[0]] = b""

        _dispatch(streams.items(), (read,) * min(len(streams), os.process_cpu_count() or _WORKERS))
        unread += sum(not value for value in digests.values())
        groups = grouped((f for g in groups for f in g if digests[f.clone]), digests)
        if head:
            confirmed, groups = tuple(g for g in groups if g[0].logical <= _HEAD), tuple(g for g in groups if g[0].logical > _HEAD)
    return tuple(sorted((*confirmed, *groups), key=lambda g: (-_redundant(g), g[0].path))), unread


# --- [REPORT]


def _row(reference: str, sized: _Usage | _File | None = None, /, **fields: int | str) -> str:
    sizes = {} if sized is None else {"allocated": _Bytes(sized.allocated), "private": _Bytes(sized.private), "logical": _Bytes(sized.logical)}
    return " ".join((reference, *(f"{label}={value!s}" for label, value in (sizes | fields).items() if value)))


def _report(root: str, floor: _Bytes, folders: Sequence[_Folder], linked: tuple[_File, ...], files: tuple[_File, ...], groups: Sequence[tuple[_File, ...]], /, **read: int | str) -> Iterator[str]:
    added: dict[str, _Usage] = {p: _Usage.over(g) for p, g in groupby(sorted(linked, key=lambda f: f.parent), key=lambda f: f.parent)}
    shared, members, totals = dict[int, int](), defaultdict[int, dict[int, tuple[int, str]]](dict), dict[str, _Usage]()
    for folder, (clone, value, fileid, refcount) in ((f, c) for f in folders for c in f.clones):
        shared[clone] = max(value, shared.get(clone, value))
        if refcount:
            members[clone][fileid] = refcount, folder.path
    whole_clones = {clone: os.path.commonpath(path for _, path in held.values()) for clone, held in members.items() if len(held) == max(refcount for refcount, _ in held.values())}
    for clone, path in whole_clones.items():
        added[path] = added.get(path, _Usage()) + _Usage(private=shared[clone])
    for folder in reversed(folders):
        totals[folder.path] = sum((totals[p] for p in folder.subfolders), start=folder.usage + extra if (extra := added.get(folder.path)) is not None else folder.usage)

    def ranked(measure: Callable[[_Usage], int], /) -> tuple[tuple[str, _Usage], ...]:
        scores = ((measure(totals[f.path]) - max((measure(totals[p]) for p in f.subfolders), default=0), f.path) for f in folders[1:])
        return tuple((p, totals[p]) for p in sorted(p for _, p in heapq.nlargest(_TOP, (s for s in scores if s[0] > 0))))

    whole, physical = totals[root], totals[root].private + sum(value for clone, value in shared.items() if clone not in whole_clones)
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
            streams = {clone: idx for idx, clone in enumerate(dict.fromkeys(item.clone for item in group), 1)}
            yield _row(f"  {relative(group[0].path)}", size=_Bytes(group[0].logical), copies=len(group), streams=len(streams), redundant=_Bytes(_redundant(group)))
            yield from (_row(f"    {relative(item.path)}", stream=streams[item.clone]) for item in group[1:])
    if litter := ranked(lambda usage: usage.empty_files + usage.empty_folders + usage.broken_links):
        yield _row(f"litter: {len(litter)} of {len(folders)}", empty_files=whole.empty_files, empty_folders=whole.empty_folders, broken_links=whole.broken_links)
        yield from (_row(f"  {relative(path)}", empty_files=usage.empty_files, empty_folders=usage.empty_folders, broken_links=usage.broken_links) for path, usage in litter)


# --- [COMPOSITION] ----------------------------------------------------------------------


def main(argv: Sequence[str] | None = None, /) -> int:
    """Report a tree, or clone its duplicates through jdupes."""
    parser = argparse.ArgumentParser(description=main.__doc__)
    parser.add_argument("target", nargs="?", default="/System/Volumes/Data", help="Folder to walk.")
    parser.add_argument("floor", nargs="?", type=_Bytes.parse, default=_Bytes(_HEAD), help="Smallest file of the files and duplicates rows and of a clone.")
    parser.add_argument("--clone", action=argparse.BooleanOptionalAction, default=False, help="Clone single-link copies outside hidden, Library, and package folders from one kept file.")
    args = parser.parse_args(argv)
    for policy in (2, 3, 5):
        _libc().setiopolicy_np(policy, 0, 1)
    floor, root, started = _Bytes(args.floor), os.path.realpath(str(args.target)), time.monotonic()
    folders, seconds = _walk(root, floor), time.monotonic() - started
    linked = tuple({item.fileid: item for item in sorted([*folder.linked for folder in folders], key=lambda item: item.path, reverse=True)}.values())
    files = (*(*folder.files for folder in folders), *(item for item in linked if max(item.allocated, item.logical) >= floor))
    groups, unread, status = *_duplicates(files), int(any(path == root for path, _ in folders[0].refused))
    if not args.clone:
        sys.stdout.writelines(f"{line}\n" for line in _report(root, floor, folders, linked, files, groups, unread=unread, seconds=f"{seconds:.1f}"))
        return status
    sys.stdout.write(f"{_row(f'clone: {root}', groups=len(groups), unread=unread)}\n")
    if not groups:
        return status
    by_path, cf, vp = {f.path: f for f in folders}, ctypes.CDLL("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation"), ctypes.c_void_p
    cf.CFURLCreateFromFileSystemRepresentation.argtypes, cf.CFURLCreateFromFileSystemRepresentation.restype = (vp, ctypes.c_char_p, ctypes.c_long, ctypes.c_uint8), vp
    cf.CFURLCopyResourcePropertyForKey.argtypes, cf.CFURLCopyResourcePropertyForKey.restype, cf.CFRelease.argtypes = (vp, vp, ctypes.POINTER(vp), vp), ctypes.c_bool, (vp,)
    key, cf_true = vp.in_dll(cf, "kCFURLIsPackageKey"), vp.in_dll(cf, "kCFBooleanTrue")

    @cache
    def is_package(path: Path, /) -> bool:
        if not (url := cf.CFURLCreateFromFileSystemRepresentation(None, enc := os.fsencode(path), len(enc), 1)):
            return False
        value = ctypes.c_void_p()
        try:
            return bool(cf.CFURLCopyResourcePropertyForKey(url, key, ctypes.byref(value), None) and value.value == cf_true.value)
        finally:
            if value.value is not None:
                cf.CFRelease(value)
            cf.CFRelease(url)

    for group in groups:
        movable = tuple(f for f in group if f.links == 1 and not any(part.startswith(".") or part == "Library" for part in Path(f.path).parts) and not any(map(is_package, Path(f.path).parents)))
        kept, copies = (k := next(iter(movable), group[0])), tuple(item for item in movable if item.clone != k.clone)
        row = partial(_row, f"  {os.path.relpath(kept.path, root)}", size=_Bytes(kept.logical), copies=len(copies), held=len(group) - len(movable) - (kept not in movable))
        if not copies:
            sys.stdout.write(f"{row()}\n")
            continue
        places, included = dict.fromkeys(item.parent for item in (kept, *copies)), frozenset((kept, *copies))
        others = (item.path for place in places if (folder := by_path.get(place)) is not None for item in (*folder.files, *folder.linked) if item.logical == kept.logical and item not in included)
        free, cmd = shutil.disk_usage(root).free, ("jdupes", "--dedupe", "--param-order", f"--ext-filter=size=:{kept.logical}", *(f"--ext-filter=nostr:{p}" for p in others), *places)
        run = subprocess.run(cmd, check=False, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
        held = {entry.path: entry.inode() for place in places for entry in os.scandir(place)}
        sys.stdout.write(f"{row(cloned=sum(held.get(i.path, i.fileid) != i.fileid for i in copies), freed=_Bytes(shutil.disk_usage(root).free - free), status=run.returncode)}\n")
        sys.stdout.writelines(f"    {line}\n" for line in run.stderr.decode(errors="surrogateescape").splitlines())
        status = max(status, run.returncode)
    return status


if __name__ == "__main__":
    sys.exit(main())

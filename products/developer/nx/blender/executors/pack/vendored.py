# /// script
# requires-python = ">=3.15"
# dependencies = ["anyio", "msgspec[toml]", "packaging"]
#
# [tool.uv]
# prerelease = "allow"
# ///
"""Stage private Python imports, select locked platform wheels, and seal the archives a Blender extension delivers."""

import ast
from collections import Counter
from collections.abc import Collection, Iterable, Sequence
import copy
from email.parser import BytesParser
from functools import partial, reduce
from itertools import accumulate, filterfalse, pairwise
from pathlib import Path, PurePath, PurePosixPath
import re
import shutil
import stat
import sys
import tomllib
from typing import Literal
from zipfile import ZipFile, ZipInfo

from anyio import amap, run
from anyio.to_thread import run_sync
import msgspec
from packaging.markers import Environment
from packaging.metadata import Metadata
from packaging.pylock import Package, PackageWheel, Pylock
from packaging.tags import compatible_tags, cpython_tags, mac_platforms, parse_tag, Tag
from packaging.utils import canonicalize_name, parse_wheel_filename
from packaging.version import Version

# --- [VALUES] ---------------------------------------------------------------------------

_PURE = parse_tag("py3-none-any")
_SYSTEMS = frozendict(darwin=("posix", "Darwin"), linux=("posix", "Linux"), win32=("nt", "Windows"))
_LEGACY_MANYLINUX = frozendict({17: "manylinux2014", 12: "manylinux2010", 5: "manylinux1"})

# --- [TYPES] ----------------------------------------------------------------------------


class _Target(msgspec.Struct, frozen=True):
    """Platform an archive loads on, its fields named by the environment markers they answer."""

    platform: str
    sys_platform: Literal["darwin", "linux", "win32"]
    platform_machine: str

    def platforms(self, glibc: Version, macos: Version, /) -> tuple[str, ...]:
        """Platform tags loading here, newest first, `packaging` deriving Linux ones from the running host alone."""
        match self.sys_platform:
            case "darwin":
                return tuple(mac_platforms((macos.major, macos.minor), self.platform_machine))
            case "linux":
                names = (name for minor in range(glibc.minor, 4, -1) for name in (f"manylinux_{glibc.major}_{minor}", _LEGACY_MANYLINUX.get(minor)) if name is not None)
                return (*(f"{name}_{self.platform_machine}" for name in names), f"linux_{self.platform_machine}")
            case "win32":
                return (f"win_{self.platform_machine.lower()}",)

    def environment(self, python: Version, /) -> Environment:
        os_name, system = _SYSTEMS[self.sys_platform]
        return Environment(
            implementation_name="cpython",
            implementation_version=f"{python}.0",
            os_name=os_name,
            platform_machine=self.platform_machine,
            platform_python_implementation="CPython",
            platform_release="",
            platform_system=system,
            platform_version="",
            python_full_version=f"{python}.0",
            python_version=str(python),
            sys_platform=self.sys_platform,
        )


class _Request(msgspec.Struct, frozen=True):
    """Locked closure of an extension, the wheels its local packages built, and the oldest systems its archives load on."""

    lock: str
    wheels: tuple[str, ...]
    targets: tuple[_Target, ...]
    glibc: str
    macos: str


# --- [OPERATIONS] -----------------------------------------------------------------------


def _require(checks: Iterable[tuple[bool, str]], /) -> None:
    match next((message for refused, message in checks if refused), None):
        case str(message):
            raise ValueError(message)
        case None:
            return


def _sole[T](items: Iterable[T], subject: str, /) -> T:
    match tuple(items):
        case (only,):
            return only
        case found:
            raise ValueError(f"{subject}: expected 1 entry, found {len(found)}")


def _tags(values: Iterable[str], /) -> frozenset[Tag]:
    return frozenset(tag for value in values for tag in parse_tag(value))


def _vendor(stage: Path, wheels: Collection[Path], /) -> None:
    staged = tuple(map(partial(_stage_wheel, stage), wheels))
    imports = sorted((name, path) for origins, _ in staged for name, path in origins.items())
    _require((left == right or right.startswith(f"{left}."), f"overlapping import ownership: {left}, {right}") for (left, _), (right, _) in pairwise(imports))
    files = tuple(entry for _, contents in staged for entry in contents)
    paths = Counter(path for path, _ in files)
    _require((count > 1, f"overlapping file {path}") for path, count in paths.items())
    sources = (*files, *((module, None) for module in stage.rglob("*.py")))
    prepared = run(amap, partial(run_sync, partial(_prepared, stage, frozenset(dict(imports)))), sources)
    with (stage / "vendored-imports.toml").open("xb") as stream:
        run(amap, partial(run_sync, partial(_write, paths.keys())), (entry for entry in prepared if entry is not None))
        stream.write(msgspec.toml.encode(dict(imports), order="sorted"))


def _stage_wheel(stage: Path, wheel: Path, /) -> tuple[dict[str, str], tuple[tuple[Path, bytes], ...]]:
    name, version, _, tags = parse_wheel_filename(wheel.name)
    _require(((not tags >= _PURE, f"{wheel}: expected py3-none-any wheel tags"),))

    with ZipFile(wheel) as archive:
        members = archive.infolist()
        entries = frozenset(entry.filename for entry in members)
        _require(((len(entries) != len(members), f"{wheel}: duplicate archive members"),))
        metadata_file = _sole((entry for entry in entries if entry.count("/") == 1 and entry.endswith(".dist-info/METADATA")), f"{wheel} METADATA")
        dist_info = metadata_file.removesuffix("/METADATA")
        metadata = Metadata.from_email(archive.read(metadata_file))
        wheel_info = BytesParser().parsebytes(archive.read(f"{dist_info}/WHEEL"))
        tagged = _tags(wheel_info.get_all("Tag", ()))
        portions = _import_fields(metadata.import_names or ())
        namespaces = _import_fields(metadata.import_namespaces or ())
        roots = {PurePosixPath(*portion.split(".")): portion for portion in portions}
        parents = frozenset(parent for root in roots for parent in root.parents if parent.parts)
        notices = {f"{dist_info}/licenses/{license_path}": PurePosixPath("licenses", name, license_path) for license_path in metadata.license_files or ()}
        missing_licenses = notices.keys() - entries
        _require((
            ((canonicalize_name(metadata.name), metadata.version, wheel_info["Root-Is-Purelib"], tagged) != (name, version, "true", tags), f"{wheel}: metadata disagrees with the expected pure wheel"),
            (not portions, f"{wheel}: metadata declares no import names"),
            (
                namespaces.keys() != {".".join(parent.parts) for parent in parents} or any((parent / "__init__.py").as_posix() in entries or parent in roots for parent in parents),
                f"{wheel}: invalid implicit namespace",
            ),
            (bool(missing_licenses), f"{wheel}: missing license files {sorted(missing_licenses)}"),
        ))
        installed = {portion: _sole({(root / "__init__.py").as_posix(), root.with_suffix(".py").as_posix()} & entries, f"{wheel} {portion}") for root, portion in roots.items()}
        module_paths = frozenset(root.with_suffix(".py") for root in roots)
        plan = tuple(
            (entry, member, destination, stage / destination)
            for entry in filterfalse(ZipInfo.is_dir, members)
            for member in (PurePosixPath(entry.filename),)
            if entry.filename in notices or member.parts[:1] != (dist_info,)
            for destination in (notices.get(entry.filename, member),)
        )
        _require(
            check
            for entry, member, destination, target in plan
            for check in (
                (entry.filename not in notices and member not in module_paths and not any(member.is_relative_to(root) for root in roots), f"{wheel}: {member} is outside its declared import portions"),
                (
                    destination.is_absolute() or ".." in destination.parts or "\\" in entry.filename or not target.resolve().is_relative_to(stage) or target.exists(),
                    f"{wheel}: invalid or overlapping file {entry.filename}",
                ),
            )
        )
        return installed, tuple((target, archive.read(entry)) for entry, _, _, target in plan)


def _import_fields(values: Sequence[str], /) -> frozendict[str, str]:
    fields = frozendict({name.strip(): annotation.strip() for value in values for name, _, annotation in (value.partition(";"),)})
    _require(((len(fields) != len(values), f"duplicate import declarations: {values}"),))
    return fields


def _prepared(stage: Path, portions: frozenset[str], entry: tuple[Path, bytes | None], /) -> tuple[Path, bytes] | None:
    path, contents = entry
    source = path.read_bytes() if contents is None else contents
    rewritten = _rebound(source, portions, path.relative_to(stage)) if path.suffix == ".py" else source
    return (path, rewritten) if contents is not None or rewritten != source else None


def _rebound(source: bytes, portions: frozenset[str], module: PurePath, /) -> bytes:
    """Point each import of a vendored portion at the copy staged under the extension's own package."""
    roots = frozenset(portion.partition(".")[0] for portion in portions)
    lines = (0, *accumulate(map(len, source.splitlines(keepends=True))))
    levels = len(module.parts)

    def held(*names: str) -> None:
        _require(
            (not any(f"{name}.".startswith(f"{portion}.") or portion.startswith(f"{name}.") for portion in portions), f"{module}: import {name} is outside the vendored portions") for name in names
        )

    def bound(alias: ast.alias, /) -> str:
        """Bind through `__import__`, as a nonempty `fromlist` returns the named module even where its parent exports a same-named attribute."""
        match alias.name.partition(".")[0]:
            case root if root in roots:
                held(alias.name)
                fromlist = ", fromlist=('__name__',)" if alias.asname is not None else ""
                return f"{alias.asname or root} = __import__({alias.name!r}, globals(){fromlist}, level={levels})"
            case _:
                return f"import {ast.unparse(alias)}"

    def edit(node: ast.AST, /) -> tuple[int, int, bytes] | None:
        match node:
            case ast.ImportFrom(level=0, module=str(name), names=names) if (root := name.partition(".")[0]) in roots:
                held(*(f"{name}.{alias.name}" for alias in names))
                start = source.index(root.encode(), lines[node.lineno - 1] + node.col_offset + len("from"))
                return start, start, b"." * levels
            case ast.Import(names=names, end_lineno=int(last), end_col_offset=int(end)) if any(alias.name.partition(".")[0] in roots for alias in names):
                return lines[node.lineno - 1] + node.col_offset, lines[last - 1] + end, "; ".join(map(bound, names)).encode()
            case _:
                return None

    edits = (found for node in ast.walk(ast.parse(source, str(module))) if (found := edit(node)) is not None)
    return reduce(lambda text, found: text[: found[0]] + found[2] + text[found[1] :], sorted(edits, reverse=True), source)


def _write(added: Collection[Path], entry: tuple[Path, bytes], /) -> None:
    path, contents = entry
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("xb" if path in added else "wb") as stream:
        stream.write(contents)


def _selected(lock: Pylock, request: _Request, /) -> tuple[PackageWheel, ...]:
    """Choose the locked wheel of each registry package on each target, one entry per archive."""
    match re.fullmatch(r"==(\d+\.\d+)\.\*", str(lock.requires_python)):
        case None:
            raise ValueError(f"requires-python {lock.requires_python}: expected a single Python minor as ==<major>.<minor>.*, the one interpreter the bundled wheels load in")
        case minor:
            python = Version(minor[1])
    interpreter = f"cp{python.major}{python.minor}"
    glibc, macos = Version(request.glibc), Version(request.macos)
    ranked = copy.replace(lock, packages=tuple(map(_ranked, lock.packages)))
    chosen = {
        wheel.hashes["sha256"]: wheel
        for target in request.targets
        for platforms in (target.platforms(glibc, macos),)
        for tags in ((*cpython_tags((python.major, python.minor), (interpreter,), platforms), *compatible_tags((python.major, python.minor), interpreter, platforms)),)
        for package, source in ranked.select(environment=target.environment(python), tags=tags)
        if package.directory is None
        for wheel in (_wheel(package, source, target),)
    }
    return tuple(sorted(chosen.values(), key=lambda wheel: wheel.filename))


def _ranked(package: Package, /) -> Package:
    """Order wheels by build number, highest first, as selection keeps the first of equal tags."""
    return copy.replace(package, wheels=sorted(package.wheels, key=lambda wheel: parse_wheel_filename(wheel.filename)[2], reverse=True)) if package.wheels is not None else package


def _wheel(package: Package, source: object, target: _Target, /) -> PackageWheel:
    match source:
        case PackageWheel(url=str()):
            return source
        case _:
            raise ValueError(f"{package.name} {package.version}: no locked wheel loads on {target.platform}")


def _stage(stage: Path, /) -> None:
    request = msgspec.json.decode(sys.stdin.buffer.read(), type=_Request)
    lock = Pylock.from_dict(tomllib.loads(request.lock))
    built = {parse_wheel_filename(wheel.name)[0]: wheel for wheel in map(Path, request.wheels)}
    local = {package.name for package in lock.packages if package.directory is not None}
    _require(((bool(local - built.keys()), f"no build wrote a wheel of {', '.join(sorted(local - built.keys()))}"),))
    if local:
        _vendor(stage, tuple(built[name] for name in sorted(local)))
    sys.stdout.buffer.write(msgspec.json.encode(tuple({"url": wheel.url, "sha256": wheel.hashes["sha256"], "file": wheel.filename} for wheel in _selected(lock, request))))


def _seal(folder: Path, built: Path, /) -> None:
    """Rewrite an archive with fixed times, permissions, and member order, stored wheels first, as readers scan the end of an archive for its directory."""
    with ZipFile(built) as source, ZipFile(folder / built.name, "x", compresslevel=9) as sealed:
        for entry in sorted(source.infolist(), key=lambda entry: (entry.compress_type, entry.filename)):
            member = ZipInfo(entry.filename)
            member.compress_type, member.file_size = entry.compress_type, entry.file_size
            member.external_attr = (stat.S_IFREG | (0o755 if entry.external_attr >> 16 & stat.S_IXUSR else 0o644)) << 16
            with source.open(entry) as reader, sealed.open(member, "w") as writer:
                shutil.copyfileobj(reader, writer)


# --- [ENTRY_POINTS] ---------------------------------------------------------------------


def _main() -> None:
    match sys.argv[1:]:
        case ["stage", folder]:
            _stage(Path(folder).resolve(strict=True))
        case ["seal", folder, *archives]:
            run(amap, partial(run_sync, partial(_seal, Path(folder))), tuple(map(Path, archives)))
        case arguments:
            raise ValueError(f"unknown step: {arguments}")


if __name__ == "__main__":
    _main()

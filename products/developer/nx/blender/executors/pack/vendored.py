# /// script
# requires-python = ">=3.15"
# dependencies = ["anyio", "msgspec[toml]", "packaging"]
#
# [tool.uv]
# prerelease = "allow"
# ///
"""Stage private Python imports, select locked platform wheels, and seal the archives a Blender extension delivers."""

from enum import StrEnum
from functools import partial, reduce
from pathlib import Path, PurePath, PurePosixPath
import shutil
import stat
import sys
from zipfile import ZipFile, ZipInfo
lazy import ast
lazy from collections import Counter
lazy from collections.abc import Collection, Iterable, Iterator, Mapping, Sequence
lazy import copy
lazy from email.parser import BytesParser
lazy from io import BytesIO, StringIO
lazy from itertools import accumulate, filterfalse, pairwise
lazy from token import STRING
lazy from tokenize import detect_encoding, generate_tokens
lazy import tomllib
lazy from typing import Self

from anyio import amap, run
from anyio.to_thread import run_sync
import msgspec
lazy from packaging.markers import Environment, Marker
lazy from packaging.metadata import Metadata
lazy from packaging.pylock import PackageDirectory, PackageWheel, Pylock
lazy from packaging.specifiers import Specifier
lazy from packaging.tags import compatible_tags, cpython_tags, mac_platforms, parse_tag
lazy from packaging.utils import canonicalize_name, parse_wheel_filename
lazy from packaging.version import InvalidVersion, Version

# --- [VALUES] ---------------------------------------------------------------------------

_LEGACY_MANYLINUX = frozendict({"manylinux1": "2.5", "manylinux2010": "2.12", "manylinux2014": "2.17"})

# --- [TYPES] ----------------------------------------------------------------------------


class _Target(StrEnum):
    """Blender extension platforms and the CPython marker environment each describes."""

    sys_platform: str
    os_name: str
    platform_system: str
    platform_machine: str

    def __new__(cls, value: str, sys_platform: str, os_name: str, platform_system: str, platform_machine: str) -> Self:
        """Bind each Blender platform identifier to its CPython marker fields."""
        target = str.__new__(cls, value)
        target._value_ = value
        target.sys_platform = sys_platform
        target.os_name = os_name
        target.platform_system = platform_system
        target.platform_machine = platform_machine
        return target

    MACOS_ARM64 = "macos-arm64", "darwin", "posix", "Darwin", "arm64"
    MACOS_X64 = "macos-x64", "darwin", "posix", "Darwin", "x86_64"
    LINUX_X64 = "linux-x64", "linux", "posix", "Linux", "x86_64"
    LINUX_ARM64 = "linux-arm64", "linux", "posix", "Linux", "aarch64"
    WINDOWS_X64 = "windows-x64", "win32", "nt", "Windows", "AMD64"
    WINDOWS_ARM64 = "windows-arm64", "win32", "nt", "Windows", "ARM64"

    def environment(self, python: str, marker: str, /) -> Environment:
        """Derive the marker environment for this target, resolving its oldest `platform_release` through `Marker` when constrained."""
        build = partial(_fields, python, os_name=self.os_name, platform_machine=self.platform_machine, platform_system=self.platform_system, sys_platform=self.sys_platform)
        base = build()
        required = Marker(marker)
        if required.evaluate_prepared(base) or required.evaluate_prepared(build(platform_release="0")):
            return msgspec.convert(base, Environment)
        match next((candidate for version in _candidate_versions(required) if required.evaluate_prepared(candidate := build(platform_release=str(version)))), None):
            case None:
                raise ValueError(f"{self}: required environment {marker!r} does not match this platform")
            case matched:
                return msgspec.convert(matched, Environment)

    def platforms(self, release: str, glibc: str | None, locked: Collection[str], /) -> Iterable[str]:
        """Order the platform tags this target loads, newest system first and none under a lock stating no oldest system."""
        match self.sys_platform, release, glibc:
            case "darwin", version, _ if version and (darwin := Version(version).major) >= 4:
                macos = (10, darwin - 4) if darwin < 20 else (darwin - 9 if darwin < 25 else max(darwin, 26), 0)
                return mac_platforms(macos, self.platform_machine)
            case "linux", _, str(oldest):
                limit = Version(oldest)
                tagged = ((rank, name) for name in locked if (rank := _manylinux_rank(name, self.platform_machine)) is not None and rank[0] <= limit)
                return (*(name for _, name in sorted(tagged, reverse=True)), f"linux_{self.platform_machine}")
            case "win32", _, _:
                return (f"win_{self.platform_machine.lower()}",)
            case _:
                return ()


class _Request(msgspec.Struct, frozen=True):
    """Locked closure of an extension, the wheels its local packages built, and what its `uv.lock` requires of each platform."""

    lock: str
    wheels: tuple[str, ...]
    environments: Mapping[_Target, str]
    glibc: str | None = None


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


def _vendor(stage: Path, wheels: Collection[Path], /) -> None:
    staged = tuple(map(partial(_stage_wheel, stage), wheels))
    imports = sorted((name, path) for origins, _ in staged for name, path in origins.items())
    _require((left == right or right.startswith(f"{left}."), f"overlapping import ownership: {left}, {right}") for (left, _), (right, _) in pairwise(imports))
    files = tuple(entry for _, contents in staged for entry in contents)
    paths = Counter(path for path, _ in files)
    _require((count > 1, f"overlapping file {path}") for path, count in paths.items())
    sources = (*files, *((module, None) for module in stage.rglob("*.py")))
    mapping = dict(imports)
    portions = frozenset(mapping)

    async def apply() -> None:
        prepared = await amap(partial(run_sync, partial(_prepared, stage, portions)), sources)
        with (stage / "vendored-imports.toml").open("xb") as stream:
            await amap(partial(run_sync, partial(_write, paths.keys())), (entry for entry in prepared if entry is not None))
            stream.write(msgspec.toml.encode(mapping, order="sorted"))

    run(apply)


def _stage_wheel(stage: Path, wheel: Path, /) -> tuple[dict[str, str], tuple[tuple[Path, bytes], ...]]:
    name, version, _, tags = parse_wheel_filename(wheel.name)
    _require(((not tags >= parse_tag("py3-none-any"), f"{wheel}: expected py3-none-any wheel tags"),))

    with ZipFile(wheel) as archive:
        members = archive.infolist()
        entries = frozenset(entry.filename for entry in members)
        _require(((len(entries) != len(members), f"{wheel}: duplicate archive members"),))
        metadata_file = _sole((entry for entry in entries if entry.count("/") == 1 and entry.endswith(".dist-info/METADATA")), f"{wheel} METADATA")
        dist_info = metadata_file.removesuffix("/METADATA")
        metadata = Metadata.from_email(archive.read(metadata_file))
        wheel_info = BytesParser().parsebytes(archive.read(f"{dist_info}/WHEEL"))
        tagged = frozenset(tag for value in wheel_info.get_all("Tag", ()) for tag in parse_tag(value))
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
    """Point each import of a vendored portion at the copy staged under the extension's own package, editing the UTF-8 form `ast` counts columns in."""
    roots = frozenset(portion.partition(".")[0] for portion in portions)
    encoding, _ = detect_encoding(BytesIO(source).readline)
    text = source.decode(encoding)
    encoded = text.encode()
    lines = (0, *accumulate(map(len, encoded.splitlines(keepends=True))))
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
                start = encoded.index(root.encode(), lines[node.lineno - 1] + node.col_offset + len("from"))
                return start, start, b"." * levels
            case ast.Import(names=names, end_lineno=int(last), end_col_offset=int(end)) if any(alias.name.partition(".")[0] in roots for alias in names):
                return lines[node.lineno - 1] + node.col_offset, lines[last - 1] + end, "; ".join(map(bound, names)).encode()
            case _:
                return None

    edits = (found for node in ast.walk(ast.parse(text, str(module))) if (found := edit(node)) is not None)
    return reduce(lambda held, found: held[: found[0]] + found[2] + held[found[1] :], sorted(edits, reverse=True), encoded).decode().encode(encoding)


def _write(added: Collection[Path], entry: tuple[Path, bytes], /) -> None:
    path, contents = entry
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("xb" if path in added else "wb") as stream:
        stream.write(contents)


def _fields(python: str, /, *, os_name: str = "posix", platform_machine: str = "", platform_release: str = "", platform_system: str = "", sys_platform: str = "") -> dict[str, str]:
    """Build complete CPython marker fields with no host leakage."""
    return {
        "implementation_name": "cpython",
        "implementation_version": f"{python}.0",
        "os_name": os_name,
        "platform_machine": platform_machine,
        "platform_python_implementation": "CPython",
        "platform_release": platform_release,
        "platform_system": platform_system,
        "platform_version": "",
        "python_full_version": f"{python}.0",
        "python_version": python,
        "sys_platform": sys_platform,
    }


def _candidate_versions(marker: Marker, /) -> tuple[Version, ...]:
    def parsed(literal: str, /) -> Version | None:
        try:
            return Version(str(ast.literal_eval(literal)).removesuffix(".*"))
        except InvalidVersion:
            return None

    found = (version for token in generate_tokens(StringIO(str(marker)).readline) if token.type == STRING and (version := parsed(token.string)) is not None)
    return tuple(sorted({candidate for version in found for candidate in (version, Version.from_parts(release=(*version.release, 1)), Version.from_parts(release=(version.major + 1,)))}))


def _manylinux_rank(tag: str, arch: str, /) -> tuple[Version, bool] | None:
    suffix = f"_{arch}"
    if not tag.endswith(suffix):
        return None
    prefix = tag.removesuffix(suffix)
    if (legacy := _LEGACY_MANYLINUX.get(prefix)) is not None:
        return (Version(legacy), False) if prefix == "manylinux2014" or arch in {"i686", "x86_64"} else None
    match prefix.split("_"):
        case ["manylinux", major, minor] if major.isascii() and major.isdecimal() and minor.isascii() and minor.isdecimal() and major == str(int(major)) and minor == str(int(minor)):
            return Version(f"{major}.{minor}"), True
        case _:
            return None


def _selected(lock: Pylock, request: _Request, /) -> Iterator[PackageWheel]:
    """Choose the locked wheel of each registry package per required environment, or the one loading everywhere under a lock requiring none."""
    match tuple(lock.requires_python or ()):
        case (Specifier(operator="==", version=stated),) if stated.endswith(".*") and (parsed := Version(stated.removesuffix(".*"))).epoch == 0 and len(parsed.release) == 2:
            major, minor = parsed.release
            python, version, interpreter = f"{major}.{minor}", (major, minor), f"cp{major}{minor}"
        case _:
            raise ValueError(f"requires-python {lock.requires_python}: expected a single Python minor as ==<major>.<minor>.*, the one interpreter the bundled wheels load in")
    parsed = {wheel.filename: parse_wheel_filename(wheel.filename) for package in lock.packages for wheel in package.wheels or ()}
    locked = {tag.platform for _, _, _, tags in parsed.values() for tag in tags}
    packages = tuple(
        copy.replace(package, wheels=sorted(package.wheels, key=lambda wheel: parsed[wheel.filename][2], reverse=True)) if package.wheels is not None else package for package in lock.packages
    )
    everywhere = copy.replace(lock, environments=None, packages=tuple(copy.replace(package, marker=None) for package in packages))
    ranked = copy.replace(lock, packages=packages) if request.environments else everywhere
    selections = (
        (
            (str(target), environment, tuple(target.platforms(environment["platform_release"], request.glibc, locked)))
            for target, marker in request.environments.items()
            for environment in (target.environment(python, marker),)
        )
        if request.environments
        else (("every platform", msgspec.convert(_fields(python), Environment), ()),)
    )
    for platform, environment, platforms in selections:
        for package, source in ranked.select(environment=environment, tags=(*cpython_tags(version, (interpreter,), platforms), *compatible_tags(version, interpreter, platforms))):
            match source:
                case PackageWheel(url=str()):
                    yield source
                case PackageDirectory():
                    continue
                case _:
                    raise ValueError(f"{package.name} {package.version}: no locked wheel loads on {platform} from the oldest system `required-environments` and `minimum-libc-version` state")


def _stage(stage: Path, /) -> None:
    request = msgspec.json.decode(sys.stdin.buffer.read(), type=_Request)
    lock = Pylock.from_dict(tomllib.loads(request.lock))
    built = {parse_wheel_filename(wheel.name)[0]: wheel for wheel in map(Path, request.wheels)}
    local = {package.name for package in lock.packages if package.directory is not None}
    _require(((bool(local - built.keys()), f"no build wrote a wheel of {', '.join(sorted(local - built.keys()))}"),))
    if local:
        _vendor(stage, tuple(built[name] for name in sorted(local)))
    chosen = {wheel.hashes["sha256"]: wheel for wheel in _selected(lock, request)}
    sys.stdout.buffer.write(msgspec.json.encode([{"url": wheel.url, "sha256": digest, "file": wheel.filename} for digest, wheel in chosen.items()]))


def _seal(folder: Path, built: Path, /) -> None:
    """Rewrite an archive with fixed times, permissions, and member order, placing the manifest first and stored wheels before other deflated files."""
    with ZipFile(built) as source, ZipFile(folder / built.name, "x", compresslevel=9) as sealed:
        for entry in sorted(source.infolist(), key=lambda entry: (entry.filename != "blender_manifest.toml", entry.compress_type, entry.filename)):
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

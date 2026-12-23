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
from collections.abc import Collection, Iterable, Iterator, Mapping, Sequence
import copy
from email.parser import BytesParser
from functools import partial, reduce
from io import BytesIO
from itertools import accumulate, filterfalse, pairwise
from pathlib import Path, PurePath, PurePosixPath
import re
import shutil
import stat
import sys
from tokenize import detect_encoding
import tomllib
from zipfile import ZipFile, ZipInfo

from anyio import amap, run
from anyio.to_thread import run_sync
import msgspec
from packaging.markers import Environment
from packaging.metadata import Metadata
from packaging.pylock import Package, PackageDirectory, PackageWheel, Pylock
from packaging.tags import compatible_tags, cpython_tags, mac_platforms, parse_tag
from packaging.utils import canonicalize_name, parse_wheel_filename
from packaging.version import Version

# --- [TYPES] ----------------------------------------------------------------------------


class _Request(msgspec.Struct, frozen=True):
    """Locked closure of an extension, the wheels its local packages built, and what its `uv.lock` requires of each platform."""

    lock: str
    wheels: tuple[str, ...]
    environments: Mapping[str, str]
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
    prepared = run(amap, partial(run_sync, partial(_prepared, stage, frozenset(dict(imports)))), sources)
    with (stage / "vendored-imports.toml").open("xb") as stream:
        run(amap, partial(run_sync, partial(_write, paths.keys())), (entry for entry in prepared if entry is not None))
        stream.write(msgspec.toml.encode(dict(imports), order="sorted"))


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


def _environment(python: str, marker: str, /) -> Environment:
    """Answer markers for a required environment, leaving what it does not state empty in place of this host's value, as `uv` states each system by `sys_platform` alone."""
    stated = dict(re.findall(r"(\w+) == '([^']+)'", marker))
    known = {
        "implementation_name": "cpython",
        "implementation_version": f"{python}.0",
        "os_name": "nt" if stated.get("sys_platform") == "win32" else "posix",
        "platform_python_implementation": "CPython",
        "python_full_version": f"{python}.0",
        "python_version": python,
    }
    return msgspec.convert(dict.fromkeys(Environment.__required_keys__, "") | known | stated, Environment)


def _platforms(environment: Environment, glibc: str | None, locked: Collection[str], /) -> Iterable[str]:
    """Order the platform tags an environment loads, newest system first and none under a lock stating no oldest system, as Darwin 22 is macOS 13 and both share one number from 27 on."""
    machine = environment["platform_machine"]
    match environment["sys_platform"], environment["platform_release"], glibc:
        case "darwin", release, _ if release:
            darwin = Version(release).major
            return mac_platforms((darwin - 9 if darwin < 25 else max(darwin, 26), 0), machine)
        case "linux", _, str(oldest):
            tagged = ((Version(f"{found[1] or 0}.{found[2]}"), found[0]) for name in locked if (found := re.fullmatch(rf"manylinux(?:_(\d+)_)?(\d+)_{machine}", name)) is not None)
            return (*(name for needed, name in sorted(tagged, reverse=True) if needed <= Version(oldest)), f"linux_{machine}")
        case "win32", _, _:
            return (f"win_{machine.lower()}",)
        case _:
            return ()


def _selected(lock: Pylock, request: _Request, /) -> Iterator[PackageWheel]:
    """Choose the locked wheel of each registry package per required environment, or the one loading everywhere under a lock requiring none."""
    match re.fullmatch(r"==((\d+)\.(\d+))\.\*", str(lock.requires_python)):
        case None:
            raise ValueError(f"requires-python {lock.requires_python}: expected a single Python minor as ==<major>.<minor>.*, the one interpreter the bundled wheels load in")
        case minor:
            python, version, interpreter = minor[1], (int(minor[2]), int(minor[3])), f"cp{minor[2]}{minor[3]}"
    locked = {tag.platform for package in lock.packages for wheel in package.wheels or () for tag in parse_wheel_filename(wheel.filename)[3]}
    packages = tuple(map(_ranked, lock.packages))
    everywhere = copy.replace(lock, environments=None, packages=tuple(copy.replace(package, marker=None) for package in packages))
    ranked = copy.replace(lock, packages=packages) if request.environments else everywhere
    for platform, marker in (request.environments or {"every platform": ""}).items():
        environment = _environment(python, marker)
        platforms = tuple(_platforms(environment, request.glibc, locked))
        for package, source in ranked.select(environment=environment, tags=(*cpython_tags(version, (interpreter,), platforms), *compatible_tags(version, interpreter, platforms))):
            match source:
                case PackageWheel(url=str()):
                    yield source
                case PackageDirectory():
                    continue
                case _:
                    raise ValueError(f"{package.name} {package.version}: no locked wheel loads on {platform} from the oldest system `required-environments` and `minimum-libc-version` state")


def _ranked(package: Package, /) -> Package:
    """Order wheels by build number, highest first, as selection keeps the first of equal tags."""
    return copy.replace(package, wheels=sorted(package.wheels, key=lambda wheel: parse_wheel_filename(wheel.filename)[2], reverse=True)) if package.wheels is not None else package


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

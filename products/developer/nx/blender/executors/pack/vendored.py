# /// script
# requires-python = ">=3.15"
# dependencies = ["anyio", "libcst", "msgspec", "packaging"]
#
# [tool.uv]
# prerelease = "allow"
# ///
"""Stage private Python imports and identify unmodified platform wheels selected by uv."""

from collections.abc import Iterable, Sequence
from email.parser import BytesParser, Parser
from functools import partial, reduce
from importlib.metadata import distributions
from itertools import filterfalse, starmap
from pathlib import Path, PurePosixPath
import sys
import tomllib
from typing import Annotated, override
from zipfile import ZipFile, ZipInfo

from anyio import amap, run
from anyio.to_thread import run_sync
import libcst
from libcst.helpers import get_full_name_for_node_or_raise
import msgspec
from packaging.metadata import Metadata
from packaging.pylock import Pylock
from packaging.tags import parse_tag, Tag
from packaging.utils import canonicalize_name, parse_wheel_filename
from packaging.version import Version

# --- [MODELS] ---------------------------------------------------------------------------


class _LocalWheel(msgspec.Struct, frozen=True):
    name: Annotated[str, msgspec.Meta(min_length=1)]
    version: Annotated[str, msgspec.Meta(min_length=1)]
    imports: tuple[str, ...]
    namespaces: tuple[str, ...]
    wheel: Annotated[str, msgspec.Meta(min_length=1)]


class _Imports(libcst.CSTTransformer):
    def __init__(self, portions: frozenset[str], levels: int, /) -> None:
        self._portions = portions
        self._roots = frozenset(name.partition(".")[0] for name in portions)
        self._relative = (libcst.Dot(),) * levels

    def _owned(self, name: str, /) -> bool:
        return name in self._portions or any(name.startswith(f"{portion}.") for portion in self._portions)

    def _available(self, name: str, /) -> bool:
        return self._owned(name) or any(portion.startswith(f"{name}.") for portion in self._portions)

    @override
    def leave_ImportFrom(self, original_node: libcst.ImportFrom, updated_node: libcst.ImportFrom) -> libcst.ImportFrom:
        match original_node:
            case libcst.ImportFrom(relative=(), module=libcst.Attribute() | libcst.Name() as target, names=names) if (module := get_full_name_for_node_or_raise(target)).partition(".")[
                0
            ] in self._roots:
                leaves = ("*",) if isinstance(names, libcst.ImportStar) else tuple(alias.evaluated_name for alias in names)
                _require((not self._owned(module) and not self._available(name), f"import {name} is outside the vendored portions") for name in (f"{module}.{leaf}" for leaf in leaves))
                return updated_node.with_changes(relative=self._relative)
            case _:
                return updated_node

    @override
    def leave_Import(self, original_node: libcst.Import, updated_node: libcst.Import) -> libcst.Import | libcst.FlattenSentinel[libcst.BaseSmallStatement]:
        entries = tuple((alias, alias.evaluated_name) for alias in updated_node.names)
        return libcst.FlattenSentinel(starmap(self._import, entries)) if any(name.partition(".")[0] in self._roots for _, name in entries) else updated_node

    def _import(self, alias: libcst.ImportAlias, name: str, /) -> libcst.BaseSmallStatement:
        """Rebind one vendored import through `__import__`, as a nonempty `fromlist` returns the named module even where its parent exports a same-named attribute."""
        match name.partition(".")[0]:
            case root if root not in self._roots:
                return libcst.Import((alias.with_changes(comma=libcst.MaybeSentinel.DEFAULT),))
            case root if self._available(name):
                binding = alias.evaluated_alias
                fromlist = (libcst.Arg(libcst.Tuple((libcst.Element(libcst.SimpleString('"__name__"')),)), keyword=libcst.Name("fromlist")),) if binding is not None else ()
                args = (
                    libcst.Arg(libcst.SimpleString(repr(name))),
                    libcst.Arg(libcst.Call(libcst.Name("globals"))),
                    *fromlist,
                    libcst.Arg(libcst.Integer(str(len(self._relative))), keyword=libcst.Name("level")),
                )
                return libcst.Assign((libcst.AssignTarget(libcst.Name(binding or root)),), libcst.Call(libcst.Name("__import__"), args))
            case _:
                raise ValueError(f"import {name} is outside the vendored portions")


# --- [CONSTANTS] ------------------------------------------------------------------------

_PURE = parse_tag("py3-none-any")

# --- [OPERATIONS] -----------------------------------------------------------------------


def _require(checks: Iterable[tuple[bool, str]], /) -> None:
    match tuple(message for refused, message in checks if refused):
        case (first, *_):
            raise ValueError(first)
        case _:
            return


def _sole[T](items: Iterable[T], subject: str, /) -> T:
    match tuple(items):
        case (only,):
            return only
        case found:
            raise ValueError(f"{subject}: expected 1 entry, found {len(found)}")


def _import_fields(values: Sequence[str], /) -> frozendict[str, str]:
    fields = frozendict({name.strip(): annotation.strip() for value in values for name, _, annotation in (value.partition(";"),)})
    _require(((len(fields) != len(values), f"duplicate import declarations: {values}"),))
    return fields


def _stage_wheel(stage: Path, staged: tuple[frozendict[str, str], frozendict[Path, bytes]], local: _LocalWheel, /) -> tuple[frozendict[str, str], frozendict[Path, bytes]]:
    origins, files = staged
    wheel = Path(local.wheel)
    name, version, _, tags = parse_wheel_filename(wheel.name)
    _require((((name, version) != (canonicalize_name(local.name), Version(local.version)) or not tags >= _PURE, f"{wheel}: expected {local.name}=={local.version} with py3-none-any wheel tags"),))

    with ZipFile(wheel) as archive:
        members = archive.infolist()
        entries = frozenset(entry.filename for entry in members)
        _require(((len(entries) != len(members), f"{wheel}: duplicate archive members"),))
        metadata_file = _sole((entry for entry in entries if entry.endswith(".dist-info/METADATA")), f"{wheel} METADATA")
        dist_info = metadata_file.removesuffix("/METADATA")
        metadata = Metadata.from_email(archive.read(metadata_file))
        wheel_info = BytesParser().parsebytes(archive.read(f"{dist_info}/WHEEL"))
        tagged = _tags(wheel_info.get_all("Tag", ()))
        portions = _import_fields(metadata.import_names or ())
        namespaces = _import_fields(metadata.import_namespaces or ())
        roots = frozendict({PurePosixPath(*portion.split(".")): portion for portion in portions})
        parents = frozenset(parent for root in roots for parent in root.parents if parent.parts)
        notices = frozendict({f"{dist_info}/licenses/{license_path}": PurePosixPath("licenses", name, license_path) for license_path in metadata.license_files or ()})
        missing_licenses = notices.keys() - entries
        _require((
            ((canonicalize_name(metadata.name), metadata.version, wheel_info["Root-Is-Purelib"], tagged) != (name, version, "true", tags), f"{wheel}: metadata disagrees with the expected pure wheel"),
            (portions != _import_fields(local.imports) or namespaces != _import_fields(local.namespaces), f"{wheel}: import metadata disagrees with the manifest"),
            (
                namespaces.keys() != {".".join(parent.parts) for parent in parents} or any((parent / "__init__.py").as_posix() in entries or parent in roots for parent in parents),
                f"{wheel}: invalid implicit namespace",
            ),
            (any(left == right or left.startswith(f"{right}.") or right.startswith(f"{left}.") for left in portions for right in origins), f"{wheel}: overlapping import ownership"),
            (bool(missing_licenses), f"{wheel}: missing license files {sorted(missing_licenses)}"),
        ))
        installed = frozendict({portion: _sole(frozenset(((root / "__init__.py").as_posix(), root.with_suffix(".py").as_posix())) & entries, f"{wheel} {portion}") for root, portion in roots.items()})
        module_paths = frozenset(root.with_suffix(".py") for root in roots)
        plan = tuple(
            (entry, member, destination, stage / destination)
            for entry in filterfalse(ZipInfo.is_dir, members)
            for member in (PurePosixPath(entry.filename),)
            if entry.filename in notices or member.parts[:1] != (dist_info,)
            for destination in (notices.get(entry.filename, member),)
        )
        _require((
            *(
                check
                for entry, member, destination, target in plan
                for check in (
                    (
                        entry.filename not in notices and member not in module_paths and not any(member.is_relative_to(root) for root in roots),
                        f"{wheel}: {member} is outside its declared import portions",
                    ),
                    (
                        destination.is_absolute() or ".." in destination.parts or "\\" in entry.filename or not target.resolve().is_relative_to(stage) or target in files or target.exists(),
                        f"{wheel}: invalid or overlapping file {entry.filename}",
                    ),
                )
            ),
            (len({target for *_, target in plan}) != len(plan), f"{wheel}: duplicate extraction target"),
        ))
        return origins | installed, files | {target: archive.read(entry) for entry, _, _, target in plan}


def _relative(stage: Path, portions: frozenset[str], path: Path, source: bytes, /) -> bytes:
    return libcst.parse_module(source).visit(_Imports(portions, len(path.relative_to(stage).parts))).bytes if path.suffix == ".py" else source


def _written(stage: Path, portions: frozenset[str], entry: tuple[Path, bytes | None], /) -> int:
    """Write one staged file with its vendored imports made relative: a wheel file created whole, a stage module rewritten in place when its imports change."""
    match entry:
        case path, bytes(source):
            path.parent.mkdir(parents=True, exist_ok=True)
            with path.open("xb") as stream:
                return stream.write(_relative(stage, portions, path, source))
        case path, None if (rewritten := _relative(stage, portions, path, source := path.read_bytes())) != source:
            return path.write_bytes(rewritten)
        case _:
            return 0


def _tags(values: Iterable[str], /) -> frozenset[Tag]:
    return frozenset(tag for value in values for tag in parse_tag(value))


def _selected(registry: Path, /) -> tuple[dict[str, str], ...]:
    """Match uv's installed platform selections to the locked wheel files, including compressed tags and build numbers."""
    with registry.open("rb") as stream:
        lock = Pylock.from_dict(tomllib.load(stream))
    candidates = tuple(
        ((name, version, "".join(map(str, build)), tags), (wheel.url, wheel.hashes["sha256"], wheel.filename))
        for package in lock.packages
        for wheel in package.wheels or ()
        if wheel.url is not None
        for name, version, build, tags in (parse_wheel_filename(wheel.filename),)
    )
    selected = frozenset(
        (canonicalize_name(dist.name), Version(dist.version), header.get("Build", ""), _tags(header.get_all("Tag", ())))
        for dist in distributions(path=[str(directory) for directory in registry.parent.iterdir() if directory.is_dir()])
        for header in (Parser().parsestr(dist.read_text("WHEEL") or ""),)
    )
    return tuple({"url": url, "sha256": digest, "file": name} for url, digest, name in sorted(_sole({info for key, info in candidates if key == selection}, str(selection)) for selection in selected))


def _vendor(stage: Path, inputs: tuple[_LocalWheel, ...], /) -> None:
    origins, files = reduce(partial(_stage_wheel, stage), inputs, (frozendict[str, str](), frozendict[Path, bytes]()))
    run(amap, partial(run_sync, partial(_written, stage, frozenset(origins))), (*files.items(), *((module, None) for module in stage.rglob("*.py"))))
    with (stage / "vendored-imports.toml").open("x", encoding="utf-8") as stream:
        stream.writelines(f"{msgspec.json.encode(name).decode()} = {msgspec.json.encode(origins[name]).decode()}\n" for name in sorted(origins))


# --- [COMPOSITION] ----------------------------------------------------------------------


def _main() -> None:
    stage, registry = map(Path, sys.argv[1:])
    inputs = msgspec.json.decode(sys.stdin.buffer.read(), type=tuple[_LocalWheel, ...])
    if inputs:
        _vendor(stage.resolve(strict=True), inputs)
    sys.stdout.buffer.write(msgspec.json.encode(_selected(registry) if registry.is_file() else ()))


if __name__ == "__main__":
    _main()

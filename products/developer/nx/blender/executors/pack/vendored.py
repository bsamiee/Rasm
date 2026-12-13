# /// script
# requires-python = ">=3.15"
# dependencies = ["anyio", "libcst", "msgspec", "packaging"]
#
# [tool.uv]
# prerelease = "allow"
# ///
"""Stage declared pure-Python wheel portions under the extension's private package."""

from collections import deque
from collections.abc import Sequence
from email.parser import BytesParser
from functools import partial, reduce
from itertools import filterfalse, starmap
from pathlib import Path, PurePosixPath
from shutil import copyfileobj
import sys
from typing import override
from zipfile import ZipFile, ZipInfo

from anyio import amap, run
from anyio.to_process import run_sync
import libcst
from libcst.helpers import get_full_name_for_node_or_raise
import msgspec
from packaging.metadata import Metadata
from packaging.tags import parse_tag
from packaging.utils import canonicalize_name, parse_wheel_filename
from packaging.version import Version

# --- [MODELS] ---------------------------------------------------------------------------


class _LocalWheel(msgspec.Struct, frozen=True):
    name: str
    version: str
    imports: tuple[str, ...]
    namespaces: tuple[str, ...]
    wheel: str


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
            case libcst.ImportFrom(relative=(), module=target, names=names) if target is not None and (module := get_full_name_for_node_or_raise(target)).partition(".")[0] in self._roots:
                imports = ("*",) if isinstance(names, libcst.ImportStar) else tuple(alias.evaluated_name for alias in names)
                missing = next((name for leaf in imports if not self._available(name := f"{module}.{leaf}")), None) if not self._owned(module) else None
            case _:
                return updated_node
        match missing:
            case str():
                raise ValueError(f"import {missing} is outside the vendored portions")
        return updated_node.with_changes(relative=self._relative)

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
                fromlist = ', fromlist=("__name__",)' if binding is not None else ""
                imported = libcst.parse_expression(f"__import__({name!r}, globals(){fromlist}, level={len(self._relative)})")
                return libcst.Assign((libcst.AssignTarget(libcst.Name(binding or root)),), imported)
            case _:
                raise ValueError(f"import {name} is outside the vendored portions")


# --- [OPERATIONS] -----------------------------------------------------------------------


def _import_fields(values: Sequence[str], /) -> dict[str, str]:
    fields = {name.strip(): annotation.strip() for value in values for name, _, annotation in (value.partition(";"),)}
    match len(fields) == len(values):
        case True:
            return fields
        case False:
            raise ValueError(f"duplicate import declarations: {values}")


def _stage_wheel(stage: Path, origins: dict[str, str], local: _LocalWheel, /) -> dict[str, str]:
    wheel = Path(local.wheel)
    name, version, _, tags = parse_wheel_filename(wheel.name)
    match (name, version) == (canonicalize_name(local.name), Version(local.version)) and parse_tag("py3-none-any") <= tags:
        case False:
            raise ValueError(f"{wheel}: expected {local.name}=={local.version} with py3-none-any wheel tags")

    with ZipFile(wheel) as archive:
        members = archive.infolist()
        entries = {entry.filename for entry in members}
        match len(entries) == len(members):
            case False:
                raise ValueError(f"{wheel}: duplicate archive members")
        (metadata_file,) = (entry for entry in entries if entry.endswith(".dist-info/METADATA"))
        dist_info = metadata_file.removesuffix("/METADATA")
        metadata = Metadata.from_email(archive.read(metadata_file))
        wheel_info = BytesParser().parsebytes(archive.read(f"{dist_info}/WHEEL"))
        tagged = frozenset(tag for value in wheel_info.get_all("Tag", ()) for tag in parse_tag(value))
        match (canonicalize_name(metadata.name), metadata.version, wheel_info["Root-Is-Purelib"], tagged) == (name, version, "true", tags):
            case False:
                raise ValueError(f"{wheel}: metadata disagrees with the expected pure wheel")

        portions = _import_fields(metadata.import_names or ())
        namespaces = _import_fields(metadata.import_namespaces or ())
        roots = {PurePosixPath(*portion.split(".")): portion for portion in portions}
        parents = {parent for root in roots for parent in root.parents if parent.parts}
        match portions, namespaces:
            case found, implicit if found != _import_fields(local.imports) or implicit != _import_fields(local.namespaces):
                raise ValueError(f"{wheel}: import metadata disagrees with the manifest")
            case _, implicit if implicit.keys() != {".".join(parent.parts) for parent in parents} or any((parent / "__init__.py").as_posix() in entries or parent in roots for parent in parents):
                raise ValueError(f"{wheel}: invalid implicit namespace")
            case found, _ if any(left == right or left.startswith(f"{right}.") or right.startswith(f"{left}.") for left in found for right in origins):
                raise ValueError(f"{wheel}: overlapping import ownership")

        modules = {root: root.with_suffix(".py") for root in roots}
        installed = {portion: origin for root, portion in roots.items() for (origin,) in ({(root / "__init__.py").as_posix(), modules[root].as_posix()}.intersection(entries),)}
        notices = {f"{dist_info}/licenses/{license_path}": PurePosixPath("licenses", name, license_path) for license_path in metadata.license_files or ()}
        match notices.keys() - entries:
            case missing if missing:
                raise ValueError(f"{wheel}: missing license files {sorted(missing)}")

        module_paths = frozenset(modules.values())

        def extract(entry: ZipInfo, member: PurePosixPath, /) -> None:
            destination = notices.get(entry.filename, member)
            target = stage / destination
            match entry.filename in notices, destination:
                case False, _ if member not in module_paths and not any(member.is_relative_to(root) for root in roots):
                    raise ValueError(f"{wheel}: {member} is outside its declared import portions")
                case _, path if path.is_absolute() or ".." in path.parts or "\\" in entry.filename or not target.resolve().is_relative_to(stage) or target.exists():
                    raise ValueError(f"{wheel}: invalid or overlapping file {entry.filename}")
            target.parent.mkdir(parents=True, exist_ok=True)
            with archive.open(entry) as source, target.open("xb") as stream:
                copyfileobj(source, stream)

        files = ((entry, member) for entry in filterfalse(ZipInfo.is_dir, members) for member in (PurePosixPath(entry.filename),) if entry.filename in notices or member.parts[:1] != (dist_info,))
        deque(starmap(extract, files), maxlen=0)
        return origins | installed


def _rewrite(stage: Path, portions: frozenset[str], module: Path, /) -> None:
    source = module.read_bytes()
    rewritten = libcst.parse_module(source).visit(_Imports(portions, len(module.relative_to(stage).parts))).bytes
    match source == rewritten:
        case False:
            module.write_bytes(rewritten)


# --- [COMPOSITION] ----------------------------------------------------------------------


def _main() -> None:
    (stage_arg,) = sys.argv[1:]
    stage = Path(stage_arg).resolve(strict=True)
    inputs = msgspec.json.decode(sys.stdin.buffer.read(), type=tuple[_LocalWheel, ...])
    origins = reduce(partial(_stage_wheel, stage), inputs, dict[str, str]())
    rewrite = partial(_rewrite, stage, frozenset(origins))
    run(amap, partial(run_sync, rewrite), stage.rglob("*.py"))
    with (stage / "vendored-imports.toml").open("x", encoding="utf-8") as stream:
        stream.writelines(f"'{name}' = '{origins[name]}'\n" for name in sorted(origins))


if __name__ == "__main__":
    _main()

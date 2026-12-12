# /// script
# requires-python = "==3.13.*"
# dependencies = ["anyio>=4.16.0", "libcst==1.9.0", "msgspec==0.23.0", "packaging==26.4"]
# ///
"""Stage declared pure-Python wheel portions under the extension's private package."""

from collections.abc import Sequence
from email.parser import BytesParser
from functools import partial
from itertools import starmap
from pathlib import Path, PurePosixPath
import sys
from typing import override
from zipfile import ZipFile

from anyio import amap, run
from anyio.to_process import run_sync
import libcst as cst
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


class _Imports(cst.CSTTransformer):
    def __init__(self, portions: frozenset[str], levels: int, /) -> None:
        self._portions = portions
        self._roots = frozenset(name.partition(".")[0] for name in portions)
        self._relative = (cst.Dot(),) * levels

    def _owned(self, name: str, /) -> bool:
        return name in self._portions or any(name.startswith(f"{portion}.") for portion in self._portions)

    def _available(self, name: str, /) -> bool:
        return self._owned(name) or any(portion.startswith(f"{name}.") for portion in self._portions)

    @override
    def leave_ImportFrom(self, original_node: cst.ImportFrom, updated_node: cst.ImportFrom) -> cst.ImportFrom:
        module = get_full_name_for_node_or_raise(original_node.module) if original_node.module is not None else ""
        if original_node.relative or module.partition(".")[0] not in self._roots:
            return updated_node
        if not self._owned(module):
            names = original_node.names
            imports = ("*",) if isinstance(names, cst.ImportStar) else tuple(get_full_name_for_node_or_raise(alias.name) for alias in names)
            if (missing := next((name for leaf in imports if not self._available(name := f"{module}.{leaf}")), None)) is not None:
                raise ValueError(f"import {missing} is outside the vendored portions")
        return updated_node.with_changes(relative=self._relative)

    @override
    def leave_Import(self, original_node: cst.Import, updated_node: cst.Import) -> cst.Import | cst.FlattenSentinel[cst.BaseSmallStatement]:
        entries = tuple((alias, get_full_name_for_node_or_raise(alias.name)) for alias in updated_node.names)
        if all(name.partition(".")[0] not in self._roots for _, name in entries):
            return updated_node
        return cst.FlattenSentinel(starmap(self._import, entries))

    def _import(self, alias: cst.ImportAlias, name: str, /) -> cst.BaseSmallStatement:
        if (root := name.partition(".")[0]) not in self._roots:
            return cst.Import((alias.with_changes(comma=cst.MaybeSentinel.DEFAULT),))
        if not self._available(name):
            raise ValueError(f"import {name} is outside the vendored portions")
        if alias.asname is None:
            return cst.Assign((cst.AssignTarget(cst.Name(root)),), cst.parse_expression(f"__import__({name!r}, globals(), level={len(self._relative)})"))
        match alias.name:
            case cst.Name() as leaf:
                return cst.ImportFrom(None, (cst.ImportAlias(leaf, alias.asname),), relative=self._relative)
            case cst.Attribute(value=(cst.Name() | cst.Attribute()) as parent, attr=leaf):
                return cst.ImportFrom(parent, (cst.ImportAlias(leaf, alias.asname),), relative=self._relative)
            case _:
                raise ValueError(f"invalid import name {name}")


# --- [OPERATIONS] -----------------------------------------------------------------------


def _import_fields(values: Sequence[str], /) -> dict[str, str]:
    return {name.strip(): annotation.strip() for value in values for name, _, annotation in (value.partition(";"),)}


def _stage_wheels(stage: Path, inputs: tuple[_LocalWheel, ...], /) -> dict[str, str]:
    origins: dict[str, str] = {}
    for local in inputs:
        wheel = Path(local.wheel)
        name, version, _, tags = parse_wheel_filename(wheel.name)
        if (name, version) != (canonicalize_name(local.name), Version(local.version)) or tags != parse_tag("py3-none-any"):
            raise ValueError(f"{wheel}: expected {local.name}=={local.version} with py3-none-any wheel tags")

        with ZipFile(wheel) as archive:
            entries = frozenset(archive.namelist())
            (metadata_file,) = (entry for entry in entries if entry.endswith(".dist-info/METADATA"))
            dist_info = metadata_file.removesuffix("/METADATA")
            metadata = Metadata.from_email(archive.read(metadata_file))
            wheel_info = BytesParser().parsebytes(archive.read(f"{dist_info}/WHEEL"))
            tagged = frozenset(tag for value in wheel_info.get_all("Tag", ()) for tag in parse_tag(value))
            if canonicalize_name(metadata.name) != name or metadata.version != version or wheel_info["Root-Is-Purelib"] != "true" or tagged != tags:
                raise ValueError(f"{wheel}: metadata disagrees with the expected pure wheel")

            portions = _import_fields(metadata.import_names or ())
            namespaces = _import_fields(metadata.import_namespaces or ())
            roots = {PurePosixPath(*portion.split(".")): portion for portion in portions}
            parents = {parent for root in roots for parent in root.parents if parent.parts}
            fields = ((portions, local.imports), (namespaces, local.namespaces))
            if any(len(found) != len(expected) or found != _import_fields(expected) for found, expected in fields):
                raise ValueError(f"{wheel}: import metadata disagrees with the manifest")
            if namespaces.keys() != {".".join(parent.parts) for parent in parents} or any((parent / "__init__.py").as_posix() in entries or parent in roots for parent in parents):
                raise ValueError(f"{wheel}: invalid implicit namespace")
            if any(left == right or left.startswith(f"{right}.") or right.startswith(f"{left}.") for left in portions for right in origins):
                raise ValueError(f"{wheel}: overlapping import ownership")
            if len(entries) != len(archive.infolist()):
                raise ValueError(f"{wheel}: duplicate archive members")
            for root, portion in roots.items():
                (origin,) = (entry for entry in ((root / "__init__.py").as_posix(), root.with_suffix(".py").as_posix()) if entry in entries)
                origins[portion] = origin

            notices = {f"{dist_info}/licenses/{license_path}": PurePosixPath("licenses", name, license_path) for license_path in metadata.license_files or ()}
            missing = notices.keys() - entries
            if missing:
                raise ValueError(f"{wheel}: missing license files {sorted(missing)}")
            for entry in archive.infolist():
                member = PurePosixPath(entry.filename)
                if entry.is_dir():
                    continue
                if entry.filename in notices:
                    destination = notices[entry.filename]
                elif member.parts[0] == dist_info:
                    continue
                elif any(member.is_relative_to(root) or member == root.with_suffix(".py") for root in roots):
                    destination = member
                else:
                    raise ValueError(f"{wheel}: {member} is outside its declared import portions")
                target = stage / destination
                if destination.is_absolute() or ".." in destination.parts or "\\" in entry.filename or not target.resolve().is_relative_to(stage) or target.exists():
                    raise ValueError(f"{wheel}: invalid or overlapping file {entry.filename}")
                target.parent.mkdir(parents=True, exist_ok=True)
                with target.open("xb") as stream:
                    stream.write(archive.read(entry))
    return origins


def _rewrite(stage: Path, portions: frozenset[str], module: Path, /) -> None:
    source = module.read_bytes()
    rewritten = cst.parse_module(source).visit(_Imports(portions, len(module.relative_to(stage).parts))).bytes
    if source != rewritten:
        module.write_bytes(rewritten)


# --- [COMPOSITION] ----------------------------------------------------------------------


def _main() -> None:
    (stage_arg,) = sys.argv[1:]
    stage = Path(stage_arg).resolve(strict=True)
    origins = _stage_wheels(stage, msgspec.json.decode(sys.stdin.buffer.read(), type=tuple[_LocalWheel, ...]))
    rewrite = partial(_rewrite, stage, frozenset(origins))
    run(amap, partial(run_sync, rewrite), stage.rglob("*.py"))
    with (stage / "vendored-imports.toml").open("x", encoding="utf-8") as stream:
        stream.writelines(f"'{name}' = '{origins[name]}'\n" for name in sorted(origins))


if __name__ == "__main__":
    _main()

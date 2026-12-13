# /// script
# requires-python = ">=3.15"
# dependencies = ["anyio", "libcst", "msgspec", "packaging"]
#
# [tool.uv]
# prerelease = "allow"
# ///
"""Stage declared pure-Python wheel portions under the extension's private package."""

from collections.abc import Sequence
from email.parser import BytesParser
from functools import partial
from itertools import starmap
from pathlib import Path, PurePosixPath
from shutil import copyfileobj
import sys
from typing import override
from zipfile import ZipFile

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
        if original_node.relative or original_node.module is None:
            return updated_node
        module = get_full_name_for_node_or_raise(original_node.module)
        if module.partition(".")[0] not in self._roots:
            return updated_node
        if not self._owned(module):
            names = original_node.names
            imports = ("*",) if isinstance(names, libcst.ImportStar) else tuple(alias.evaluated_name for alias in names)
            if (missing := next((name for leaf in imports if not self._available(name := f"{module}.{leaf}")), None)) is not None:
                raise ValueError(f"import {missing} is outside the vendored portions")
        return updated_node.with_changes(relative=self._relative)

    @override
    def leave_Import(self, original_node: libcst.Import, updated_node: libcst.Import) -> libcst.Import | libcst.FlattenSentinel[libcst.BaseSmallStatement]:
        entries = tuple((alias, alias.evaluated_name) for alias in updated_node.names)
        if all(name.partition(".")[0] not in self._roots for _, name in entries):
            return updated_node
        return libcst.FlattenSentinel(starmap(self._import, entries))

    def _import(self, alias: libcst.ImportAlias, name: str, /) -> libcst.BaseSmallStatement:
        """Rebind one vendored import through `__import__`, as a nonempty `fromlist` returns the named module even where its parent exports a same-named attribute."""
        if (root := name.partition(".")[0]) not in self._roots:
            return libcst.Import((alias.with_changes(comma=libcst.MaybeSentinel.DEFAULT),))
        if not self._available(name):
            raise ValueError(f"import {name} is outside the vendored portions")
        binding = alias.evaluated_alias
        fromlist = ', fromlist=("__name__",)' if binding is not None else ""
        imported = libcst.parse_expression(f"__import__({name!r}, globals(){fromlist}, level={len(self._relative)})")
        return libcst.Assign((libcst.AssignTarget(libcst.Name(binding or root)),), imported)


# --- [OPERATIONS] -----------------------------------------------------------------------


def _import_fields(values: Sequence[str], /) -> dict[str, str]:
    fields = {name.strip(): annotation.strip() for value in values for name, _, annotation in (value.partition(";"),)}
    if len(fields) != len(values):
        raise ValueError(f"duplicate import declarations: {values}")
    return fields


def _stage_wheels(stage: Path, inputs: tuple[_LocalWheel, ...], /) -> dict[str, str]:
    origins: dict[str, str] = {}
    for local in inputs:
        wheel = Path(local.wheel)
        name, version, _, tags = parse_wheel_filename(wheel.name)
        if (name, version) != (canonicalize_name(local.name), Version(local.version)) or tags != parse_tag("py3-none-any"):
            raise ValueError(f"{wheel}: expected {local.name}=={local.version} with py3-none-any wheel tags")

        with ZipFile(wheel) as archive:
            members = archive.infolist()
            entries = {entry.filename for entry in members}
            if len(entries) != len(members):
                raise ValueError(f"{wheel}: duplicate archive members")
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
            if any(found != _import_fields(expected) for found, expected in fields):
                raise ValueError(f"{wheel}: import metadata disagrees with the manifest")
            if namespaces.keys() != {".".join(parent.parts) for parent in parents} or any((parent / "__init__.py").as_posix() in entries or parent in roots for parent in parents):
                raise ValueError(f"{wheel}: invalid implicit namespace")
            if any(left == right or left.startswith(f"{right}.") or right.startswith(f"{left}.") for left in portions for right in origins):
                raise ValueError(f"{wheel}: overlapping import ownership")
            for root, portion in roots.items():
                (origin,) = (entry for entry in ((root / "__init__.py").as_posix(), root.with_suffix(".py").as_posix()) if entry in entries)
                origins[portion] = origin

            notices = {f"{dist_info}/licenses/{license_path}": PurePosixPath("licenses", name, license_path) for license_path in metadata.license_files or ()}
            missing = notices.keys() - entries
            if missing:
                raise ValueError(f"{wheel}: missing license files {sorted(missing)}")
            for entry in members:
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
                with archive.open(entry) as source, target.open("xb") as stream:
                    copyfileobj(source, stream)
    return origins


def _rewrite(stage: Path, portions: frozenset[str], module: Path, /) -> None:
    source = module.read_bytes()
    rewritten = libcst.parse_module(source).visit(_Imports(portions, len(module.relative_to(stage).parts))).bytes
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

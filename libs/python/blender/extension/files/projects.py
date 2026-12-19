"""Blender project creation, configuration, and session transitions."""

from collections.abc import Mapping
from contextlib import ExitStack
from pathlib import Path
from types import MappingProxyType
from typing import Self, TYPE_CHECKING
from urllib.parse import SplitResult, urlsplit
from uuid import UUID, uuid4

import bpy
from expression import Error, Ok, option
import msgspec

from rasm.records.faults import accumulated, Fault, Outcome, Reason

from ..commands.native import called
from ..data.ids.ownership import retained
from ..data.rna.descriptors import Descriptor, Value
from ..data.rna.snapshots import assigned
from ..errors import HostReason
from .sessions import edited, restored, values_of

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

type VariableValue = Path | str | int | float

# --- [MODELS] ---------------------------------------------------------------------------


class ProjectLibrary(msgspec.Struct, frozen=True, kw_only=True):
    """A local project directory or online asset library with native import preferences."""

    name: str
    source: Path | SplitResult
    uuid: UUID | None = None
    method: "rna_enums.AssetImportMethodItems | None" = None
    enabled: bool | None = None
    relative: bool | None = None

    @classmethod
    def of(cls, row: bpy.types.ProjectAssetLibrary, /) -> Self:
        """Captures a library declaration independently of the loaded project."""
        return cls(
            name=row.name,
            source=urlsplit(row.remote_url) if row.use_remote_url else Path(row.path),
            uuid=UUID(row.uuid) if row.uuid else None,
            method=row.import_method,
            enabled=row.enabled,
            relative=row.use_relative_path,
        )


class Project(msgspec.Struct, frozen=True, kw_only=True):
    """Desired active project settings. Variable tuples carry a value and description."""

    name: str
    root: Path
    variables: Mapping[str, VariableValue | tuple[VariableValue, str]] = MappingProxyType({})
    libraries: tuple[ProjectLibrary, ...] = ()
    splash: Path | None = None
    color_config: Path | str | None = None

    @classmethod
    def of(cls, current: bpy.types.BlenderProject, /) -> Self:
        """Captures the project's native declarations for use after a session transition."""
        return cls(
            name=current.name,
            root=Path(current.root_path),
            variables=MappingProxyType({row.name: (value, row.description) for row in current.variables if (value := variable_value(row)) is not None}),
            libraries=tuple(map(ProjectLibrary.of, current.asset_libraries)),
            splash=Path(current.splash_image_path) if current.splash_image_path else None,
            color_config=current.ocio_config_path if current.ocio_config == "PATH" else current.ocio_config,
        )

    def created(self) -> Outcome[bpy.types.BlenderProject]:
        """Creates the project and configures it in the current blend session."""
        return called(bpy.ops.project.new, {"name": self.name, "directory": str(self.root)}).bind(lambda _: self.configured())

    def opened(self, *, use_factory_startup: bool = False) -> Outcome[bpy.types.BlenderProject]:
        """Replaces the blend session through project-open before applying configuration."""
        return called(bpy.ops.project.open, {"directory": str(self.root), "use_factory_startup": use_factory_startup}).bind(lambda _: self.configured())

    def configured(self) -> Outcome[bpy.types.BlenderProject]:
        """Applies settings to the matching active project and saves its configuration."""
        return (
            option
            .of_optional(bpy.data.project)
            .filter(lambda current: Path(current.root_path).resolve() == self.root.resolve())
            .to_result_with(lambda: Fault.of(Reason.ABSENT, self.root, member=bpy.types.BlenderProject.__name__))
            .bind(self._assigned)
        )

    def _assigned(self, current: bpy.types.BlenderProject) -> Outcome[bpy.types.BlenderProject]:
        color: dict[str, Value]
        match self.color_config:
            case None:
                color = {}
            case str(preset) if preset in Descriptor.of(bpy.types.BlenderProject, ("ocio_config",), bpy.types.EnumProperty).prop.enum_items:
                color = {"ocio_config": preset}
            case location:
                color = {"ocio_config": "PATH", "ocio_config_path": str(location)}
        fields: dict[str, Value] = {"name": self.name, **color, **({"splash_image_path": str(self.splash)} if self.splash is not None else {})}

        try:
            with ExitStack() as rollback:
                rollback.callback(setattr, current, "is_dirty", current.is_dirty)
                rollback.callback(setattr, current, "active_variable_index", current.active_variable_index)
                rollback.callback(setattr, current, "active_asset_library", current.active_asset_library)
                return retained(
                    edited(rollback, current, fields, *(("ocio_config_path",) if color else ()))
                    .bind(lambda _: accumulated(variable_placed(current.variables, rollback, name, value) for name, value in self.variables.items()))
                    .bind(lambda _: accumulated(library_placed(library, current, rollback) for library in self.libraries))
                    .bind(lambda _: called(bpy.ops.project.config_save, {}).map(lambda _: current) if current.is_dirty else Ok(current)),
                    rollback,
                )
        except (ReferenceError, RuntimeError, ValueError) as error:
            return Error(Fault.of(HostReason.REFUSED, self.root, error))


# --- [OPERATIONS] -----------------------------------------------------------------------


def library_placed(spec: ProjectLibrary, current: bpy.types.BlenderProject, scope: ExitStack, /) -> Outcome[None]:
    rows = current.asset_libraries
    match spec.source:
        case SplitResult():
            source, created, updated, remote = spec.source.geturl(), "remote_url", "remote_url", True
        case Path():
            source, created, updated, remote = str(spec.source), "directory", "path", False
    identity = str(spec.uuid) if spec.uuid is not None else ""
    prior = next((row for row in rows if (row.uuid == identity if identity else (row.name, row.use_remote_url) == (spec.name, remote))), None)
    fields: dict[str, Value] = {key: value for key, value in (("import_method", spec.method), ("enabled", spec.enabled), ("use_relative_path", spec.relative)) if value is not None}
    match prior:
        case None:
            row = rows.new(name=spec.name, uuid=identity or str(uuid4()), **{created: source})
            if row is None:
                return Error(Fault.of(Reason.ABSENT, rows, member=spec.name))
            scope.callback(rows.remove, row)
            return assigned(row, {(key,): value for key, value in fields.items()})
        case row if row.use_remote_url == remote:
            return edited(scope, row, {"name": spec.name, updated: source, **fields})
        case _:
            return Error(Fault.of(Reason.INVALID, spec.uuid, "asset library kind differs from the registered UUID"))


def variable_value(variable: bpy.types.ProjectVariable, /) -> VariableValue | None:
    match variable:
        case bpy.types.ProjectVariableFilepath(value=value) | bpy.types.ProjectVariableString(value=value, subtype="FILEPATH"):
            return Path(value)
        case bpy.types.ProjectVariableString(value=value) | bpy.types.ProjectVariableInteger(value=value) | bpy.types.ProjectVariableFloat(value=value):
            return value
        case _:
            return None


def variable_placed(rows: bpy.types.ProjectVariables, rollback: ExitStack, name: str, desired: VariableValue | tuple[VariableValue, str], /) -> Outcome[None]:
    index = rows.find(name)
    prior = rows[index] if index >= 0 else None
    value, description = desired if isinstance(desired, tuple) else (desired, prior.description if prior is not None else "")
    kind, fields = variable_fields(value, description)
    if prior is not None and prior.type == kind:
        return edited(rollback, prior, fields)

    item = rows.new(name, type=kind)
    if item is None:
        return Error(Fault.of(Reason.ABSENT, rows, member=name))
    replaced = rollback.enter_context(ExitStack())
    rollback.callback(rows.remove, item)

    def replace(_: None) -> Outcome[None]:
        if prior is None:
            return Ok(None)
        old_kind, old_fields = prior.type, values_of(prior, ("value", "description", "subtype"))

        def restore() -> None:
            restored(option.of_optional(rows.new(name, type=old_kind)).to_result_with(lambda: Fault.of(Reason.ABSENT, rows, member=name)).bind(lambda row: assigned(row, old_fields)))
            rows.move(len(rows) - 1, index)

        rows.remove(prior)
        replaced.callback(restore)
        return assigned(item, {("name",): name}).map(lambda _: rows.move(len(rows) - 1, index))

    return assigned(item, {(key,): value for key, value in fields.items()}).bind(replace)


def variable_fields(value: VariableValue, description: str, /) -> tuple["rna_enums.ProjectVariableTypeItems", dict[str, Value]]:
    match value:
        case Path() | str():
            return "STRING", {"description": description, "subtype": "FILEPATH" if isinstance(value, Path) else "NONE", "value": str(value)}
        case int():
            return "INTEGER", {"description": description, "value": value}
        case float():
            return "FLOAT", {"description": description, "value": value}


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Project", "ProjectLibrary"]

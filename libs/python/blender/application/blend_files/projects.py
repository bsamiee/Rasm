"""Blender projects: their variables, asset libraries, splash image and color configuration."""

from collections.abc import Mapping
from contextlib import ExitStack
from pathlib import Path
from types import MappingProxyType
from typing import Self, TYPE_CHECKING
from urllib.parse import SplitResult
from uuid import uuid4

import bpy
from expression import Error, Ok, option
import msgspec

from rasm.blend_files.assets.libraries import AssetLibrary
from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.operators import call_operator, OperatorValue
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import assigned, edited, values_of
from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.transactions import commit, unwrap

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------

type VariableValue = Path | str | int | float


class Project(msgspec.Struct, frozen=True, kw_only=True):
    """Settings of a project folder. A variable is its value, or its value and description.

    Variables and libraries the project holds beyond these stay as they are.
    """

    name: str
    root: Path
    variables: Mapping[str, VariableValue | tuple[VariableValue, str]] = MappingProxyType({})
    libraries: tuple[AssetLibrary, ...] = ()
    splash: Path | None = None
    color_config: Path | str | None = None

    @classmethod
    def current(cls) -> Self | None:
        """Reads the open project, `None` outside one."""
        held = bpy.data.project
        return (
            cls(
                name=held.name,
                root=Path(held.root_path),
                variables=MappingProxyType({row.name: (value, row.description) for row in held.variables if (value := _variable_value(row)) is not None}),
                libraries=tuple(map(AssetLibrary.of, held.asset_libraries)),
                splash=Path(held.splash_image_path) if held.splash_image_path else None,
                color_config=held.ocio_config_path if held.ocio_config == "PATH" else held.ocio_config,
            )
            if held is not None
            else None
        )

    def create(self, **options: OperatorValue) -> Outcome[bpy.types.BlenderProject]:
        """Makes the folder a project and applies the settings, under the options of `bpy.ops.project.new`."""
        return call_operator(bpy.ops.project.new, {**options, "name": self.name, "directory": str(self.root)}).bind(lambda _: self.apply())

    def open(self, **options: OperatorValue) -> Outcome[bpy.types.BlenderProject]:
        """Opens the project in place of the session's file and applies the settings, under the options of `bpy.ops.project.open`."""
        return call_operator(bpy.ops.project.open, {**options, "directory": str(self.root)}).bind(lambda _: self.apply())

    def apply(self) -> Outcome[bpy.types.BlenderProject]:
        """Writes the settings to the open project at `root` and saves it, leaving it as it was on a fault."""
        held = option.of_optional(bpy.data.project).filter(lambda project: Path(project.root_path).resolve() == self.root.resolve())
        return held.to_result_with(lambda: Fault.of(Reason.ABSENT, self.root, member=bpy.types.BlenderProject.__name__)).bind(self._applied)

    def _applied(self, project: bpy.types.BlenderProject, /) -> Outcome[bpy.types.BlenderProject]:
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
                rollback.callback(setattr, project, "is_dirty", project.is_dirty)
                rollback.callback(setattr, project, "active_variable_index", project.active_variable_index)
                rollback.callback(setattr, project, "active_asset_library", project.active_asset_library)
                return commit(
                    edited(rollback, project, fields, *(("ocio_config_path",) if color else ()))
                    .bind(lambda _: accumulated(_place_variable(project.variables, rollback, name, value) for name, value in self.variables.items()))
                    .bind(lambda _: accumulated(_place_library(library, project, rollback) for library in self.libraries))
                    .bind(lambda _: call_operator(bpy.ops.project.config_save, {}).map(lambda _: project) if project.is_dirty else Ok(project)),
                    rollback,
                )
        except (ReferenceError, RuntimeError, ValueError) as error:
            return Error(Fault.of(BlenderReason.REFUSED, self.root, error))


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [LIBRARIES]


def _place_library(library: AssetLibrary, project: bpy.types.BlenderProject, scope: ExitStack, /) -> Outcome[None]:
    """Adds a library, or edits the row with its UUID, else the one with its name and kind."""
    rows = project.asset_libraries
    match library.source:
        case SplitResult() as source:
            remote, place, location = True, "remote_url", source.geturl()
        case Path() as source:
            remote, place, location = False, "path", str(source)
    identity = str(library.uuid) if library.uuid is not None else ""
    prior = next((row for row in rows if (row.uuid == identity if identity else (row.name, row.use_remote_url) == (library.name, remote))), None)
    match prior:
        case None if remote and not location:
            return Error(Fault.of(Reason.ABSENT, library.name, member=place))
        case None:
            row = rows.new(name=library.name, uuid=identity or str(uuid4()), directory="" if remote else location, remote_url=location if remote else "")
            if row is None:
                return Error(Fault.of(Reason.ABSENT, rows, member=library.name))
            scope.callback(rows.remove, row)
            return assigned(row, {(name,): value for name, value in library.settings.items()})
        case row if row.use_remote_url == remote:
            return edited(scope, row, {"name": library.name, place: location, **library.settings})
        case _:
            return Error(Fault.of(Reason.INVALID, library.uuid, "asset library kind differs from the registered UUID"))


# --- [VARIABLES]


def _variable_value(variable: bpy.types.ProjectVariable, /) -> VariableValue | None:
    match variable:
        case bpy.types.ProjectVariableFilepath(value=value) | bpy.types.ProjectVariableString(value=value, subtype="FILEPATH"):
            return Path(value)
        case bpy.types.ProjectVariableString(value=value) | bpy.types.ProjectVariableInteger(value=value) | bpy.types.ProjectVariableFloat(value=value):
            return value
        case _:
            return None


def _variable_fields(value: VariableValue, description: str, /) -> tuple["rna_enums.ProjectVariableTypeItems", dict[str, Value]]:
    match value:
        case Path() | str():
            return "STRING", {"description": description, "subtype": "FILEPATH" if isinstance(value, Path) else "NONE", "value": str(value)}
        case int():
            return "INTEGER", {"description": description, "value": value}
        case float():
            return "FLOAT", {"description": description, "value": value}


def _place_variable(rows: bpy.types.ProjectVariables, rollback: ExitStack, name: str, desired: VariableValue | tuple[VariableValue, str], /) -> Outcome[None]:
    """Adds or changes a variable in its place. One that changes type is a new row, and the old one returns when `rollback` unwinds."""
    index = rows.find(name)
    prior = rows[index] if index >= 0 else None
    value, description = desired if isinstance(desired, tuple) else (desired, prior.description if prior is not None else "")
    kind, fields = _variable_fields(value, description)
    if prior is not None and prior.type == kind:
        return edited(rollback, prior, fields)

    item = rows.new(name, type=kind)
    if item is None:
        return Error(Fault.of(Reason.ABSENT, rows, member=name))

    with ExitStack() as candidate:
        candidate.callback(rows.remove, item)

        def inserted(_: None) -> Outcome[None]:
            if prior is None:
                rollback.enter_context(candidate.pop_all())
                return Ok(None)
            old_kind, old_fields = prior.type, values_of(prior, ("value", "description", "subtype"))

            def restore() -> None:
                unwrap(option.of_optional(rows.new(name, type=old_kind)).to_result_with(lambda: Fault.of(Reason.ABSENT, rows, member=name)).bind(lambda row: assigned(row, old_fields)))
                rows.move(len(rows) - 1, index)

            rows.remove(prior)
            rollback.callback(restore)
            rollback.enter_context(candidate.pop_all())
            return assigned(item, {("name",): name}).map(lambda _: rows.move(len(rows) - 1, index))

        return assigned(item, {(key,): value for key, value in fields.items()}).bind(inserted)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Project"]

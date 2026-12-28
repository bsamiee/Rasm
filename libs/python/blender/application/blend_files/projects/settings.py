"""Project creation, opening and library settings."""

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
from rasm.blend_files.projects.variables import variable_placed, variable_value, VariableValue

from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.operators import call_operator, OperatorValue
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import assigned, edited
from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.transactions import commit

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------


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

    def created(self, **options: OperatorValue) -> Outcome[bpy.types.BlenderProject]:
        """Creates the project and configures it in the current blend session."""
        return call_operator(bpy.ops.project.new, {**options, "name": self.name, "directory": str(self.root)}).bind(lambda _: self.configured())

    def opened(self, **options: OperatorValue) -> Outcome[bpy.types.BlenderProject]:
        """Replaces the blend session through project-open before applying configuration."""
        return call_operator(bpy.ops.project.open, {**options, "directory": str(self.root)}).bind(lambda _: self.configured())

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
                return commit(
                    edited(rollback, current, fields, *(("ocio_config_path",) if color else ()))
                    .bind(lambda _: accumulated(variable_placed(current.variables, rollback, name, value) for name, value in self.variables.items()))
                    .bind(lambda _: accumulated(library_placed(library, current, rollback) for library in self.libraries))
                    .bind(lambda _: call_operator(bpy.ops.project.config_save, {}).map(lambda _: current) if current.is_dirty else Ok(current)),
                    rollback,
                )
        except (ReferenceError, RuntimeError, ValueError) as error:
            return Error(Fault.of(BlenderReason.REFUSED, self.root, error))


# --- [OPERATIONS] -----------------------------------------------------------------------


def library_placed(spec: ProjectLibrary, current: bpy.types.BlenderProject, scope: ExitStack, /) -> Outcome[None]:
    rows = current.asset_libraries
    match spec.source:
        case SplitResult() as source:
            directory, url = "", source.geturl()
            remote, location = True, {"remote_url": url}
        case Path() as source:
            directory, url = str(source), ""
            remote, location = False, {"path": directory}
    identity = str(spec.uuid) if spec.uuid is not None else ""
    prior = next((row for row in rows if (row.uuid == identity if identity else (row.name, row.use_remote_url) == (spec.name, remote))), None)
    fields: dict[str, Value] = {key: value for key, value in (("import_method", spec.method), ("enabled", spec.enabled), ("use_relative_path", spec.relative)) if value is not None}
    match prior:
        case None if remote and not url:
            return Error(Fault.of(Reason.ABSENT, spec.name, member="remote_url"))
        case None:
            row = rows.new(name=spec.name, uuid=identity or str(uuid4()), directory=directory, remote_url=url)
            if row is None:
                return Error(Fault.of(Reason.ABSENT, rows, member=spec.name))
            scope.callback(rows.remove, row)
            return assigned(row, {(key,): value for key, value in fields.items()})
        case row if row.use_remote_url == remote:
            return edited(scope, row, {"name": spec.name, **location, **fields})
        case _:
            return Error(Fault.of(Reason.INVALID, spec.uuid, "asset library kind differs from the registered UUID"))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Project", "ProjectLibrary"]

"""Blender project creation, configuration, and session transitions."""

from collections.abc import Callable, Mapping
from contextlib import ExitStack
from functools import partial
from itertools import starmap
from pathlib import Path
from types import MappingProxyType
from typing import Literal, Self, TYPE_CHECKING
from urllib.parse import SplitResult, urlsplit
from uuid import UUID, uuid4

import bpy
from expression import Error, Ok, option
from expression.extra.result import catch
import msgspec

from rasm.records.faults import accumulated, Fault, Outcome, Reason

from ..commands.native import called
from ..data.ids.ownership import retained, tracked
from ..data.rna.descriptors import Value
from ..data.rna.paths import RnaPath, Struct
from ..data.rna.snapshots import assigned
from ..errors import HostReason

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

type VariableValue = Path | str | int | float

# --- [MODELS] ---------------------------------------------------------------------------


class ProjectLibrary(msgspec.Struct, frozen=True, kw_only=True):
    """A local project directory or an online asset library with native import preferences."""

    source: Path | SplitResult
    uuid: UUID | None = None
    method: "rna_enums.AssetImportMethodItems | None" = None
    enabled: bool | None = None
    relative: bool | None = None

    @classmethod
    def of(cls, library: bpy.types.ProjectAssetLibrary, /) -> Self:
        """Captures a library declaration before a project transition."""
        return cls(
            source=urlsplit(library.remote_url) if library.use_remote_url else Path(library.path),
            uuid=UUID(library.uuid) if library.uuid else None,
            method=library.import_method,
            enabled=library.enabled,
            relative=library.use_relative_path,
        )


class Project(msgspec.Struct, frozen=True, kw_only=True):
    """Desired Blender project settings. Variable tuples carry a value and a description."""

    name: str
    root: Path
    variables: Mapping[str, VariableValue | tuple[VariableValue, str]] = MappingProxyType({})
    libraries: Mapping[str, str | Path | ProjectLibrary] | tuple[tuple[str, ProjectLibrary], ...] = MappingProxyType({})
    splash: Path | None = None
    color_config: Path | str | None = None

    @classmethod
    def of(cls, current: bpy.types.BlenderProject, /) -> Self:
        """Captures a project's native declarations without holding RNA beyond the call."""
        return cls(
            name=current.name,
            root=Path(current.root_path),
            variables=MappingProxyType({item.name: (value, item.description) for item in current.variables if (value := variable_value(item)) is not None}),
            libraries=tuple((item.name, ProjectLibrary.of(item)) for item in current.asset_libraries),
            splash=Path(current.splash_image_path) if current.splash_image_path else None,
            color_config=current.ocio_config_path if current.ocio_config == "PATH" else current.ocio_config,
        )

    def created(self) -> Outcome[bpy.types.BlenderProject]:
        """Creates and configures a project without replacing the open blend file."""
        return called(bpy.ops.project.new, {"name": self.name, "directory": str(self.root)}).bind(lambda _: self.configured())

    def opened(self, *, use_factory_startup: bool = False) -> Outcome[bpy.types.BlenderProject]:
        """Starts a blend file in the existing project through Blender's project-open operator."""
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
        config = self.color_config
        preset_property = current.bl_rna.properties["ocio_config"]
        presets = preset_property.enum_items.keys() if isinstance(preset_property, bpy.types.EnumProperty) else ()
        config_key = "ocio_config" if isinstance(config, str) and config in presets else "ocio_config_path"
        settings: dict[RnaPath, Value] = {
            ("name",): self.name,
            **({("splash_image_path",): str(self.splash)} if self.splash is not None else {}),
            **({(config_key,): str(config)} if config is not None else {}),
        }
        with ExitStack() as cleanup:
            cleanup.callback(setattr, current, "is_dirty", current.is_dirty)
            cleanup.callback(setattr, current, "active_variable_index", current.active_variable_index)
            cleanup.callback(setattr, current, "active_asset_library", current.active_asset_library)

            def created[T](name: str, made: Callable[[], T | None]) -> Outcome[T]:
                return (
                    catch(made, exception=RuntimeError)()
                    .map_error(partial(Fault.of, HostReason.REFUSED, current, member=name))
                    .bind(lambda item: option.of_optional(item).to_result_with(lambda: Fault.of(Reason.ABSENT, current, member=name)))
                )

            def edited(item: Struct, fields: Mapping[RnaPath, Value]) -> Outcome[None]:
                cleanup.callback(assigned, item, {key: getattr(item, key[0]) for key in fields if isinstance(key[0], str)})
                return assigned(item, fields)

            def placed(name: str, variable: VariableValue | tuple[VariableValue, str]) -> Outcome[None]:
                variables = current.variables
                index = variables.find(name)
                prior = variables[index] if index >= 0 else None
                raw, description = variable if isinstance(variable, tuple) else (variable, prior.description if prior is not None else None)
                kind, fields = variable_fields(raw, description)
                if prior is not None and prior.type == kind:
                    return edited(prior, fields)

                previous = variable_value(prior) if prior is not None else None
                old_description = prior.description if prior is not None else None

                def installed(item: bpy.types.ProjectVariable) -> Outcome[None]:
                    def restore() -> None:
                        variables.remove(item)
                        if previous is not None and variables.find(name) < 0:
                            old_kind, old_fields = variable_fields(previous, old_description)
                            match created(name, lambda: variables.new(name, type=old_kind)).bind(lambda restored: assigned(restored, old_fields)):
                                case Error(faults):
                                    raise RuntimeError("\n".join(fault.message for fault in faults))
                                case Ok():
                                    variables.move(len(variables) - 1, index)

                    cleanup.callback(restore)

                    def replaced(_: None) -> Outcome[None]:
                        if prior is None:
                            return Ok(None)
                        return (
                            catch(variables.remove, exception=RuntimeError)(prior)
                            .map_error(partial(Fault.of, HostReason.REFUSED, current, member=name))
                            .bind(lambda _: assigned(item, {("name",): name}))
                            .map(lambda _: variables.move(len(variables) - 1, index))
                        )

                    return assigned(item, fields).bind(replaced)

                return created(name, lambda: variables.new(name, type=kind)).bind(installed)

            def library(name: str, desired: ProjectLibrary | Path | str) -> Outcome[None]:
                spec = desired if isinstance(desired, ProjectLibrary) else ProjectLibrary(source=Path(desired))
                rows = current.asset_libraries
                remote = isinstance(spec.source, SplitResult)
                existing = (
                    next((item for item in rows if item.uuid == str(spec.uuid)), None)
                    if spec.uuid is not None
                    else next((item for item in rows if item.name == name and item.use_remote_url == remote), None)
                )
                source = spec.source.geturl() if isinstance(spec.source, SplitResult) else str(spec.source)
                field = "remote_url" if remote else "path"
                fields: dict[RnaPath, Value] = {(key,): value for key, value in (("import_method", spec.method), ("enabled", spec.enabled), ("use_relative_path", spec.relative)) if value is not None}
                if existing is not None:
                    return (
                        edited(existing, {("name",): name, (field,): source, **fields})
                        if existing.use_remote_url == remote
                        else Error(Fault.of(Reason.INVALID, spec.uuid, "asset library kind differs from the registered UUID"))
                    )
                return tracked(cleanup, rows.remove, created(name, lambda: rows.new(name=name, uuid=str(spec.uuid or uuid4()), **({"remote_url": source} if remote else {"directory": source})))).bind(
                    lambda item: assigned(item, fields)
                )

            def save(_: tuple[None, ...]) -> Outcome[bpy.types.BlenderProject]:
                return called(bpy.ops.project.config_save, {}).map(lambda _: current) if current.is_dirty else Ok(current)

            definitions = self.libraries if isinstance(self.libraries, tuple) else self.libraries.items()
            return retained(
                edited(current, settings).bind(lambda _: accumulated(starmap(placed, self.variables.items()))).bind(lambda _: accumulated(starmap(library, definitions))).bind(save), cleanup
            )


# --- [OPERATIONS] -----------------------------------------------------------------------


def variable_value(variable: bpy.types.ProjectVariable, /) -> VariableValue | None:
    match variable:
        case bpy.types.ProjectVariableFilepath(value=value):
            return Path(value)
        case bpy.types.ProjectVariableString(value=value, subtype="FILEPATH"):
            return Path(value)
        case bpy.types.ProjectVariableString(value=value) | bpy.types.ProjectVariableInteger(value=value) | bpy.types.ProjectVariableFloat(value=value):
            return value
        case _:
            return None


def variable_fields(value: VariableValue, description: str | None, /) -> tuple[Literal["STRING", "INTEGER", "FLOAT"], Mapping[RnaPath, Value]]:
    fields: dict[RnaPath, Value] = {("description",): description} if description is not None else {}
    match value:
        case Path() | str():
            return "STRING", {**fields, ("subtype",): "FILEPATH" if isinstance(value, Path) else "NONE", ("value",): str(value)}
        case int():
            return "INTEGER", {**fields, ("value",): value}
        case float():
            return "FLOAT", {**fields, ("value",): value}


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Project", "ProjectLibrary"]

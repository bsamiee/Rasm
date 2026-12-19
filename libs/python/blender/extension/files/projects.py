"""Blender project variables and asset library configuration."""

from collections.abc import Callable, Mapping
from contextlib import ExitStack
from functools import partial
from itertools import starmap
from pathlib import Path
from types import MappingProxyType
from typing import Literal

import bpy
from expression import Ok, option
from expression.collections import seq
from expression.extra.result import catch
import msgspec

from rasm.records.faults import accumulated, Fault, Outcome, Reason

from ..commands.native import called
from ..data.ids.ownership import retained, tracked
from ..data.rna.descriptors import Value
from ..data.rna.paths import RnaPath
from ..data.rna.snapshots import assigned
from ..errors import HostReason

# --- [MODELS] ---------------------------------------------------------------------------


class TemplateVariable(msgspec.Struct, frozen=True, kw_only=True):
    """Project variable, value type choosing variable type, an absent description leaving the host's in place."""

    value: Path | str | int | float
    description: str | None = None


class Project(msgspec.Struct, frozen=True, kw_only=True):
    """Desired Blender 5.4 project configuration."""

    name: str
    root: Path
    variables: Mapping[str, TemplateVariable] = MappingProxyType({})
    libraries: Mapping[str, str] = MappingProxyType({})


def project_reconciled(project: Project) -> Outcome[None]:
    """Reconciles the active Blender 5.4 `bpy.data.project` with desired state, rolling back created entries on refusal."""

    def initialized() -> Outcome[bpy.types.BlenderProject]:
        return called(bpy.ops.project.new, {"name": project.name, "directory": str(project.root)}).bind(
            lambda _: option.of_optional(bpy.data.project).to_result_with(lambda: Fault.of(Reason.ABSENT, "bpy.data", member="project"))
        )

    def reconciled(current: bpy.types.BlenderProject) -> Outcome[None]:
        variables, libraries = dict(current.variables.items()), tuple(current.asset_libraries.items())
        with ExitStack() as cleanup:

            def created[T](request: str, name: str, made: Callable[[], T | None], removed: Callable[[T], object]) -> Outcome[T]:
                return tracked(
                    cleanup,
                    removed,
                    catch(made, exception=RuntimeError)()
                    .map_error(partial(Fault.of, HostReason.REFUSED, request))
                    .bind(lambda item: option.of_optional(item).to_result_with(lambda: Fault.of(Reason.ABSENT, request, member=name))),
                )

            def placed(name: str, variable: TemplateVariable) -> Outcome[None]:
                kind: Literal["STRING", "INTEGER", "FLOAT"]
                values: Mapping[RnaPath, Value]
                match variable.value:
                    case Path() | str() as text:
                        kind = "STRING"
                        values = {("subtype",): "FILEPATH" if isinstance(text, Path) else "NONE", ("value",): str(text)}
                    case number:
                        kind = "INTEGER" if isinstance(number, int) else "FLOAT"
                        values = {("value",): number}

                def replaced() -> Outcome[bpy.types.ProjectVariable]:
                    seq.iter(current.variables.remove)(option.of_optional(variables.get(name)).to_list())
                    return created(repr(current.variables), name, lambda: current.variables.new(name, type=kind), current.variables.remove)

                return (
                    option
                    .of_optional(variables.get(name))
                    .filter(lambda item: item.type == kind)
                    .map(Ok)
                    .default_with(replaced)
                    .bind(lambda item: assigned(item, {**values, **({("description",): variable.description} if variable.description is not None else {})}))
                )

            def library(name: str, path: str) -> Outcome[None]:
                match tuple(item for held, item in libraries if held == name):
                    case ():
                        return created(repr(current.asset_libraries), name, lambda: current.asset_libraries.new(name=name, directory=path), current.asset_libraries.remove).map(lambda _: None)
                    case items:
                        return accumulated(assigned(item, {("path",): path}) for item in items).map(lambda _: None)

            def saved_project(_: object) -> Outcome[None]:
                return called(bpy.ops.project.config_save, {}).map(lambda _: None) if current.is_dirty else Ok(None)

            return retained(
                accumulated((assigned(current, {("name",): project.name}), *starmap(placed, project.variables.items()), *starmap(library, project.libraries.items()))).bind(saved_project), cleanup
            )

    match bpy.data.project:
        case bpy.types.BlenderProject(root_path=root) as current if Path(root) == project.root:
            return reconciled(current)
        case _:
            return initialized().bind(reconciled)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Project", "TemplateVariable", "project_reconciled"]

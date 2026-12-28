"""Native class registration, dependency order, and scoped property-group derivation."""

from contextlib import ExitStack
from functools import cache
import graphlib
from inspect import getattr_static
from itertools import chain
from typing import TypeIs

import bpy
from expression import Error, Ok
from expression.extra.result import catch

from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.acquisitions import Acquisition, Classes, each
from rasm.addons.registration.forms import hosted, scoped_group_name
from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.operators import operator_type
from rasm.datablocks.rna.definitions import annotated, annotated_subclass, group_target
from rasm.records.faults import Fault, Outcome
from rasm.records.traversal import reachable

# --- [TYPES] ----------------------------------------------------------------------------

type _RegistrableClass = type[
    bpy.types.Panel
    | bpy.types.UIList
    | bpy.types.Menu
    | bpy.types.Header
    | bpy.types.Operator
    | bpy.types.KeyingSetInfo
    | bpy.types.RenderEngine
    | bpy.types.AssetShelf
    | bpy.types.FileHandler
    | bpy.types.PropertyGroup
    | bpy.types.AddonPreferences
    | bpy.types.NodeTree
    | bpy.types.Node
    | bpy.types.NodeSocket
    | bpy.types.Gizmo
    | bpy.types.GizmoGroup
]

# --- [OPERATIONS] -----------------------------------------------------------------------


def entered(
    identity: Identity, stack: ExitStack, acquisitions: tuple[Acquisition, ...], /, *, scoped_groups: dict[type[bpy.types.PropertyGroup], type[bpy.types.PropertyGroup]] | None = None
) -> Outcome[None]:
    """Registers a band's classes after the pointer targets and parent panels they name, then its managers and deferred builds."""
    groups = {} if scoped_groups is None else scoped_groups
    classes = dict.fromkeys(item for item in acquisitions if isinstance(item, type))
    panels = {getattr_static(panel, "bl_idname", panel.__name__): panel for panel in classes if issubclass(panel, bpy.types.Panel)}
    annotations = cache(annotated)
    prefix = f"{identity.manifest.id.upper()}_"

    @cache
    def dependencies(cls: type) -> tuple[type, ...]:
        parent = panels.get(getattr_static(cls, "bl_parent_id", None))
        targets = (pointed for prop in annotations(cls).values() if (pointed := group_target(prop)) is not None and pointed not in groups and "bl_rna" not in vars(pointed))
        return (*targets, *((parent,) if parent is not None else ()))

    def register(cls: type) -> Outcome[None]:
        if cls in groups:
            return Ok(None)
        name = cls.__name__
        scoped = scoped_group_name(identity, cls) if issubclass(cls, bpy.types.PropertyGroup) and not name.startswith(prefix) else name
        fields = {key: hosted(prop, remap=groups) for key, prop in annotations(cls).items()}
        declared = vars(cls).get("__annotations__", {})
        target = annotated_subclass(cls, scoped, fields) if scoped != name or any(declared.get(key) is not prop for key, prop in fields.items()) else cls
        outcome = registered_class(stack, target, declaration=cls)
        if outcome.is_ok() and issubclass(cls, bpy.types.PropertyGroup) and issubclass(target, bpy.types.PropertyGroup):
            groups.update({cls: target, target: target})
            stack.callback(groups.pop, cls, None)
            stack.callback(groups.pop, target, None)
        return outcome

    def installed(item: Acquisition) -> Outcome[None]:
        match item:
            case type() as cls:
                return register(cls)
            case Classes(build=build):
                return build().bind(lambda built: entered(identity, stack, built, scoped_groups=groups))
            case manager:
                return stack.enter_context(manager)

    graph = graphlib.TopologicalSorter({cls: dependencies(cls) for cls in reachable(classes, dependencies)})
    return (
        catch(tuple, exception=graphlib.CycleError)(graph.static_order())
        .map_error(lambda error: Fault.of(BlenderReason.UNREGISTERED, ", ".join(cls.__name__ for cls in classes), error))
        .bind(lambda order: each(installed, chain(order, (item for item in acquisitions if not isinstance(item, type)))))
    )


def registered_class(stack: ExitStack, target: type, /, *, declaration: type | None = None) -> Outcome[None]:
    """Registers a prepared Blender class and releases it with the owning scope."""
    name = (declaration or target).__name__
    if not _registrable(target):
        return Error(Fault.of(BlenderReason.UNREGISTERED, name, member="registrable class"))

    def release() -> None:
        if "bl_rna" in vars(target):
            bpy.utils.unregister_class(target)

    try:
        if "bl_rna" not in vars(target):
            if issubclass(target, bpy.types.Operator | bpy.types.Macro) and operator_type(target.bl_idname).is_ok():
                return Error(Fault.of(BlenderReason.UNREGISTERED, name, member=target.bl_idname))
            stack.callback(release)
        bpy.utils.register_class(target)
    except (ValueError, RuntimeError, AttributeError) as error:
        return Error(Fault.of(BlenderReason.UNREGISTERED, name, error))
    return Ok(None)


def _registrable(cls: type, /) -> TypeIs[_RegistrableClass]:
    return issubclass(cls, (_RegistrableClass.__value__.__args__[0], bpy.types.Macro, bpy.types.KeyConfigPreferences, bpy.types.USDHook, bpy.types.NodeTreeInterfaceSocket))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["entered", "registered_class"]

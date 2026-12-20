"""Native class registration, dependency order, and scoped property-group derivation."""

from contextlib import ExitStack
import graphlib
from inspect import getattr_static
from itertools import chain
from typing import TypeIs

import bpy
from expression import Error, Ok
from expression.extra.result import catch

from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.acquisitions import Acquisition, Classes, each
from rasm.addons.registration.forms import hosted_annotations, needs_hosting, scoped_group_name
from rasm.datablocks.errors import HostReason
from rasm.datablocks.operators import operator_type
from rasm.datablocks.rna.properties import annotated, group_target, subclass
from rasm.records.faults import Fault, Outcome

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


def _registrable(cls: type, /) -> TypeIs[_RegistrableClass]:
    return issubclass(cls, (_RegistrableClass.__value__.__args__[0], bpy.types.Macro, bpy.types.KeyConfigPreferences, bpy.types.USDHook, bpy.types.NodeTreeInterfaceSocket))


def entered(
    identity: Identity, stack: ExitStack, acquisitions: tuple[Acquisition, ...], /, *, scoped_groups: dict[type[bpy.types.PropertyGroup], type[bpy.types.PropertyGroup]] | None = None
) -> Outcome[None]:
    """Registers a band's classes after the pointer targets and parent panels they name, then its managers and deferred builds."""
    groups = {} if scoped_groups is None else scoped_groups
    classes = dict.fromkeys(item for item in acquisitions if isinstance(item, type))
    panels = {getattr_static(panel, "bl_idname", panel.__name__): panel for panel in classes if issubclass(panel, bpy.types.Panel)}

    def needs(cls: type) -> tuple[type, ...]:
        parent = panels.get(getattr_static(cls, "bl_parent_id", None))
        return (*(pointed for prop in annotated(cls).values() if (pointed := group_target(prop)) is not None and pointed in classes), *((parent,) if parent is not None else ()))

    def installed(item: Acquisition) -> Outcome[None]:
        match item:
            case type() as cls:
                return _registered_class(identity, stack, groups, cls)
            case Classes(build=build):
                return build().bind(lambda built: entered(identity, stack, built, scoped_groups=groups))
            case manager:
                return stack.enter_context(manager)

    graph = graphlib.TopologicalSorter({cls: needs(cls) for cls in classes})
    return (
        catch(tuple, exception=graphlib.CycleError)(graph.static_order())
        .map_error(lambda error: Fault.of(HostReason.UNREGISTERED, ", ".join(cls.__name__ for cls in classes), error))
        .bind(lambda order: each(installed, chain(order, (item for item in acquisitions if not isinstance(item, type)))))
    )


def _registered_class(identity: Identity, stack: ExitStack, groups: dict[type[bpy.types.PropertyGroup], type[bpy.types.PropertyGroup]], cls: type, /) -> Outcome[None]:
    name = cls.__name__
    if cls in groups:
        return Ok(None)
    scoped = scoped_group_name(identity, cls) if issubclass(cls, bpy.types.PropertyGroup) and not name.startswith(f"{identity.manifest.id.upper()}_") else name
    remapped = any(groups.get(pointed, pointed) is not pointed for prop in annotated(cls).values() if (pointed := group_target(prop)) is not None)
    target = subclass(cls, scoped, hosted_annotations(cls, remap=groups)) if scoped != name or remapped or (not issubclass(cls, bpy.types.PropertyGroup) and needs_hosting(cls)) else cls
    result = registered_class(stack, target, declaration=cls)
    if result.is_ok() and issubclass(cls, bpy.types.PropertyGroup) and issubclass(target, bpy.types.PropertyGroup):
        groups.update({cls: target, target: target})
    return result


def registered_class(stack: ExitStack, target: type, /, *, declaration: type | None = None) -> Outcome[None]:
    """Registers a prepared Blender class and releases it with the owning scope."""
    name = (declaration or target).__name__
    if not _registrable(target):
        return Error(Fault.of(HostReason.UNREGISTERED, name, member="registrable class"))

    def release() -> None:
        if "bl_rna" in vars(target):
            bpy.utils.unregister_class(target)

    try:
        if "bl_rna" not in vars(target):
            if issubclass(target, bpy.types.Operator | bpy.types.Macro) and operator_type(target.bl_idname).is_ok():
                return Error(Fault.of(HostReason.UNREGISTERED, name, member=target.bl_idname))
            stack.callback(release)
        bpy.utils.register_class(target)
    except (ValueError, RuntimeError, AttributeError) as error:
        return Error(Fault.of(HostReason.UNREGISTERED, name, error))
    return Ok(None)


__all__ = ["entered", "registered_class"]

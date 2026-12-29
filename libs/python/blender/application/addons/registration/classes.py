"""Native classes registered in the order they depend on each other, and released in reverse."""

from collections.abc import Callable, Generator
from contextlib import AbstractContextManager, contextmanager, ExitStack
from dataclasses import dataclass
from functools import cache
import graphlib
from inspect import getattr_static
from typing import TypeIs

import bpy
from expression import Error, Ok
from expression.extra.result import catch

from rasm.addons.addon import Addon
from rasm.addons.registration.lifetimes import class_name
from rasm.addons.settings.definitions import annotated_subclass, group_target, hosted, property_definitions, subclass
from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.operators import operator_type
from rasm.datablocks.rna.conditions import Condition
from rasm.records.faults import accumulated, combined, Fault, Outcome
from rasm.records.iterables import reachable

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
type Groups = dict[type[bpy.types.PropertyGroup], type[bpy.types.PropertyGroup]]


@dataclass(frozen=True, slots=True, eq=False)
class Interface:
    """Classes to build, or host state to enter, once every setting, preference and operator of the add-on is registered."""

    build: Callable[[], Outcome[tuple[type, ...]] | AbstractContextManager[Outcome[None]]]


# --- [OPERATIONS] -----------------------------------------------------------------------


def native_class[B](base: type[B], name: str, condition: Condition | None = None, /, **members: object) -> type[B]:
    """Return the class to register under a name, available while a condition holds, with Blender's default for each member left at `None`.

    An operator lists every unmet requirement as the reason its button is disabled.
    """

    def poll(cls: type, context: bpy.types.Context) -> bool:
        match Ok(None) if condition is None else condition.check(context):
            case Error(faults) if issubclass(cls, bpy.types.Operator):
                cls.poll_message_set(lambda: " ".join(fault.message for fault in faults))
                return False
            case answer:
                return answer.is_ok()

    stated = {"__module__": __name__, "bl_idname": name, "poll": None if condition is None else classmethod(poll), **members}
    return subclass(base, name, {member: value for member, value in stated.items() if value is not None})


@contextmanager
def registered(*classes: type) -> Generator[Outcome[None]]:
    """Register native classes in the order given until scope exit."""
    with ExitStack() as stack:
        yield accumulated(registered_class(stack, kind) for kind in classes).map(lambda _: None)


def entered(addon: Addon, stack: ExitStack, items: tuple[type | Interface | AbstractContextManager[Outcome[None]], ...], groups: Groups, /) -> Outcome[None]:
    """Register the classes after the groups and parent panels they name, then enter the rest in order.

    `groups` maps each property group of an extension to the class registered for it, which pointers and collections take in its place.

    Returns:
        The faults of what Blender refused, with everything before it left on the stack.
    """
    if not items:
        return Ok(None)
    classes = dict.fromkeys(item for item in items if isinstance(item, type))
    panels = {class_name(panel): panel for panel in classes if issubclass(panel, bpy.types.Panel)}
    annotations = cache(property_definitions)
    prefix = f"{addon.manifest.id.upper()}_"

    @cache
    def dependencies(kind: type) -> tuple[type, ...]:
        parent = panels.get(getattr_static(kind, "bl_parent_id", None))
        targets = (target for prop in annotations(kind).values() if (target := group_target(prop)) is not None and target not in groups and "bl_rna" not in vars(target))
        return (*targets, *((parent,) if parent is not None else ()))

    def register(kind: type) -> Outcome[None]:
        if kind in groups:
            return Ok(None)
        name = kind.__name__
        scoped = addon.name(bpy.types.PropertyGroup, name) if issubclass(kind, bpy.types.PropertyGroup) and not name.startswith(prefix) else name
        fields = {key: hosted(prop, remap=groups) for key, prop in annotations(kind).items()}
        declared = vars(kind).get("__annotations__", {})
        target = annotated_subclass(kind, scoped, fields) if scoped != name or any(declared.get(key) is not prop for key, prop in fields.items()) else kind
        outcome = registered_class(stack, target, declaration=kind)
        if outcome.is_ok() and issubclass(kind, bpy.types.PropertyGroup) and issubclass(target, bpy.types.PropertyGroup):
            groups.update({kind: target, target: target})
            stack.callback(groups.pop, kind, None)
            stack.callback(groups.pop, target, None)
        return outcome

    def built(item: Interface | AbstractContextManager[Outcome[None]]) -> Outcome[None]:
        match item.build() if isinstance(item, Interface) else item:
            case AbstractContextManager() as held:
                return stack.enter_context(held)
            case made:
                return made.bind(lambda kinds: entered(addon, stack, kinds, groups))

    graph = graphlib.TopologicalSorter({kind: dependencies(kind) for kind in reachable(classes, dependencies)})
    installed = (
        catch(tuple, exception=graphlib.CycleError)(graph.static_order())
        .map_error(lambda error: Fault.of(BlenderReason.UNREGISTERED, ", ".join(kind.__name__ for kind in classes), error))
        .bind(lambda order: accumulated(map(register, order)))
    )
    return combined(installed, accumulated(built(item) for item in items if not isinstance(item, type))).map(lambda *_: None)


def registered_class(stack: ExitStack, target: type, /, *, declaration: type | None = None) -> Outcome[None]:
    """Register a class as it is and release it with the stack, refusing a name whose class Blender would unregister to make room."""
    name = (declaration or target).__name__
    if not _registrable(target):
        return Error(Fault.of(BlenderReason.UNREGISTERED, name, "Blender registers no class of its kind"))

    def release() -> None:
        if "bl_rna" in vars(target):
            bpy.utils.unregister_class(target)

    try:
        if "bl_rna" not in vars(target):
            if (held := _holder(target)) is not None:
                return Error(Fault.of(BlenderReason.TAKEN, class_name(target), member=held))
            stack.callback(release)
        bpy.utils.register_class(target)
    except (ValueError, RuntimeError, AttributeError, TypeError) as error:
        return Error(Fault.of(BlenderReason.UNREGISTERED, name, error))
    return Ok(None)


def _holder(kind: type, /) -> str | None:
    """Module already holding the class's name, for the kinds of class Blender keeps one of under a name."""
    if issubclass(kind, bpy.types.PropertyGroup | bpy.types.AddonPreferences | bpy.types.KeyConfigPreferences):
        return None
    if issubclass(kind, bpy.types.Operator | bpy.types.Macro):
        return "bpy.ops" if operator_type(kind.bl_idname).is_ok() else None
    return "bpy.types" if hasattr(bpy.types, class_name(kind)) else None


def _registrable(kind: type, /) -> TypeIs[_RegistrableClass]:
    return issubclass(kind, (_RegistrableClass.__value__.__args__[0], bpy.types.Macro, bpy.types.KeyConfigPreferences, bpy.types.USDHook, bpy.types.NodeTreeInterfaceSocket))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Interface", "registered"]

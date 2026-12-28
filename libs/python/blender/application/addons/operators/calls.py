"""Operators with their settings, as buttons, shortcuts, gizmos and macros call them."""

from abc import abstractmethod
from collections.abc import Generator, Mapping
from contextlib import contextmanager
from enum import Enum
from types import MappingProxyType
from typing import override, Self, TypeIs

import bpy
from expression import Error, Ok, try_downcast
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.operators.operator import OperatorType
from rasm.addons.registration.classes import Interface
from rasm.addons.registration.declarations import Declarations, declared_by, Keyed
from rasm.addons.registration.lifetimes import class_name
from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.operators import operator_idname, OperatorFunction, OperatorValue
from rasm.datablocks.rna.structs import BpyStruct
from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.fields import Identifier

# --- [TYPES] ----------------------------------------------------------------------------


class PopupKind(Enum):
    """Kind of interface class that opens as a popup: its host base and the operator opening it."""

    MENU = (bpy.types.Menu, bpy.ops.wm.call_menu)
    PIE = (bpy.types.Menu, bpy.ops.wm.call_menu_pie)
    PANEL = (bpy.types.Panel, bpy.ops.wm.call_panel)
    SHELF = (bpy.types.AssetShelf, bpy.ops.wm.call_asset_shelf_popover)

    def __init__(self, base: type[BpyStruct], operator: OperatorFunction) -> None:
        """Pair the class with its operator."""
        self.base, self.operator = base, operator


class PopupTarget(msgspec.Struct, frozen=True):
    """Menu, pie, panel or asset shelf to open, by its native class or the key an add-on declares it under."""

    target: type[bpy.types.Menu | bpy.types.Panel | bpy.types.AssetShelf] | Identifier
    kind: PopupKind

    @classmethod
    def menu(cls, target: type[bpy.types.Menu] | Identifier, /) -> Self:
        """Open a menu."""
        return cls(target, PopupKind.MENU)

    @classmethod
    def pie(cls, target: type[bpy.types.Menu] | Identifier, /) -> Self:
        """Open a pie menu."""
        return cls(target, PopupKind.PIE)

    @classmethod
    def panel(cls, target: type[bpy.types.Panel] | Identifier, /) -> Self:
        """Open a panel as a popover."""
        return cls(target, PopupKind.PANEL)

    @classmethod
    def shelf(cls, target: type[bpy.types.AssetShelf] | Identifier, /) -> Self:
        """Open an asset shelf as a popover."""
        return cls(target, PopupKind.SHELF)

    @staticmethod
    def of(target: object, /) -> "PopupTarget | None":
        """Return what a declared or stock menu, panel or shelf opens as, nothing for anything else."""
        match target:
            case PopupTarget():
                return target
            case PopupClass(target=opened):
                return opened
            case type() if issubclass(target, bpy.types.Menu | bpy.types.Panel | bpy.types.AssetShelf):
                return next(PopupTarget(target, kind) for kind in PopupKind if issubclass(target, kind.base))
            case _:
                return None

    def idname(self, addon: Addon, /) -> str:
        """Return the name Blender registers the class under."""
        match self.target:
            case str(key):
                return addon.name(self.kind.base, key)
            case native:
                return class_name(native)


class PopupClass(Keyed, frozen=True, kw_only=True):
    """Menu, panel or asset shelf an extension declares, which a button or shortcut opens by naming it."""

    @property
    @abstractmethod
    def kind(self) -> PopupKind:
        """How Blender opens the class."""
        ...

    @property
    def target(self) -> PopupTarget:
        """Class by the key it is declared under."""
        return PopupTarget(self.key, self.kind)

    @property
    def opened(self) -> "PopupClass":
        """Declaration that registers the class where a button or shortcut alone names it."""
        return self

    def names(self, addon: Addon, /) -> tuple[str, ...]:
        """Return the name of every class registered for it."""
        return (self.target.idname(addon),)

    @abstractmethod
    def declarations(self, addon: Addon, /) -> Declarations:
        """Return what the class reaches, then the class."""
        ...


class ResolvedCall(msgspec.Struct, frozen=True):
    """Operator name and settings of a call under one add-on."""

    idname: str
    pairs: tuple[tuple[str, OperatorValue], ...] = ()

    def written(self, properties: object, /) -> Outcome[None]:
        """Set the settings on the properties Blender returned for a button, shortcut, gizmo or macro step, whose values are all unset."""
        if not self.pairs:
            return Ok(None)
        if (held := try_downcast(bpy.types.OperatorProperties, properties)) is None:
            return Error(Fault.of(Reason.ABSENT, self.idname, member="properties"))
        for name, value in self.pairs:
            try:
                _assign(held, name, value)
            except (AttributeError, TypeError, ValueError) as error:
                return Error(Fault.of(BlenderReason.REFUSED, self.idname, error, member=name))
        return Ok(None)


class OperatorCall(msgspec.Struct, frozen=True):
    """Operator to call with these settings: one the add-on declares, a `bpy.ops` function, or a menu, panel or shelf to open."""

    operator: OperatorType | OperatorFunction | PopupClass | PopupTarget
    values: Mapping[str, OperatorValue] = MappingProxyType({})

    @property
    def prerequisites(self) -> Declarations:
        """The operator or popup, where the add-on declares it."""
        return declared_by((self.operator.opened if isinstance(self.operator, PopupClass) else self.operator,))

    @staticmethod
    def of(target: "OperatorCall | OperatorType | OperatorFunction | PopupClass | PopupTarget", /) -> "OperatorCall":
        """Return a call as it is, and an operator or popup as a call without settings."""
        return target if isinstance(target, OperatorCall) else OperatorCall(target)

    @classmethod
    def context(cls, operator: OperatorFunction, path: str, /, **values: OperatorValue) -> Self:
        """Call one of Blender's `wm.context_*` operators over a data path from the context."""
        return cls(operator, MappingProxyType({"data_path": path, **values}))

    def idname(self, addon: Addon, /) -> str:
        """Return the `category.name` of the operator."""
        return self.resolved(addon).idname

    def resolved(self, addon: Addon, /) -> ResolvedCall:
        """Return the operator name and settings under the add-on."""
        match self.operator.target if isinstance(self.operator, PopupClass) else self.operator:
            case PopupTarget(kind=kind) as opened:
                return ResolvedCall(operator_idname(kind.operator), tuple({**self.values, "name": opened.idname(addon)}.items()))
            case OperatorType() as operator:
                return ResolvedCall(operator.idname(addon), tuple(self.values.items()))
            case operation:
                return ResolvedCall(operator_idname(operation), tuple(self.values.items()))


class Macro(OperatorType, frozen=True, kw_only=True):
    """Operators run in order as one undo step. Edits of earlier steps stay when a later one cancels."""

    key: Identifier = msgspec.field()
    description: str = msgspec.field()
    steps: tuple[OperatorCall | OperatorType | OperatorFunction, *tuple[OperatorCall | OperatorType | OperatorFunction, ...]]

    @property
    @override
    def prerequisites(self) -> Declarations:
        """The macro's icon and the operators of the steps, where the add-on declares them."""
        return (*super().prerequisites, *declared_by(map(OperatorCall.of, self.steps)))

    @override
    def declarations(self, addon: Addon, /) -> Declarations:
        """Register the macro class and define its steps on it."""
        kind: type[bpy.types.Macro] = type(self.idname(addon), (bpy.types.Macro,), self.namespace(addon))

        @contextmanager
        def defined() -> Generator[Outcome[None]]:
            yield accumulated(call.written(kind.define(call.idname).properties) for step in self.steps for call in (OperatorCall.of(step).resolved(addon),)).map(lambda _: None)

        return kind, Interface(defined)


# --- [OPERATIONS] -----------------------------------------------------------------------


def _is_group(value: OperatorValue, /) -> TypeIs[Mapping[str, OperatorValue]]:
    return isinstance(value, Mapping)


def _assign(struct: BpyStruct, name: str, value: OperatorValue, /) -> None:
    """Set one member, each member of a nested group by itself and the names of an enum flag as the set Blender takes."""
    if _is_group(value):
        group = getattr(struct, name)
        for member, held in value.items():
            _assign(group, member, held)
    else:
        setattr(struct, name, set(value) if isinstance(value, tuple) and all(isinstance(part, str) for part in value) else value)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Macro", "OperatorCall", "PopupTarget"]

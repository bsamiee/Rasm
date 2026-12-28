"""Operator, macro, and popup placement in Blender controls and keymaps."""

from collections.abc import Generator, Iterable, Iterator, Mapping
from contextlib import contextmanager
from enum import Enum
from itertools import chain
from types import MappingProxyType
from typing import override, Self, TypeIs

import bpy
from expression import Ok, Option, option, try_downcast
import msgspec

from rasm.addons.commands.operators import Command
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.acquisitions import Tier
from rasm.addons.registration.declarations import acquired_rows, Acquisitions, Declaration
from rasm.datablocks.operators import operator_idname, OperatorFunction, OperatorValue
from rasm.datablocks.rna.paths import rna, RnaPath
from rasm.datablocks.rna.structs import BpyStruct, rna_definition
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import assigned
from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.fields import Identifier

# --- [TYPES] ----------------------------------------------------------------------------

type Pairs = tuple[tuple[str, OperatorValue], ...]


class PopupKind(Enum):
    """Registered popup kind with its host base, window manager call operator, and layout button."""

    MENU = (bpy.types.Menu, bpy.ops.wm.call_menu, "menu")
    PIE = (bpy.types.Menu, bpy.ops.wm.call_menu_pie, None)
    PANEL = (bpy.types.Panel, bpy.ops.wm.call_panel, "popover")
    SHELF = (bpy.types.AssetShelf, bpy.ops.wm.call_asset_shelf_popover, "template_asset_shelf_popover")

    def __init__(self, base: type[BpyStruct], operator: OperatorFunction, button: str | None) -> None:
        """Pair the popup class with its operator and layout control."""
        self.base, self.operator = base, operator
        self.button: Option[bpy.types.Function] = option.of_optional(button).map(rna_definition(bpy.types.UILayout).functions.__getitem__)


class PopupTarget(msgspec.Struct, frozen=True):
    """Registered menu, panel, or asset shelf by class or extension key, opened as its kind."""

    target: type[bpy.types.Menu | bpy.types.Panel | bpy.types.AssetShelf] | Identifier
    kind: PopupKind


class Placement(msgspec.Struct, frozen=True):
    """Operator with property values in the host keymap-data form."""

    operator: Command | OperatorFunction | PopupTarget
    values: Mapping[str, OperatorValue] = MappingProxyType({})

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Declarations the placed operator registers."""
        return acquired_rows((self.operator,))

    @classmethod
    def context(cls, operator: OperatorFunction, path: RnaPath, /, **values: OperatorValue) -> Self:
        """Places a stock `wm.context_*` operator over a context path with its other property values."""
        return cls(operator, MappingProxyType({"data_path": rna(path), **values}))

    def resolved(self, identity: Identity, /) -> tuple[str, Pairs]:
        """Resolves operator idname and property pairs for the target."""
        match self.operator:
            case PopupTarget(kind=kind) as opened:
                return operator_idname(kind.operator), tuple({**self.values, "name": idname(identity, opened)}.items())
            case operator:
                return idname(identity, operator), tuple(self.values.items())


class Macro(Command, frozen=True, kw_only=True):
    """Native sequence with one undo step. Earlier edits remain when a later step cancels."""

    key: Identifier = msgspec.field()
    description: str = msgspec.field()
    steps: tuple[Placement, *tuple[Placement, ...]]

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Declarations the macro's steps register."""
        return acquired_rows(self.steps)

    @override
    def acquisitions(self, identity: Identity, /) -> Acquisitions:
        """Builds macro class, defining its steps after class registration."""
        name = identity.name(bpy.types.Operator, self.key)
        kind: type[bpy.types.Macro] = type(name, (bpy.types.Macro,), self.namespace(name))

        @contextmanager
        def defined() -> Generator[Outcome[None]]:
            yield accumulated(filled(placed, kind.define(placed[0]).properties) for step in self.steps for placed in (step.resolved(identity),)).map(lambda _: None)

        return kind, (Tier.OPERATORS, defined())


# --- [OPERATIONS] -----------------------------------------------------------------------


def idname(identity: Identity, target: Command | OperatorFunction | PopupTarget, /) -> str:
    """Resolves an extension key under its host name form, a class's RNA identifier, or a stock operator's `bpy.ops` path."""
    match target:
        case PopupTarget(target=str(key), kind=kind):
            return identity.name(kind.base, key)
        case PopupTarget(target=type() as opened) if issubclass(opened, bpy.types.bpy_struct):
            return rna_definition(opened).identifier
        case PopupTarget():
            raise TypeError(target)
        case Command() as command:
            return identity.name(bpy.types.Operator, command.key)
        case _:
            return operator_idname(target)


def filled(placed: tuple[str, Pairs], properties: object, /) -> Outcome[None]:
    """Writes placed pairs onto the operator properties of a button, keymap item, gizmo, or macro step."""
    operator, pairs = placed
    return (
        option
        .of_optional(try_downcast(bpy.types.OperatorProperties, properties))
        .to_result_with(lambda: Fault.of(Reason.ABSENT, operator, member="properties"))
        .bind(lambda held: assigned(held, dict(expanded(pairs))))
        if pairs
        else Ok(None)
    )


def _is_group(value: OperatorValue, /) -> TypeIs[Mapping[str, OperatorValue]]:
    return isinstance(value, Mapping)


def expanded(pairs: Iterable[tuple[str, OperatorValue]], prefix: RnaPath = (), /) -> Iterator[tuple[RnaPath, Value]]:
    return chain.from_iterable(expanded(value.items(), path) if _is_group(value) else ((path, value),) for name, value in pairs for path in ((*prefix, name),))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Macro", "Pairs", "Placement", "PopupKind", "PopupTarget", "filled", "idname"]

"""Draw native operator buttons and popup openers in their editor context."""

from collections.abc import Generator, Mapping
from contextlib import contextmanager
from functools import partial
from types import MappingProxyType
from typing import TYPE_CHECKING, TypeIs

import bpy
from expression import NOTHING, Option, Some

from rasm.addons.commands.operators import Command, Operator
from rasm.addons.commands.placements import filled, idname, Pairs, Placement, PopupTarget
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.declarations import acquired_rows, Acquisitions
from rasm.datablocks.rna.structs import BpyStruct, rna_definition
from rasm.editors.icons import Icon, icon_value, IconValue
from rasm.editors.layout.controls import icon_keywords, Iconed
from rasm.editors.layout.rows import ContextMember, FUNCTIONS, Keywords, publish_context, RowDraw
from rasm.editors.theme import WidgetRole
from rasm.records.faults import Fault, Outcome, Reason

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------


class OperatorButton(Iconed, frozen=True, kw_only=True):
    """Operator button over a placement or command with published context members."""

    target: Placement | Command
    function: bpy.types.Function = FUNCTIONS["operator"]
    published: Mapping[str, ContextMember] = MappingProxyType({})
    invoke: Option[bool] = NOTHING

    @property
    def placement(self) -> Placement:
        """Placement the button presses."""
        return self.target if isinstance(self.target, Placement) else Placement(self.target)

    def acquisitions(self, _identity: Identity, /) -> Acquisitions:
        """Acquires the extension command."""
        return acquired_rows((self.placement,))

    def drawn(self, identity: Identity, /) -> Outcome[RowDraw]:
        """Resolves the button placement and appearance once."""
        placement = self.placement
        target = placement.operator
        operator, icon = placement.resolved(identity), self.icon.or_else(target.icon if isinstance(target, Command) else NOTHING)
        widget: WidgetRole = (lambda ui: ui.wcol_toolbar_item) if operator[0] == idname(identity, bpy.ops.wm.tool_set_by_id) else (lambda ui: ui.wcol_tool)
        invoked = self.invoke.default_with(lambda: is_invoked(target))
        return icon_value(identity, icon).map(lambda value: partial(self.shown, identity, operator, (icon, value, widget), invoked=invoked))

    def shown(
        self,
        identity: Identity,
        operator: tuple[str, Pairs],
        appearance: tuple[Option[Icon], Option[IconValue], WidgetRole],
        layout: bpy.types.UILayout,
        holder: BpyStruct,
        context: bpy.types.Context,
        *,
        invoked: bool,
    ) -> None:
        """Draws the button in a row holding the context members it publishes, its icon tinted for its widget, selected while depressed."""
        line = layout.row(align=True) if self.published else layout
        publish_context(self.published, line, holder, context)
        source, icon, widget = appearance
        iconed = icon_keywords(self.function, source, icon, line, context, lambda: (Some(widget), self.keywords.get("depress") is True))
        identity.telemetry.faulted(draw_button(line, self.function, operator, {**self.keywords, **iconed}, invoked=invoked))


class Opens(Iconed, frozen=True, kw_only=True):
    """Layout button opening a stock or extension menu, panel, or asset shelf through the button its kind names."""

    target: PopupTarget

    def drawn(self, identity: Identity, /) -> Outcome[RowDraw]:
        """Resolves the opened name, button, icon, and keywords once, refusing a kind that opens through its operator alone."""
        kind = self.target.kind
        button = kind.button.to_result_with(lambda: Fault.of(Reason.ABSENT, kind.name, member="layout button"))
        return button.bind(lambda function: icon_value(identity, self.icon).map(lambda value: partial(self.shown, function, idname(identity, self.target), value)))

    def shown(self, function: bpy.types.Function, name: str, icon: Option[IconValue], layout: bpy.types.UILayout, _holder: BpyStruct, context: bpy.types.Context) -> None:
        """Draws the opener button, its icon tinted for the dropdown widget."""
        getattr(layout, function.identifier)(name, **{**self.keywords, **icon_keywords(function, self.icon, icon, layout, context, lambda: (Some(lambda ui: ui.wcol_menu), False))})


# --- [OPERATIONS] -----------------------------------------------------------------------


def operator_button(layout: bpy.types.UILayout, identity: Identity, placement: Placement, keywords: Keywords = MappingProxyType({}), /) -> Outcome[None]:
    """Draws an operator button over a placement built this redraw, `keywords` its `operator` parameters."""
    operator = FUNCTIONS["operator"]
    return draw_button(layout, operator, placement.resolved(identity), keywords, invoked=is_invoked(placement.operator))


def draw_button(layout: bpy.types.UILayout, function: bpy.types.Function, operator: tuple[str, Pairs], keywords: Keywords, *, invoked: bool) -> Outcome[None]:
    """Draws the button in its invoke or execute context while preserving the editor scope."""
    previous = layout.operator_context
    _, _, region = previous.partition("_")
    mode = "INVOKE" if invoked else "EXEC"
    context = f"{mode}_{region}"
    with operator_context(layout, context if is_operator_context(context) else previous):
        properties = getattr(layout, function.identifier)(operator[0], **keywords)
    return filled(operator, properties)


def is_invoked(operator: object) -> bool:
    """Whether an operator runs `invoke`, every operator but an extension command without invoke form or seed."""
    return not isinstance(operator, Operator) or operator.invoked


@contextmanager
def operator_context(layout: bpy.types.UILayout, context: "rna_enums.OperatorContextItems") -> Generator[None]:
    """Uses an operator execution context for the enclosed controls."""
    prior = layout.operator_context
    layout.operator_context = context
    try:
        yield
    finally:
        layout.operator_context = prior


def is_operator_context(value: str, /) -> "TypeIs[rna_enums.OperatorContextItems]":
    """Identifies a native operator execution context through its RNA enum."""
    match rna_definition(bpy.types.UILayout).properties["operator_context"]:
        case bpy.types.EnumProperty(enum_items_static=items):
            return value in items
        case _:
            return False


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Opens", "OperatorButton", "is_invoked", "operator_button"]

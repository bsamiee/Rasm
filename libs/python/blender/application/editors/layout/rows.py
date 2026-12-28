"""Realize conditional row declarations under native layouts."""

from collections.abc import Callable, Iterable, Mapping
from functools import partial
from types import MappingProxyType
from typing import Concatenate, Final, Literal, Protocol, runtime_checkable, TYPE_CHECKING

import bpy
from expression import NOTHING, Ok, Option, Some
import msgspec
from typing_extensions import TypedDict

from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.declarations import acquired_rows, Acquisitions, Declaration
from rasm.datablocks.rna.conditions import Condition, satisfied
from rasm.datablocks.rna.structs import BpyStruct, rna_definition
from rasm.datablocks.rna.values import Scalar
from rasm.records.faults import accumulated, Outcome

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [VALUES] ---------------------------------------------------------------------------

FUNCTIONS: Final = rna_definition(bpy.types.UILayout).functions

# --- [TYPES] ----------------------------------------------------------------------------

type RowDraw = Callable[[bpy.types.UILayout, BpyStruct, bpy.types.Context], None]
type Keywords = Mapping[str, Scalar]
type LayoutOwner = bpy.types.Panel | bpy.types.Menu | bpy.types.Header | bpy.types.AddonPreferences
type LayoutContainer = Callable[[bpy.types.UILayout], bpy.types.UILayout]
type ContextMember = Callable[[BpyStruct, bpy.types.Context], Option[BpyStruct | str]]


@runtime_checkable
class Row(Protocol):
    """Layout declaration realizing its draw once per extension identity, registering what it holds when it is `Registrable`."""

    def drawn(self, identity: Identity, /) -> Outcome[RowDraw]:
        """Realizes the draw or every refusal."""
        ...


type RowContent = Row | RowDraw


class LayoutStyle(TypedDict, closed=True, total=False):
    """Writable presentation and interaction properties of a native layout."""

    activate_init: bool
    active: bool
    active_default: bool
    alert: bool
    alignment: Literal["EXPAND", "LEFT", "CENTER", "RIGHT"]
    emboss: Literal["NORMAL", "NONE", "PULLDOWN_MENU", "PIE_MENU", "NONE_OR_STATUS"]
    enabled: bool
    operator_context: "rna_enums.OperatorContextItems"
    scale_x: float
    scale_y: float
    ui_units_x: float
    ui_units_y: float
    use_property_decorate: bool
    use_property_split: bool


class ConditionalRow(msgspec.Struct, frozen=True, kw_only=True):
    """Row with an optional availability condition, drawn inactive while it fails."""

    condition: Option[Condition] = NOTHING

    def conditioned(self, draw: RowDraw) -> RowDraw:
        """Wraps draw in a column inactive while the condition fails."""

        def dimmed(layout: bpy.types.UILayout, holder: BpyStruct, context: bpy.types.Context) -> None:
            column = layout.column()
            column.active = column.active and satisfied(self.condition, context, Some(holder))
            draw(column, holder, context)

        return dimmed if self.condition.is_some() else draw


class Layout(ConditionalRow, frozen=True, kw_only=True):
    """Rows with optional layout styling and context members for their controls."""

    rows: tuple[RowContent, ...] = ()
    builder: Option[Callable[[Identity], Outcome[tuple[RowContent, ...]]]] = NOTHING
    container: Option[LayoutContainer] = NOTHING
    published: Mapping[str, ContextMember] = MappingProxyType({})
    visible: Option[Condition] = NOTHING
    prerequisites: tuple[Declaration, ...] = ()
    style: LayoutStyle | None = None

    @property
    def children(self) -> tuple[RowContent, ...]:
        """Rows declared as a tuple."""
        return self.rows

    def acquisitions(self, _identity: Identity, /) -> Acquisitions:
        """Acquires the declared rows that register what they hold."""
        return acquired_rows(self.children)

    def drawn(self, identity: Identity, /) -> Outcome[RowDraw]:
        """Realizes the rows once into the container draw."""
        style = tuple((self.style or {}).items())
        scoped: Option[LayoutContainer] = Some(lambda layout: (layout.row if layout.direction == "HORIZONTAL" else layout.column)()) if style or self.published else NOTHING
        container = self.container.or_else(scoped).to_optional()

        def opened(draw: RowDraw, layout: bpy.types.UILayout, holder: BpyStruct, context: bpy.types.Context) -> None:
            if satisfied(self.visible, context, Some(holder)):
                inner = layout if container is None else container(layout)
                for name, value in style:
                    setattr(inner, name, value)
                publish_context(self.published, inner, holder, context)
                draw(inner, holder, context)

        dynamic = self.builder.map(lambda build: build(identity)).default_value(Ok(()))
        return dynamic.bind(lambda rows: realized((*self.rows, *rows), identity)).map(lambda draw: partial(opened, draw))


# --- [OPERATIONS] -----------------------------------------------------------------------


def publish_context(members: Mapping[str, ContextMember], layout: bpy.types.UILayout, holder: BpyStruct, context: bpy.types.Context) -> None:
    """Publishes live strings and RNA pointers as layout context members."""
    for name, member in members.items():
        value = member(holder, context).to_optional()
        if isinstance(value, str):
            layout.context_string_set(name, value)
        elif value is not None:
            layout.context_pointer_set(name, value)


def native_row[**P](widget: Callable[Concatenate[bpy.types.UILayout, P], object], /, *args: P.args, **kwargs: P.kwargs) -> RowDraw:
    """Binds a draw function that calls native RNA methods on the live layout instance."""

    def drawn(layout: bpy.types.UILayout, _holder: BpyStruct, _context: bpy.types.Context) -> None:
        widget(layout, *args, **kwargs)

    return drawn


def realized(rows: Iterable[RowContent], identity: Identity, *, order: Callable[[bpy.types.Context], Iterable[int]] | None = None) -> Outcome[RowDraw]:
    """Realizes rows into one draw, with optional context-dependent ordering and selection by index."""

    def drawn(row: RowContent) -> Outcome[RowDraw]:
        match row:
            case Row():
                found = row.drawn(identity)
                return found.map(row.conditioned) if isinstance(row, ConditionalRow) else found
            case Callable():
                return Ok(row)

    draws = accumulated(map(drawn, rows))
    if order is None:
        return draws.map(lambda parts: parts[0] if len(parts) == 1 else partial(joined_draws, parts))

    def ordered(parts: tuple[RowDraw, ...], layout: bpy.types.UILayout, holder: BpyStruct, context: bpy.types.Context) -> None:
        joined_draws((parts[index] for index in order(context) if 0 <= index < len(parts)), layout, holder, context)

    return draws.map(lambda parts: partial(ordered, parts))


def layout_method(draw: RowDraw) -> Callable[[LayoutOwner, bpy.types.Context], None]:
    """Returns a host draw method drawing over the context as holder in the owner's layout."""

    def method(owner: LayoutOwner, context: bpy.types.Context) -> None:
        if (layout := owner.layout) is not None:
            draw(layout, context, context)

    return method


def joined_draws(draws: Iterable[RowDraw], layout: bpy.types.UILayout, holder: BpyStruct, context: bpy.types.Context) -> None:
    """Draws in row order over one holder."""
    for draw in draws:
        draw(layout, holder, context)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["FUNCTIONS", "ConditionalRow", "ContextMember", "Keywords", "Layout", "LayoutContainer", "LayoutStyle", "Row", "RowContent", "RowDraw", "native_row", "realized"]

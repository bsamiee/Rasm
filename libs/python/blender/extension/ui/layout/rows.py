"""Declarative layout rows, Blender 5.4 UILayout widgets, layout style modifiers, and typed operator context scoping."""

from abc import abstractmethod
from collections.abc import Callable, Generator, Iterable, Mapping
from contextlib import contextmanager
from functools import partial, reduce
from types import MappingProxyType
from typing import Concatenate, Final, Literal, override, Protocol, runtime_checkable, TYPE_CHECKING, TypeIs

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.collections import seq
import msgspec
from typing_extensions import TypedDict

from rasm.records.faults import accumulated, Fault, Outcome, paired, Reason
from rasm.records.fields import label

from ...commands.operators import Command, Operator
from ...commands.placements import filled, idname, Pairs, Placement, PopupTarget
from ...data.lifecycle.identity import Identity, Key
from ...data.lifecycle.registration import acquired_rows, Acquisitions, Declaration
from ...data.rna.conditions import Condition, satisfied
from ...data.rna.descriptors import Descriptor, Scalar
from ...data.rna.paths import Native, rna_definition, Struct
from ..resources.icons import Icon, Icons, IconValue, Widget
from .members import At, bound, LocatedMembers, Member

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------

type RowDraw = Callable[[bpy.types.UILayout, Struct, bpy.types.Context], None]
type Keywords = Mapping[str, Scalar]
type LayoutOwner = bpy.types.Panel | bpy.types.Menu | bpy.types.Header | bpy.types.AddonPreferences
type LayoutContainer = Callable[[bpy.types.UILayout], bpy.types.UILayout]
type RowContent = Row | RowDraw
type ContextMember = Callable[[Struct, bpy.types.Context], Option[Struct | str]]


class LayoutStyle(TypedDict, closed=True, total=False):
    """Native dimensions, emphasis, and activation defaults for a layout."""

    ui_units_x: float
    ui_units_y: float
    scale_x: float
    scale_y: float
    active_default: bool
    activate_init: bool
    emboss: Literal["NORMAL", "NONE", "PULLDOWN_MENU", "PIE_MENU", "NONE_OR_STATUS"]


@runtime_checkable
class Row(Protocol):
    """Layout declaration realizing its draw once per extension identity, registering what it holds when it is `Registrable`."""

    def drawn(self, identity: Identity, /) -> Outcome[RowDraw]:
        """Realizes the draw or every refusal."""
        ...


# --- [CONSTANTS] ------------------------------------------------------------------------

FUNCTIONS: Final = rna_definition(bpy.types.UILayout).functions

# --- [MODELS] ---------------------------------------------------------------------------


class ConditionalRow(msgspec.Struct, frozen=True, kw_only=True):
    """Row with an optional availability condition, drawn inactive while it fails."""

    condition: Option[Condition] = NOTHING

    def conditioned(self, draw: RowDraw) -> RowDraw:
        """Wraps draw in a column inactive while the condition fails."""
        return partial(self.dimmed, draw) if self.condition.is_some() else draw

    def dimmed(self, draw: RowDraw, layout: bpy.types.UILayout, holder: Struct, context: bpy.types.Context) -> None:
        """Draws in a column inactive while the condition fails over the holder."""
        column = layout.column()
        column.active = column.active and satisfied(self.condition, context, Some(holder))
        draw(column, holder, context)


class Layout(ConditionalRow, frozen=True, kw_only=True):
    """Rows drawn in the sub-layout `container` opens with optional Blender 5.4 layout modifiers and published context members."""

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
        dynamic = self.builder.map(lambda build: build(identity)).default_value(Ok(()))
        container = nested(*self.container.to_list())
        style = tuple((self.style or {}).items())
        return dynamic.bind(lambda rows: realized((*self.rows, *rows), identity)).map(lambda draw: partial(self.opened, draw, container, style))

    def opened(self, draw: RowDraw, container: LayoutContainer, style: tuple[tuple[str, object], ...], layout: bpy.types.UILayout, holder: Struct, context: bpy.types.Context) -> None:
        """Opens the native containers in order and draws in the innermost layout while visible."""
        if satisfied(self.visible, context, Some(holder)):
            inner = container(layout)
            seq.iter(lambda entry: setattr(inner, entry[0], entry[1]))(style)
            publish_context(self.published, inner, holder, context)
            draw(inner, holder, context)


class Iconed(ConditionalRow, frozen=True, kw_only=True):
    """Row drawn under an optional icon with its layout function's `keywords`, declaring the icon set a packaged icon reads."""

    icon: Option[Icon] = NOTHING
    keywords: Keywords = MappingProxyType({})

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Icon set a packaged icon reads."""
        return Icons.declarations(self.icon)


class MemberControl(ConditionalRow, frozen=True, kw_only=True):
    """Native control drawing one bound RNA member."""

    target: Member

    def acquisitions(self, _identity: Identity, /) -> Acquisitions:
        """Acquires declarations needed by the control's owner."""
        return acquired_rows((self.target,))

    def drawn(self, identity: Identity, /) -> Outcome[RowDraw]:
        """Binds the member once and places its native control over the live owner."""
        return bound(identity, (self.target,), lambda held, layout, _holder, _context: self.draw_member(layout, *held[0]))

    @abstractmethod
    def draw_member(self, layout: bpy.types.UILayout, descriptor: Descriptor, at: At, /) -> None:
        """Places the control over the live owner and RNA definition."""


class Property(Iconed, frozen=True, kw_only=True):
    """Bound RNA property, native search field, or a caller-drawn member control."""

    target: Member
    search: Option[Member] = NOTHING
    control: Callable[[bpy.types.UILayout, Native, str], None] | None = None

    @property
    @override
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Attachments the target and search items read, and the icon set a packaged icon reads."""
        return (*self.target.prerequisites, *(held for member in self.search.to_list() for held in member.prerequisites), *super().prerequisites)

    def drawn(self, identity: Identity, /) -> Outcome[RowDraw]:
        """Locates and binds the target and search items, the icon resolved once for every redraw."""
        match self.control:
            case None:
                return Icons.value(identity, self.icon).bind(lambda value: bound(identity, (self.target, *self.search.to_list()), partial(self.shown, identity, value)))
            case control:
                return bound(identity, (self.target,), lambda held, layout, _holder, _context: control(layout, *held[0][1]))

    def shown(self, identity: Identity, icon: Option[IconValue], held: LocatedMembers, layout: bpy.types.UILayout, _holder: Struct, context: bpy.types.Context, /) -> None:
        """Draws the native edit control and qualified mixed-value label."""
        member, at = held[0]
        title = identity.telemetry.settled(self.target.labelled(member, context))
        match held[1:]:
            case ((_, search),):
                method, args, options, button = FUNCTIONS["prop_search"], (*at, *search), self.keywords, lambda: (Some(lambda ui: ui.wcol_text), False)
            case _:
                index = member.index.map(lambda element: {"index": element}).default_value({})
                method, args, options = FUNCTIONS["prop"], at, {**self.keywords, **index}
                button = partial(self.widget, member, at)
        place = getattr(layout, method.identifier)
        styled = icon_keywords(method, self.icon, icon, layout, context, button)
        seq.iter(lambda caption: place(*args, **{**caption, **options, **styled}))(title.to_list())

    def widget(self, descriptor: Descriptor, at: At) -> tuple[Option[Widget], bool]:
        """Returns the widget Blender draws the button as and whether it draws selected, Nothing for a button drawing as a label."""
        keywords = self.keywords
        match descriptor.prop:
            case bpy.types.BoolProperty(array_length=0):
                return Some(lambda ui: ui.wcol_toggle), bool(descriptor.read(at[0])) != (keywords.get("invert_checkbox") is True)
            case bpy.types.BoolProperty():
                return Some(lambda ui: ui.wcol_toggle), False
            case bpy.types.EnumProperty() if keywords.get("expand") is True:
                return Some(lambda ui: ui.wcol_radio), False
            case bpy.types.EnumProperty():
                return Some(lambda ui: ui.wcol_menu), False
            case bpy.types.IntProperty() | bpy.types.FloatProperty():
                return Some((lambda ui: ui.wcol_numslider) if keywords.get("slider") is True else (lambda ui: ui.wcol_num)), False
            case bpy.types.StringProperty() | bpy.types.PointerProperty():
                return Some(lambda ui: ui.wcol_text), False
            case _:
                return NOTHING, False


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
        widget: Widget = (lambda ui: ui.wcol_toolbar_item) if operator[0] == idname(identity, bpy.ops.wm.tool_set_by_id) else (lambda ui: ui.wcol_tool)
        invoked = self.invoke.default_with(lambda: is_invoked(target))
        return Icons.value(identity, icon).map(lambda value: partial(self.shown, identity, operator, (icon, value, widget), invoked=invoked))

    def shown(
        self,
        identity: Identity,
        operator: tuple[str, Pairs],
        appearance: tuple[Option[Icon], Option[IconValue], Widget],
        layout: bpy.types.UILayout,
        holder: Struct,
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
        return button.bind(lambda function: Icons.value(identity, self.icon).map(lambda value: partial(self.shown, function, idname(identity, self.target), value)))

    def shown(self, function: bpy.types.Function, name: str, icon: Option[IconValue], layout: bpy.types.UILayout, _holder: Struct, context: bpy.types.Context) -> None:
        """Draws the opener button, its icon tinted for the dropdown widget."""
        getattr(layout, function.identifier)(name, **{**self.keywords, **icon_keywords(function, self.icon, icon, layout, context, lambda: (Some(lambda ui: ui.wcol_menu), False))})


class Collapsible(ConditionalRow, frozen=True, kw_only=True):
    """Collapsible layout panel backed by Blender 5.4 `UILayout.panel` (region state) or `UILayout.panel_prop` (boolean member)."""

    key: Option[Key] = NOTHING
    prop: Option[Member] = NOTHING
    title: Option[str] = NOTHING
    header: tuple[RowContent, ...] = ()
    rows: tuple[RowContent, ...] = ()
    default_closed: bool = False

    @property
    def children(self) -> tuple[RowContent, ...]:
        """Header and body rows."""
        return (*self.header, *self.rows)

    def acquisitions(self, _identity: Identity, /) -> Acquisitions:
        """Acquires any state attachment and the header and body rows."""
        return acquired_rows((*self.prop.to_list(), *self.children))

    def drawn(self, identity: Identity, /) -> Outcome[RowDraw]:
        """Realizes header and body draws for either `prop` or `key`."""
        draws = paired(realized(self.header, identity), realized(self.rows, identity))
        match self.prop, self.key:
            case Some(member), _:
                return draws.bind(lambda drawn: bound(identity, (member,), partial(self.shown_prop, drawn)))
            case _, Some(panel_key):
                panel_id = identity.identifier(panel_key)
                title = partial(panel_label, self.title.default_with(lambda: label(panel_key)))

                def opened(drawn: tuple[RowDraw, RowDraw]) -> RowDraw:
                    return partial(self.shown_region, panel_id, (drawn[0] if self.header else title, drawn[1]))

                return draws.map(opened)
            case _:
                return Error(Fault.of(Reason.INVALID, Collapsible.__name__, member="key or prop"))

    def shown_region(self, panel_id: str, draws: tuple[RowDraw, RowDraw], layout: bpy.types.UILayout, holder: Struct, context: bpy.types.Context) -> None:
        """Draws region-keyed `layout.panel(panel_id, default_closed=...)`."""
        draw_panel(draws, layout.panel(panel_id, default_closed=self.default_closed), holder, context)

    def shown_prop(self, draws: tuple[RowDraw, RowDraw], held: LocatedMembers, layout: bpy.types.UILayout, holder: Struct, context: bpy.types.Context) -> None:
        """Draws property-backed `layout.panel_prop(owner, prop_name)`."""
        (member, (owner, prop_name)) = held[0]
        title, body = draws
        heading = self.title.default_value(member.prop.name)
        draw_panel((title if self.header else partial(panel_label, heading), body), layout.panel_prop(owner, prop_name), holder, context)


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [CONTEXT]


@contextmanager
def operator_context(layout: bpy.types.UILayout, context: "rna_enums.OperatorContextItems") -> Generator[None]:
    """Scopes `layout.operator_context`, restoring its prior value on exit without private `_bl_ui_utils` imports."""
    prior = layout.operator_context
    layout.operator_context = context
    try:
        yield
    finally:
        layout.operator_context = prior


# --- [DRAWING]


def nested(*containers: LayoutContainer) -> LayoutContainer:
    """Composes native sub-layouts from outermost to innermost."""
    return lambda layout: reduce(lambda parent, child: child(parent), containers, layout)


def draw_panel(draws: tuple[RowDraw, RowDraw], layouts: tuple[bpy.types.UILayout | None, bpy.types.UILayout | None], holder: Struct, context: bpy.types.Context, /) -> None:
    """Draws the header and open body of a native layout panel."""
    seq.iter(lambda part: part[0](part[1], holder, context))((draw, layout) for draw, layout in zip(draws, layouts) if layout is not None)


def panel_label(text: str, layout: bpy.types.UILayout, _holder: Struct, _context: bpy.types.Context, /) -> None:
    """Places a title in the live panel header."""
    layout.label(text=text)


def operator_button(layout: bpy.types.UILayout, identity: Identity, placement: Placement, keywords: Keywords = MappingProxyType({}), /) -> Outcome[None]:
    """Draws an operator button over a placement built this redraw, `keywords` its `operator` parameters."""
    operator = FUNCTIONS["operator"]
    return draw_button(layout, operator, placement.resolved(identity), keywords, invoked=is_invoked(placement.operator))


def split(layout: bpy.types.UILayout) -> tuple[bpy.types.UILayout, bpy.types.UILayout]:
    """Places label and value cells at the layout's split factor beside the decorator cell it reserves."""
    line = layout.row(align=True)
    halves = line.split(factor=layout.property_split_factor, align=True)
    names, values = halves.column(align=True), halves.row(align=True)
    values.use_property_split = False
    values.use_property_decorate = False
    seq.iter(lambda row: row.label(text="", icon="BLANK1"))(option.of_optional(line if layout.use_property_decorate else None).to_list())
    return names, values


def gridded(text: str, layout: bpy.types.UILayout, *, text_ctxt: str = "") -> bpy.types.UILayout:
    """Places text in the label cell, returning the value cell, the container of a layout function that draws no label of its own."""
    names, values = split(layout)
    names.alignment = "RIGHT"
    names.label(text=text, text_ctxt=text_ctxt)
    return values


def aligned(layout: bpy.types.UILayout) -> bpy.types.UILayout:
    """Opens a row of aligned buttons."""
    return layout.row(align=True)


def grouped(layout: bpy.types.UILayout) -> bpy.types.UILayout:
    """Opens aligned buttons under a line separator, one group apart from the rows above, in as many columns as the region width fits whole."""
    layout.separator(type="LINE")
    return layout.grid_flow(row_major=True, even_columns=True, align=True)


def even(layout: bpy.types.UILayout) -> bpy.types.UILayout:
    """Opens a grid of even columns filled row by row, each property drawing its own label in its cell."""
    grid = layout.grid_flow(row_major=True, even_columns=True)
    grid.use_property_split = False
    return grid


def icon_keywords(
    function: bpy.types.Function, source: Option[Icon], icon: Option[IconValue], layout: bpy.types.UILayout, context: bpy.types.Context, button: Callable[[], tuple[Option[Widget], bool]]
) -> Keywords:
    """Returns the function's supported icon argument, tinting previews only where they draw."""
    parameters = function.parameters
    match source.to_optional(), icon.to_optional():
        case str(name), _ if "icon" in parameters:
            return {"icon": name}
        case _, value if value is not None and "icon_value" in parameters:
            widget, selected = button()
            return {"icon_value": value(Icons.tint(context, layout.emboss, widget, selected=selected))}
        case _:
            return {}


def is_invoked(operator: object) -> bool:
    """Whether an operator runs `invoke`, every operator but an extension command without invoke form or seed."""
    return not isinstance(operator, Operator) or operator.invoked


def draw_button(layout: bpy.types.UILayout, function: bpy.types.Function, operator: tuple[str, Pairs], keywords: Keywords, *, invoked: bool) -> Outcome[None]:
    """Draws the button in its invoke or execute context while preserving the editor scope."""
    previous = layout.operator_context
    _, _, region = previous.partition("_")
    mode = "INVOKE" if invoked else "EXEC"
    context = f"{mode}_{region}"
    with operator_context(layout, context if is_operator_context(context) else previous):
        properties = getattr(layout, function.identifier)(operator[0], **keywords)
    return filled(operator, properties)


def is_operator_context(value: str, /) -> "TypeIs[rna_enums.OperatorContextItems]":
    """Identifies a native operator execution context through its RNA enum."""
    match rna_definition(bpy.types.UILayout).properties["operator_context"]:
        case bpy.types.EnumProperty(enum_items_static=items):
            return value in items
        case _:
            return False


def publish_context(members: Mapping[str, ContextMember], layout: bpy.types.UILayout, holder: Struct, context: bpy.types.Context) -> None:
    """Publishes each context member the holder and context reach, a string through `context_string_set` and a struct through `context_pointer_set`."""

    def publish(entry: tuple[str, Struct | str]) -> None:
        name, value = entry
        match value:
            case str():
                layout.context_string_set(name, value)
            case _:
                layout.context_pointer_set(name, value)

    seq.iter(publish)((name, value) for name, member in members.items() for value in member(holder, context).to_list())


# --- [REALIZATION]


def native_row[**P](widget: Callable[Concatenate[bpy.types.UILayout, P], object], /, *args: P.args, **kwargs: P.kwargs) -> RowDraw:
    """Binds a draw function that calls native RNA methods on the live layout instance."""

    def drawn(layout: bpy.types.UILayout, _holder: Struct, _context: bpy.types.Context) -> None:
        widget(layout, *args, **kwargs)

    return drawn


def realized(rows: Iterable[RowContent], identity: Identity) -> Outcome[RowDraw]:
    """Realizes rows once into one draw over the holder in row order, each `ConditionalRow` under its condition and plain draws passed through."""

    def drawn(row: RowContent) -> Outcome[RowDraw]:
        match row:
            case Row():
                found = row.drawn(identity)
                return found.map(row.conditioned) if isinstance(row, ConditionalRow) else found
            case Callable():
                return Ok(row)

    return accumulated(map(drawn, rows)).map(lambda draws: draws[0] if len(draws) == 1 else partial(joined_draws, draws))


def layout_method(draw: RowDraw) -> Callable[[LayoutOwner, bpy.types.Context], None]:
    """Returns a host draw method drawing over the context as holder in the owner's layout."""

    def method(owner: LayoutOwner, context: bpy.types.Context) -> None:
        seq.iter(lambda layout: draw(layout, context, context))(option.of_optional(owner.layout).to_list())

    return method


def joined_draws(draws: tuple[RowDraw, ...], layout: bpy.types.UILayout, holder: Struct, context: bpy.types.Context) -> None:
    """Draws in row order over one holder."""
    seq.iter(lambda draw: draw(layout, holder, context))(draws)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "FUNCTIONS",
    "Collapsible",
    "ConditionalRow",
    "Iconed",
    "Keywords",
    "Layout",
    "LayoutOwner",
    "MemberControl",
    "Opens",
    "OperatorButton",
    "Property",
    "Row",
    "RowContent",
    "RowDraw",
    "aligned",
    "draw_button",
    "even",
    "gridded",
    "grouped",
    "icon_keywords",
    "layout_method",
    "native_row",
    "nested",
    "operator_button",
    "operator_context",
    "realized",
    "split",
]

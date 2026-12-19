"""Declarative layout rows, Blender 5.4 UILayout widgets, layout style modifiers, and typed operator context scoping."""

from collections.abc import Callable, Generator, Iterable, Mapping
from contextlib import contextmanager
from functools import partial
from types import MappingProxyType
from typing import Final, Literal, override, Protocol, runtime_checkable, TYPE_CHECKING

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.collections import seq
import msgspec
from typing_extensions import TypedDict

from rasm.records.faults import accumulated, Fault, joined, Outcome, paired, Reason
from rasm.records.fields import label

from ...commands.operators import Command, Operator
from ...commands.placements import filled, idname, Pairs, Placement, PopupTarget
from ...data.lifecycle.identity import Identity, Key
from ...data.lifecycle.registration import acquired_rows, Acquisitions, Declaration
from ...data.rna.conditions import Condition, satisfied
from ...data.rna.descriptors import Scalar
from ...data.rna.paths import rna_definition, Struct
from ..resources.icons import Icon, Icons, IconValue, Widget
from .members import bound, LocatedMembers, Member

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------

type RowDraw = Callable[[bpy.types.UILayout, Struct, bpy.types.Context], None]
type Keywords = Mapping[str, Scalar]
type LayoutOwner = bpy.types.Panel | bpy.types.Menu | bpy.types.Header | bpy.types.AddonPreferences
type RowContent = Row | RowDraw
type ContextMember = Callable[[Struct, bpy.types.Context], Option[Struct | str]]
type TextAlign = Literal["LEFT", "RIGHT"]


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
INVOKED_CONTEXTS: Final[Mapping[str, "rna_enums.OperatorContextItems"]] = MappingProxyType({
    "EXEC_DEFAULT": "INVOKE_DEFAULT",
    "EXEC_REGION_WIN": "INVOKE_REGION_WIN",
    "EXEC_REGION_CHANNELS": "INVOKE_REGION_CHANNELS",
    "EXEC_REGION_PREVIEW": "INVOKE_REGION_PREVIEW",
    "EXEC_AREA": "INVOKE_AREA",
    "EXEC_SCREEN": "INVOKE_SCREEN",
})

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
        column.active = satisfied(self.condition, context, Some(holder))
        draw(column, holder, context)


class Layout(ConditionalRow, frozen=True, kw_only=True):
    """Rows drawn in the sub-layout `container` opens with optional Blender 5.4 layout modifiers and published context members."""

    rows: tuple[RowContent, ...] = ()
    builder: Option[Callable[[Identity], Outcome[tuple[RowContent, ...]]]] = NOTHING
    container: Option[Callable[[bpy.types.UILayout], bpy.types.UILayout]] = NOTHING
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
        return self.builder.map(lambda build: build(identity)).default_value(Ok(())).bind(lambda rows: realized((*self.rows, *rows), identity)).map(lambda draw: partial(self.opened, draw))

    def opened(self, draw: RowDraw, layout: bpy.types.UILayout, holder: Struct, context: bpy.types.Context) -> None:
        """Opens the container with its style modifiers and context members, drawing the rows into it while `visible` holds."""
        match satisfied(self.visible, context, Some(holder)):
            case True:
                inner = self.container.map(lambda container: container(layout)).default_value(layout)

                def apply_style(entry: tuple[str, object]) -> None:
                    setattr(inner, *entry)

                seq.iter(apply_style)(self.style.items() if self.style is not None else ())
                publish_context(self.published, inner, holder, context)
                draw(inner, holder, context)
            case False:
                return


class Iconed(ConditionalRow, frozen=True, kw_only=True):
    """Row drawn under an optional icon with its layout function's `keywords`, declaring the icon set a packaged icon reads."""

    icon: Option[Icon] = NOTHING
    keywords: Keywords = MappingProxyType({})

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Icon set a packaged icon reads."""
        return Icons.declarations(self.icon)


class Property(Iconed, frozen=True, kw_only=True):
    """Bound member drawn through a layout function, `prop` unless stated, `prop_search` over `search` while no other function is stated."""

    target: Member
    function: bpy.types.Function = FUNCTIONS["prop"]
    search: Option[Member] = NOTHING
    text_align: Option[TextAlign] = NOTHING

    @property
    @override
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Attachments the target and search items read, and the icon set a packaged icon reads."""
        return (*self.target.prerequisites, *(held for member in self.search.to_list() for held in member.prerequisites), *super().prerequisites)

    def drawn(self, identity: Identity, /) -> Outcome[RowDraw]:
        """Locates and binds the target and search items, the icon resolved once for every redraw."""
        located = accumulated(member.located(identity) for member in (self.target, *self.search.to_list()))
        return joined(lambda value, located: bound(identity, located, partial(self.shown, identity, value)), Icons.value(identity, self.icon), located)

    def shown(self, identity: Identity, icon: Option[IconValue], held: LocatedMembers, layout: bpy.types.UILayout, _holder: Struct, context: bpy.types.Context) -> None:
        """Draws the function at the located owner and search items under scope labels, `text_align`, stated keywords, and tinted icons."""
        function = FUNCTIONS["prop_search"] if self.search.is_some() and self.function == FUNCTIONS["prop"] else self.function
        (member, at), names = held[0], function.parameters
        index = member.index.map(lambda element: {"index": element}).default_value({})
        alignment = self.text_align.filter(lambda _: "text_align" in names).map(lambda align: {"text_align": align}).default_value({})
        iconed = icon_keywords(function, self.icon, icon, layout, context, lambda: self.widget(function, member.prop, getattr(*at)))
        options = self.target.labelled(member, context).map(lambda title: {**{key: value for key, value in title.items() if key in names}, **alignment, **self.keywords, **index, **iconed})
        arguments = tuple(part for _, located in held for part in located) if "property" in names else (getattr(*at),)
        seq.iter(lambda chosen: getattr(layout, function.identifier)(*arguments, **chosen))(identity.telemetry.settled(options).to_list())

    def widget(self, function: bpy.types.Function, prop: bpy.types.Property, value: object) -> tuple[Option[Widget], bool]:
        """Returns the widget Blender draws the button as and whether it draws selected, Nothing for a button drawing as a label."""
        keywords = self.keywords
        match function.identifier, prop:
            case "prop_search", _:
                return Some(lambda ui: ui.wcol_text), False
            case "prop_enum", _:
                return Some(lambda ui: ui.wcol_radio), value == keywords.get("value")
            case "prop", bpy.types.BoolProperty(array_length=0):
                return Some(lambda ui: ui.wcol_toggle), bool(value) != (keywords.get("invert_checkbox") is True)
            case "prop", bpy.types.BoolProperty():
                return Some(lambda ui: ui.wcol_toggle), False
            case "prop", bpy.types.EnumProperty() if keywords.get("expand") is True:
                return Some(lambda ui: ui.wcol_radio), False
            case _, bpy.types.EnumProperty():
                return Some(lambda ui: ui.wcol_menu), False
            case _, bpy.types.IntProperty() | bpy.types.FloatProperty():
                return Some((lambda ui: ui.wcol_numslider) if keywords.get("slider") is True else (lambda ui: ui.wcol_num)), False
            case _, bpy.types.StringProperty() | bpy.types.PointerProperty():
                return Some(lambda ui: ui.wcol_text), False
            case _:
                return NOTHING, False


class OperatorButton(Iconed, frozen=True, kw_only=True):
    """Operator button over a placement or command with explicit `depress` state and published context members."""

    target: Placement | Command
    function: bpy.types.Function = FUNCTIONS["operator"]
    published: Mapping[str, ContextMember] = MappingProxyType({})
    depress: Option[bool] = NOTHING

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
        operator, icon = placement.resolved(identity), self.icon.or_else(placement.operator.icon if isinstance(placement.operator, Command) else NOTHING)
        widget: Widget = (lambda ui: ui.wcol_toolbar_item) if operator[0] == idname(identity, bpy.ops.wm.tool_set_by_id) else (lambda ui: ui.wcol_tool)
        return Icons.value(identity, icon).map(lambda value: partial(self.shown, identity, operator, (icon, value, widget)))

    def shown(
        self, identity: Identity, operator: tuple[str, Pairs], appearance: tuple[Option[Icon], Option[IconValue], Widget], layout: bpy.types.UILayout, holder: Struct, context: bpy.types.Context
    ) -> None:
        """Draws the button in a row holding the context members it publishes, its icon tinted for its widget, selected while depressed."""
        line = layout.row(align=True) if self.published else layout
        publish_context(self.published, line, holder, context)
        source, icon, widget = appearance
        depressed = self.depress.default_with(lambda: self.keywords.get("depress") is True)
        depress_kw = self.depress.map(lambda value: {"depress": value}).default_value({})
        iconed = icon_keywords(self.function, source, icon, line, context, lambda: (Some(widget), depressed))
        identity.telemetry.faulted(draw_button(line, self.function, operator, {**self.keywords, **depress_kw, **iconed}, invoked=is_invoked(self.placement.operator)))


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


class Separator(ConditionalRow, frozen=True, kw_only=True):
    """Separator between rows."""

    keywords: Keywords = MappingProxyType({})

    def drawn(self, _identity: Identity, /) -> Outcome[RowDraw]:
        """Returns the separator draw over its keywords."""
        return Ok(partial(Separator.shown, self.keywords))

    @staticmethod
    def shown(keywords: Keywords, layout: bpy.types.UILayout, _holder: Struct, _context: bpy.types.Context) -> None:
        """Draws the separator."""
        getattr(layout, FUNCTIONS["separator"].identifier)(**keywords)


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
                return joined(lambda drawn, located: bound(identity, (located,), partial(self.shown_prop, drawn)), draws, member.located(identity))
            case _, Some(panel_key):
                return draws.map(lambda drawn: partial(self.shown_region, identity.identifier(panel_key), self.title.default_with(lambda: label(panel_key)), drawn))
            case _:
                return Error(Fault.of(Reason.INVALID, Collapsible.__name__, member="key or prop"))

    def shown_region(self, panel_id: str, heading: str, draws: tuple[RowDraw, RowDraw], layout: bpy.types.UILayout, holder: Struct, context: bpy.types.Context) -> None:
        """Draws region-keyed `layout.panel(panel_id, default_closed=...)`."""
        self.shown(heading, draws, layout.panel(panel_id, default_closed=self.default_closed), holder, context)

    def shown_prop(self, draws: tuple[RowDraw, RowDraw], held: LocatedMembers, layout: bpy.types.UILayout, holder: Struct, context: bpy.types.Context) -> None:
        """Draws property-backed `layout.panel_prop(owner, prop_name)`."""
        (member, (owner, prop_name)) = held[0]
        self.shown(self.title.default_value(member.prop.name), draws, layout.panel_prop(owner, prop_name), holder, context)

    def shown(self, heading: str, draws: tuple[RowDraw, RowDraw], layouts: tuple[bpy.types.UILayout | None, bpy.types.UILayout | None], holder: Struct, context: bpy.types.Context) -> None:
        """Draws the header of the panel and its body while open."""
        header, body = layouts
        title, content = draws
        seq.iter(lambda part: title(part, holder, context) if self.header else part.label(text=heading))(option.of_optional(header).to_list())
        seq.iter(lambda part: content(part, holder, context))(option.of_optional(body).to_list())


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


def gridded(text: str, layout: bpy.types.UILayout) -> bpy.types.UILayout:
    """Places text in the label cell, returning the value cell, the container of a layout function that draws no label of its own."""
    names, values = split(layout)
    names.alignment = "RIGHT"
    names.label(text=text)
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
        case _, value if value is not None and "icon_value" in parameters:
            widget, selected = button()
            return {"icon_value": value(*Icons.tint(layout.emboss, context.area, context.region, widget, selected=selected))}
        case str(name), _ if "icon" in parameters:
            return {"icon": name}
        case _:
            return {}


def is_invoked(operator: object) -> bool:
    """Whether an operator runs `invoke`, every operator but an extension command without invoke form or seed."""
    return not isinstance(operator, Operator) or operator.invoked


def draw_button(layout: bpy.types.UILayout, function: bpy.types.Function, operator: tuple[str, Pairs], keywords: Keywords, *, invoked: bool) -> Outcome[None]:
    """Draws the button under the invoking counterpart of an `EXEC_*` operator context, then fills the properties the function answers."""
    prior = layout.operator_context
    target = INVOKED_CONTEXTS.get(prior, prior) if invoked else prior
    with operator_context(layout, target):
        properties = getattr(layout, function.identifier)(operator[0], **keywords)
    return filled(operator, properties) if properties is not None or operator[1] else Ok(None)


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
    "ContextMember",
    "Iconed",
    "Keywords",
    "Layout",
    "LayoutOwner",
    "LayoutStyle",
    "Opens",
    "OperatorButton",
    "Property",
    "Row",
    "RowContent",
    "RowDraw",
    "Separator",
    "TextAlign",
    "aligned",
    "draw_button",
    "even",
    "gridded",
    "grouped",
    "icon_keywords",
    "layout_method",
    "operator_button",
    "operator_context",
    "realized",
    "split",
]

"""Layout rows drawn once per extension identity, each declaring what it reads, and the containers rows open."""

from collections.abc import Callable, Iterable, Mapping
from functools import partial
from types import MappingProxyType
from typing import Final, override, Protocol, runtime_checkable

from _bl_ui_utils.layout import operator_context  # ruff: ignore[import-private-name]
import bpy
from expression import NOTHING, Ok, Option, option, Some
from expression.collections import seq
import msgspec

from rasm.records import accumulated, Fault, joined, Outcome, Reason

from ...commands.operators import Command, filled, idname, Operator, Pairs, Placement, PopupTarget
from ...data._lifecycle.identity import Identity
from ...data._lifecycle.registration import acquired_rows, Acquisitions, Declaration
from ...data._rna.conditions import Condition, satisfied
from ...data._rna.descriptors import Scalar
from ...data._rna.paths import rna_definition, Struct
from .._resources.icons import Icon, Icons, IconValue, Widget
from .members import bound, LocatedMembers, Member

# --- [TYPES] ----------------------------------------------------------------------------

type RowDraw = Callable[[bpy.types.UILayout, Struct, bpy.types.Context], None]
type Keywords = Mapping[str, Scalar]
type LayoutOwner = bpy.types.Panel | bpy.types.Menu | bpy.types.Header | bpy.types.AddonPreferences
type RowContent = Row | RowDraw
type ContextMember = Callable[[Struct, bpy.types.Context], Option[Struct | str]]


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
        column.active = satisfied(self.condition, context, Some(holder))
        draw(column, holder, context)


class Layout(ConditionalRow, frozen=True, kw_only=True):
    """Rows drawn in the sub-layout `container` opens, the drawing layout while unset, with the context members it publishes, hidden while `visible` fails.

    Builder rows follow the declared rows and realize once the extension registers, the declarations they hold registering as the layout's `prerequisites`.
    """

    rows: tuple[RowContent, ...] = ()
    builder: Option[Callable[[Identity], Outcome[tuple[RowContent, ...]]]] = NOTHING
    container: Option[Callable[[bpy.types.UILayout], bpy.types.UILayout]] = NOTHING
    published: Mapping[str, ContextMember] = MappingProxyType({})
    visible: Option[Condition] = NOTHING
    prerequisites: tuple[Declaration, ...] = ()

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
        """Opens the container with its context members and draws the rows into it while `visible` holds."""
        match satisfied(self.visible, context, Some(holder)):
            case True:
                inner = self.container.map(lambda container: container(layout)).default_value(layout)
                _published(self.published, inner, holder, context)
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
    """Bound member drawn through a layout function, `prop` unless stated, `prop_search` over the `search` collection while no other function is stated.

    Function naming a `property` parameter takes the member's owner and name first, any other the struct the member points at, of the type its first parameter declares.
    `keywords` are the function's own parameters.
    Icon passes as `icon_value`, an element path as `index`, and a member with a scope takes the mixed label while its owners' values differ.
    """

    target: Member
    function: bpy.types.Function = FUNCTIONS["prop"]
    search: Option[Member] = NOTHING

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
        """Draws the function at the located owner and search items, or at the located struct, under the scope's label ahead of the stated keywords and the icon tinted for the button."""
        function = FUNCTIONS["prop_search"] if self.search.is_some() and self.function == FUNCTIONS["prop"] else self.function
        (member, at), names = held[0], function.parameters
        index = member.index.map(lambda element: {"index": element}).default_value({})
        iconed = icon.map(lambda value: _iconed(value, layout, context, self.widget(function, member.prop, getattr(*at)))).default_value({})
        options = self.target.labelled(member, context).map(lambda label: {**{key: value for key, value in label.items() if key in names}, **self.keywords, **index, **iconed})
        arguments = tuple(part for _, located in held for part in located) if "property" in names else (getattr(*at),)
        seq.iter(lambda chosen: getattr(layout, function.identifier)(*arguments, **chosen))(identity.reports.settled(options).to_list())

    def widget(self, function: bpy.types.Function, prop: bpy.types.Property, value: object) -> tuple[Option[Widget], bool]:
        """Returns the widget Blender draws the button as and whether it draws selected, Nothing for a button drawing as a label."""
        keywords = self.keywords
        match function.identifier, prop:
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
    """Operator button over a placement or command through a layout operator function, `operator` unless stated.

    `keywords` are the function's parameters after the operator, and a command's own icon serves while none is stated.
    Placement values fill the properties the function answers.
    Invoked command raises its form even where the layout's opener sets an `EXEC_*` operator context.
    """

    target: Placement | Command
    function: bpy.types.Function = FUNCTIONS["operator"]
    published: Mapping[str, ContextMember] = MappingProxyType({})

    @property
    def placement(self) -> Placement:
        """Placement the button presses."""
        return self.target if isinstance(self.target, Placement) else Placement(self.target)

    def acquisitions(self, _identity: Identity, /) -> Acquisitions:
        """Acquires the extension command."""
        return acquired_rows((self.placement,))

    def drawn(self, identity: Identity, /) -> Outcome[RowDraw]:
        """Resolves the placement, icon, and the widget the function draws once into the button draw: a dropdown, expanded rows, a toolbar item for a tool, or an operator button."""
        placement = self.placement
        operator, icon = placement.resolved(identity), self.icon.or_else(placement.operator.icon if isinstance(placement.operator, Command) else NOTHING)
        match self.function.identifier, operator[0] == idname(identity, bpy.ops.wm.tool_set_by_id):
            case "operator_menu_enum", _:
                widget: Widget = lambda ui: ui.wcol_menu
            case "operator_enum", _:
                widget = lambda ui: ui.wcol_radio
            case _, True:
                widget = lambda ui: ui.wcol_toolbar_item
            case _:
                widget = lambda ui: ui.wcol_tool
        return Icons.value(identity, icon).map(lambda value: partial(self.shown, identity, operator, value.map(lambda tinted: (tinted, widget))))

    def shown(self, identity: Identity, operator: tuple[str, Pairs], icon: Option[tuple[IconValue, Widget]], layout: bpy.types.UILayout, holder: Struct, context: bpy.types.Context) -> None:
        """Draws the button in a row holding the context members it publishes, its icon tinted for its widget, selected while depressed."""
        line = layout.row(align=True) if self.published else layout
        _published(self.published, line, holder, context)
        iconed = icon.map(lambda held: _iconed(held[0], line, context, (Some(held[1]), self.keywords.get("depress") is True))).default_value({})
        identity.reports.faulted(_button(line, self.function, operator, {**self.keywords, **iconed}, invoked=_invoked(self.placement.operator)))


class Opens(Iconed, frozen=True, kw_only=True):
    """Layout button opening a stock or extension menu, panel, or asset shelf through the button its kind names, `keywords` its parameters after the opened name."""

    target: PopupTarget

    def drawn(self, identity: Identity, /) -> Outcome[RowDraw]:
        """Resolves the opened name, button, icon, and keywords once, refusing a kind that opens through its operator alone."""
        kind = self.target.kind
        button = kind.button.to_result_with(lambda: Fault.of(Reason.ABSENT, kind.name, member="layout button"))
        return button.bind(lambda function: Icons.value(identity, self.icon).map(lambda value: partial(self.shown, function, idname(identity, self.target), value)))

    def shown(self, function: bpy.types.Function, name: str, icon: Option[IconValue], layout: bpy.types.UILayout, _holder: Struct, context: bpy.types.Context) -> None:
        """Draws the opener button, its icon tinted for the dropdown widget."""
        getattr(layout, function.identifier)(name, **self.keywords, **icon.map(lambda value: _iconed(value, layout, context, (Some(lambda ui: ui.wcol_menu), False))).default_value({}))


class Label(Iconed, frozen=True, kw_only=True):
    """Fixed text, or texts and keyword sets read each redraw and drawn untranslated, through a label function, `label_multiline` unless stated.

    Each live text or keyword set draws one item, `progress`, `link`, and `label_markdown` taking live parameters.
    `label_multiline` draws as `label` in a horizontal layout, which gives it no width to wrap in.
    """

    text: str | Callable[[bpy.types.Context], Iterable[str | Keywords]]
    function: bpy.types.Function = FUNCTIONS["label_multiline"]

    def drawn(self, identity: Identity, /) -> Outcome[RowDraw]:
        """Resolves the icon once, returning the draw reading live text each redraw."""
        return Icons.value(identity, self.icon).map(lambda value: partial(self.shown, value))

    def shown(self, icon: Option[IconValue], layout: bpy.types.UILayout, _holder: Struct, context: bpy.types.Context) -> None:
        """Draws each text, the stated keywords the drawing function takes kept, its icon tinted in the region's text."""
        keywords = {**self.keywords, **icon.map(lambda value: _iconed(value, layout, context, (NOTHING, False))).default_value({})}
        function = FUNCTIONS["label"] if self.function == FUNCTIONS["label_multiline"] and layout.direction == "HORIZONTAL" else self.function
        chosen = keywords if function == self.function else {name: value for name, value in keywords.items() if name not in self.function.parameters or name in function.parameters}
        parts = ((self.text, {}),) if isinstance(self.text, str) else ((part, {"translate": False}) for part in self.text(context))
        place = getattr(layout, function.identifier)
        seq.iter(lambda row: place(**{**chosen, **row[1], **({"text": row[0]} if isinstance(row[0], str) else row[0])}))(parts)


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


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [DRAWING]


def operator_button(layout: bpy.types.UILayout, identity: Identity, placement: Placement, keywords: Keywords = MappingProxyType({}), /) -> Outcome[None]:
    """Draws an operator button over a placement built this redraw, `keywords` its `operator` parameters."""
    operator = FUNCTIONS["operator"]
    return _button(layout, operator, placement.resolved(identity), keywords, invoked=_invoked(placement.operator))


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


def _iconed(icon: IconValue, layout: bpy.types.UILayout, context: bpy.types.Context, button: tuple[Option[Widget], bool]) -> Keywords:
    """Returns the `icon_value` keyword of the icon in the text color of the widget the button draws as, its selected text while the button draws selected."""
    widget, selected = button
    return {"icon_value": icon(*Icons.tint(layout.emboss, context.area, context.region, widget, selected=selected))}


def _invoked(operator: object) -> bool:
    """Whether an operator runs `invoke`, every operator but an extension command without invoke form or seed."""
    return not isinstance(operator, Operator) or operator.invoked


def _button(layout: bpy.types.UILayout, function: bpy.types.Function, operator: tuple[str, Pairs], keywords: Keywords, *, invoked: bool) -> Outcome[None]:
    """Draws the button under the invoking counterpart of an `EXEC_*` operator context, then fills the properties the function answers."""
    prior = layout.operator_context
    with operator_context(layout, prior.replace("EXEC", "INVOKE", 1) if invoked else prior):  # type: ignore[func-returns-value]  # ty: ignore[invalid-context-manager]
        properties = getattr(layout, function.identifier)(operator[0], **keywords)
    return filled(operator, properties) if properties is not None or operator[1] else Ok(None)


def _published(members: Mapping[str, ContextMember], layout: bpy.types.UILayout, holder: Struct, context: bpy.types.Context) -> None:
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

    return accumulated(map(drawn, rows)).map(lambda draws: draws[0] if len(draws) == 1 else partial(_joined, draws))


def layout_method(draw: RowDraw) -> Callable[[LayoutOwner, bpy.types.Context], None]:
    """Returns a host draw method drawing over the context as holder in the owner's layout, a function as the host's class check requires."""

    def method(owner: LayoutOwner, context: bpy.types.Context) -> None:
        seq.iter(lambda layout: draw(layout, context, context))(option.of_optional(owner.layout).to_list())

    return method


def _joined(draws: tuple[RowDraw, ...], layout: bpy.types.UILayout, holder: Struct, context: bpy.types.Context) -> None:
    """Draws in row order over one holder."""
    seq.iter(lambda draw: draw(layout, holder, context))(draws)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "FUNCTIONS",
    "ConditionalRow",
    "ContextMember",
    "Iconed",
    "Keywords",
    "Label",
    "Layout",
    "LayoutOwner",
    "Opens",
    "OperatorButton",
    "Property",
    "Row",
    "RowContent",
    "RowDraw",
    "Separator",
    "aligned",
    "even",
    "gridded",
    "grouped",
    "layout_method",
    "operator_button",
    "realized",
    "split",
]

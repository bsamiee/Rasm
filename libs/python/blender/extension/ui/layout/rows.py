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

from rasm.records import accumulated, combined, Fault, joined, label, Outcome, Reason

from ...commands.operators import Command, filled, idname, Operation, Operator, Pairs, Placement, PopupKind, PopupTarget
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
type Emboss = Literal["NORMAL", "NONE", "PULLDOWN_MENU", "PIE_MENU", "NONE_OR_STATUS"]
type TextAlign = Literal["LEFT", "RIGHT"]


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
    "INVOKE_DEFAULT": "INVOKE_DEFAULT",
    "INVOKE_REGION_WIN": "INVOKE_REGION_WIN",
    "INVOKE_REGION_CHANNELS": "INVOKE_REGION_CHANNELS",
    "INVOKE_REGION_PREVIEW": "INVOKE_REGION_PREVIEW",
    "INVOKE_AREA": "INVOKE_AREA",
    "INVOKE_SCREEN": "INVOKE_SCREEN",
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
    ui_units_x: Option[float] = NOTHING
    ui_units_y: Option[float] = NOTHING
    scale_x: Option[float] = NOTHING
    scale_y: Option[float] = NOTHING
    active_default: Option[bool] = NOTHING
    activate_init: Option[bool] = NOTHING
    emboss: Option[Emboss] = NOTHING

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
                seq.iter(lambda value: setattr(inner, "ui_units_x", value))(self.ui_units_x.to_list())
                seq.iter(lambda value: setattr(inner, "ui_units_y", value))(self.ui_units_y.to_list())
                seq.iter(lambda value: setattr(inner, "scale_x", value))(self.scale_x.to_list())
                seq.iter(lambda value: setattr(inner, "scale_y", value))(self.scale_y.to_list())
                seq.iter(lambda value: setattr(inner, "active_default", value))(self.active_default.to_list())
                seq.iter(lambda value: setattr(inner, "activate_init", value))(self.activate_init.to_list())
                seq.iter(lambda value: setattr(inner, "emboss", value))(self.emboss.to_list())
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


class Label(Iconed, frozen=True, kw_only=True):
    """Fixed text, or texts and keyword sets read each redraw and drawn untranslated, through a label function, `label_multiline` unless stated."""

    text: str | Callable[[bpy.types.Context], Iterable[str | Keywords]]
    function: bpy.types.Function = FUNCTIONS["label_multiline"]

    def drawn(self, identity: Identity, /) -> Outcome[RowDraw]:
        """Resolves the icon once, returning the draw reading live text each redraw."""
        return Icons.value(identity, self.icon).map(lambda value: partial(self.shown, value))

    def shown(self, icon: Option[IconValue], layout: bpy.types.UILayout, _holder: Struct, context: bpy.types.Context) -> None:
        """Draws each text, the stated keywords the drawing function takes kept, its icon tinted in the region's text."""
        function = FUNCTIONS["label"] if self.function == FUNCTIONS["label_multiline"] and layout.direction == "HORIZONTAL" else self.function
        chosen = self.keywords if function == self.function else {name: value for name, value in self.keywords.items() if name not in self.function.parameters or name in function.parameters}
        keywords = {**chosen, **icon_keywords(function, self.icon, icon, layout, context, lambda: (NOTHING, False))}
        parts = ((self.text, {}),) if isinstance(self.text, str) else ((part, {"translate": False}) for part in self.text(context))
        place = getattr(layout, function.identifier)
        seq.iter(lambda row: place(**{**keywords, **row[1], **({"text": row[0]} if isinstance(row[0], str) else row[0])}))(parts)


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


# --- [BLENDER_54_ROWS]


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

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Attachment the boolean state property reads, if any."""
        return tuple(held for member in self.prop.to_list() for held in member.prerequisites)

    def acquisitions(self, _identity: Identity, /) -> Acquisitions:
        """Acquires header and body rows."""
        return acquired_rows(self.children)

    def drawn(self, identity: Identity, /) -> Outcome[RowDraw]:
        """Realizes header and body draws and validates either `prop` or `key`."""
        match self.prop, self.key:
            case Some(member), _:
                return joined(
                    lambda header_draw, body_draw, located: bound(identity, (located,), partial(self.shown_prop, header_draw, body_draw)),
                    realized(self.header, identity),
                    realized(self.rows, identity),
                    member.located(identity),
                )
            case _, Some(panel_key):
                panel_id = identity.identifier(panel_key)
                heading = self.title.default_with(lambda: label(panel_key))
                return combined(lambda header_draw, body_draw: partial(self.shown_region, panel_id, heading, header_draw, body_draw), realized(self.header, identity), realized(self.rows, identity))
            case _:
                return Error(Fault.of(Reason.INVALID, "Collapsible", member="key or prop"))

    def shown_region(self, panel_id: str, heading: str, header_draw: RowDraw, body_draw: RowDraw, layout: bpy.types.UILayout, holder: Struct, context: bpy.types.Context) -> None:
        """Draws region-keyed `layout.panel(panel_id, default_closed=...)`."""
        header_layout, body_layout = layout.panel(panel_id, default_closed=self.default_closed)
        if not self.header:
            header_layout.label(text=heading)
        else:
            header_draw(header_layout, holder, context)
        seq.iter(lambda body: body_draw(body, holder, context))(option.of_optional(body_layout).to_list())

    def shown_prop(self, header_draw: RowDraw, body_draw: RowDraw, held: LocatedMembers, layout: bpy.types.UILayout, holder: Struct, context: bpy.types.Context) -> None:
        """Draws property-backed `layout.panel_prop(owner, prop_name)`."""
        (member, (owner, prop_name)) = held[0]
        header_layout, body_layout = layout.panel_prop(owner, prop_name)
        match header_layout:
            case bpy.types.UILayout() as header:
                if not self.header:
                    header.label(text=self.title.default_value(member.prop.name))
                else:
                    header_draw(header, holder, context)
            case None:
                pass
        seq.iter(lambda body: body_draw(body, holder, context))(option.of_optional(body_layout).to_list())


class TextBox(ConditionalRow, frozen=True, kw_only=True):
    """Blender 5.4 multi-line `UILayout.textbox` or `UILayout.textbox_with_state`."""

    target: Member
    state: Option[Member] = NOTHING
    initial_visible_lines: int = 3
    placeholder: str = ""
    text: Option[str] = NOTHING

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Attachments read by the target string and optional `TextboxState` member."""
        return (*self.target.prerequisites, *(held for member in self.state.to_list() for held in member.prerequisites))

    def drawn(self, identity: Identity, /) -> Outcome[RowDraw]:
        """Locates and binds the string target and optional `TextboxState` member."""
        located = accumulated(member.located(identity) for member in (self.target, *self.state.to_list()))
        return located.bind(lambda members: bound(identity, members, self.shown))

    def shown(self, held: LocatedMembers, layout: bpy.types.UILayout, _holder: Struct, _context: bpy.types.Context) -> None:
        """Draws `textbox_with_state` when a state member is bound, otherwise `textbox`."""
        _, (owner, prop_name) = held[0]
        title = self.text.default_value("")
        match held[1:]:
            case ((_, (state_owner, state_prop)),) if isinstance(textbox_state := getattr(state_owner, state_prop), bpy.types.TextboxState):
                layout.textbox_with_state(owner, prop_name, text=title, textbox_state=textbox_state, placeholder=self.placeholder)
            case _:
                layout.textbox(owner, prop_name, text=title, initial_visible_lines=self.initial_visible_lines, placeholder=self.placeholder)


class MultilineLabel(Iconed, frozen=True, kw_only=True):
    """Blender 5.4 `UILayout.label_multiline` with automatic `label` fallback in horizontal layouts."""

    text: str | Callable[[bpy.types.Context], str]
    alignment: Literal["LEFT", "RIGHT", "CENTER"] = "LEFT"
    max_lines: int = 0
    translate: bool = True

    def drawn(self, identity: Identity, /) -> Outcome[RowDraw]:
        """Resolves optional icon once."""
        return Icons.value(identity, self.icon).map(lambda value: partial(self.shown, value))

    def shown(self, icon: Option[IconValue], layout: bpy.types.UILayout, _holder: Struct, context: bpy.types.Context) -> None:
        """Draws wrapped multiline text or single-line text in horizontal containers, filtering keywords to target parameters."""
        content = self.text if isinstance(self.text, str) else self.text(context)
        function = FUNCTIONS["label"] if layout.direction == "HORIZONTAL" else FUNCTIONS["label_multiline"]
        chosen = {name: value for name, value in self.keywords.items() if name in function.parameters}
        iconed = icon_keywords(function, self.icon, icon, layout, context, lambda: (NOTHING, False))
        explicit: Keywords = (
            {"text": content, "translate": self.translate}
            if function == FUNCTIONS["label"]
            else {"text": content, "translate": self.translate, "alignment": self.alignment, "max_lines": self.max_lines}
        )
        getattr(layout, function.identifier)(**{**chosen, **explicit, **iconed})


class MarkdownLabel(ConditionalRow, frozen=True, kw_only=True):
    """Blender 5.4 `UILayout.label_markdown` for rich inline help and status formatting."""

    text: str | Callable[[bpy.types.Context], str]
    text_ctxt: str = ""
    translate: bool = True

    def drawn(self, _identity: Identity, /) -> Outcome[RowDraw]:
        """Returns the markdown label draw."""
        return Ok(self.shown)

    def shown(self, layout: bpy.types.UILayout, _holder: Struct, context: bpy.types.Context) -> None:
        """Draws formatted markdown text."""
        content = self.text if isinstance(self.text, str) else self.text(context)
        layout.label_markdown(text=content, text_ctxt=self.text_ctxt, translate=self.translate)


class Link(Iconed, frozen=True, kw_only=True):
    """Blender 5.4 `UILayout.link` clickable URL row."""

    url: str | Callable[[bpy.types.Context], str]
    text: str | Callable[[bpy.types.Context], str] = ""
    translate: bool = True

    def drawn(self, identity: Identity, /) -> Outcome[RowDraw]:
        """Resolves optional icon once."""
        return Icons.value(identity, self.icon).map(lambda value: partial(self.shown, value))

    def shown(self, icon: Option[IconValue], layout: bpy.types.UILayout, _holder: Struct, context: bpy.types.Context) -> None:
        """Draws the clickable URL link, filtering keywords to target parameters."""
        href = self.url if isinstance(self.url, str) else self.url(context)
        caption = self.text if isinstance(self.text, str) else self.text(context)
        function = FUNCTIONS["link"]
        chosen = {name: value for name, value in self.keywords.items() if name in function.parameters}
        iconed = icon_keywords(function, self.icon, icon, layout, context, lambda: (NOTHING, False))
        getattr(layout, function.identifier)(**{**chosen, "url": href, "text": caption, "translate": self.translate, **iconed})


class FilePath(ConditionalRow, frozen=True, kw_only=True):
    """Blender 5.4 `UILayout.template_filepath` bound to a file-path string member."""

    target: Member
    open_operator: Option[Command | Operation | str] = NOTHING
    filter_glob: str = ""
    placeholder: str = ""
    text: str = ""
    split_name: bool = False

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Attachments the path member reads."""
        return self.target.prerequisites

    def acquisitions(self, _identity: Identity, /) -> Acquisitions:
        """Acquires an extension `Command` supplied as `open_operator`, if any."""
        return acquired_rows(self.open_operator.to_list())

    def drawn(self, identity: Identity, /) -> Outcome[RowDraw]:
        """Locates and binds the target string member and resolves `open_operator`."""
        opener = self.open_operator.map(lambda op: op if isinstance(op, str) else idname(identity, op)).default_value("")
        return self.target.located(identity).bind(lambda located: bound(identity, (located,), partial(self.shown, opener)))

    def shown(self, opener: str, held: LocatedMembers, layout: bpy.types.UILayout, _holder: Struct, _context: bpy.types.Context) -> None:
        """Draws `template_filepath` with open operator and glob filter."""
        _, (owner, prop_name) = held[0]
        layout.template_filepath(owner, prop_name, open=opener, filter_glob=self.filter_glob, text=self.text, placeholder=self.placeholder, split_name=self.split_name)


class Progress(ConditionalRow, frozen=True, kw_only=True):
    """Blender 5.4 `UILayout.progress` bar or ring indicator."""

    factor: float | Callable[[bpy.types.Context], float]
    text: str | Callable[[bpy.types.Context], str] = ""
    kind: Literal["BAR", "RING"] = "BAR"
    translate: bool = True

    def drawn(self, _identity: Identity, /) -> Outcome[RowDraw]:
        """Returns the progress draw."""
        return Ok(self.shown)

    def shown(self, layout: bpy.types.UILayout, _holder: Struct, context: bpy.types.Context) -> None:
        """Draws progress clamped into `[0.0, 1.0]`."""
        raw = self.factor if isinstance(self.factor, int | float) else self.factor(context)
        caption = self.text if isinstance(self.text, str) else self.text(context)
        layout.progress(text=caption, translate=self.translate, factor=min(1.0, max(0.0, float(raw))), type=self.kind)


class SceneCompositorEffects(ConditionalRow, frozen=True, kw_only=True):
    """Blender 5.4 `UILayout.template_scene_compositor_effects()` compositor effects stack widget."""

    @staticmethod
    def drawn(_identity: Identity, /) -> Outcome[RowDraw]:
        """Returns the scene compositor effects template draw."""
        return Ok(SceneCompositorEffects.shown)

    @staticmethod
    def shown(layout: bpy.types.UILayout, _holder: Struct, _context: bpy.types.Context) -> None:
        """Draws the native Blender 5.4 scene compositor effects UI stack."""
        layout.template_scene_compositor_effects()


class LightLinking(ConditionalRow, frozen=True, kw_only=True):
    """Blender 5.4 `UILayout.template_light_linking_collection(context_layout, data, property)` over a shared `context_layout`."""

    target: Member
    controls: tuple[RowContent, ...] = ()

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Attachments the target collection pointer reads."""
        return self.target.prerequisites

    def acquisitions(self, _identity: Identity, /) -> Acquisitions:
        """Acquires sibling controls sharing the light-linking context row."""
        return acquired_rows(self.controls)

    def drawn(self, identity: Identity, /) -> Outcome[RowDraw]:
        """Locates and binds the light-linking collection member and any sibling controls."""
        side = realized(self.controls, identity).map(Some) if self.controls else Ok(NOTHING)
        return self.target.located(identity).bind(lambda located: side.bind(lambda drawn_controls: bound(identity, (located,), partial(LightLinking.shown, drawn_controls))))

    @staticmethod
    def shown(controls: Option[RowDraw], held: LocatedMembers, layout: bpy.types.UILayout, holder: Struct, context: bpy.types.Context) -> None:
        """Draws the linking collection bound to the enclosing `layout` directly when standalone, or inside one shared `row` alongside `controls`."""
        _, (owner, prop_name) = held[0]
        match controls:
            case Some(draw_controls):
                row = layout.row()
                row.column().template_light_linking_collection(row, owner, prop_name)
                draw_controls(row.column(align=True), holder, context)
            case _:
                layout.column().template_light_linking_collection(layout, owner, prop_name)


class PopupConfirm(Iconed, frozen=True, kw_only=True):
    """Blender 5.4 `UILayout.template_popup_confirm` confirmation button bar."""

    target: Placement | Command
    text: str = ""
    cancel_text: str = ""
    cancel_default: bool = False

    @property
    def placement(self) -> Placement:
        """Placement the confirmation executes."""
        return self.target if isinstance(self.target, Placement) else Placement(self.target)

    def acquisitions(self, _identity: Identity, /) -> Acquisitions:
        """Acquires an extension command target."""
        return acquired_rows((self.placement,))

    def drawn(self, identity: Identity, /) -> Outcome[RowDraw]:
        """Resolves the confirmation operator placement once."""
        placement = self.placement
        operator = placement.resolved(identity)
        icon = self.icon.or_else(placement.operator.icon if isinstance(placement.operator, Command) else NOTHING)
        return Icons.value(identity, icon).map(lambda value: partial(self.shown, identity, operator, icon, value))

    def shown(self, identity: Identity, operator: tuple[str, Pairs], source: Option[Icon], icon: Option[IconValue], layout: bpy.types.UILayout, _holder: Struct, context: bpy.types.Context) -> None:
        """Draws the native confirm/cancel row and populates operator properties."""
        function = FUNCTIONS["template_popup_confirm"]
        iconed = icon_keywords(function, source, icon, layout, context, lambda: (Some(lambda ui: ui.wcol_tool), False))
        keywords: Keywords = {**self.keywords, "text": self.text, "cancel_text": self.cancel_text, "cancel_default": self.cancel_default, **iconed}
        identity.telemetry.faulted(draw_button(layout, function, operator, keywords, invoked=False))


class PropSearch(Iconed, frozen=True, kw_only=True):
    """Blender 5.4 `UILayout.prop_search` row with explicit suggestion and item search options."""

    target: Member
    search: Member
    text: Option[str] = NOTHING
    results_are_suggestions: bool = False
    item_search_property: str = ""

    @property
    @override
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Attachments read by target and search members plus packaged icon set."""
        return (*self.target.prerequisites, *self.search.prerequisites, *super().prerequisites)

    def drawn(self, identity: Identity, /) -> Outcome[RowDraw]:
        """Locates and binds target and search collection members once."""
        located = accumulated((self.target.located(identity), self.search.located(identity)))
        return joined(lambda value, members: bound(identity, members, partial(self.shown, identity, value)), Icons.value(identity, self.icon), located)

    def shown(self, identity: Identity, icon: Option[IconValue], held: LocatedMembers, layout: bpy.types.UILayout, _holder: Struct, context: bpy.types.Context) -> None:
        """Draws `layout.prop_search` over the located target and search collection."""
        (member, (owner, prop_name)), (_, (search_owner, search_prop)) = held[0], held[1]
        function = FUNCTIONS["prop_search"]
        iconed = icon_keywords(function, self.icon, icon, layout, context, lambda: (Some(lambda ui: ui.wcol_text), False))
        base: dict[str, Scalar] = {
            "results_are_suggestions": self.results_are_suggestions,
            **({"item_search_property": self.item_search_property} if self.item_search_property else {}),
            **self.text.map(lambda caption: {"text": caption}).default_value({}),
        }
        options = self.target.labelled(member, context).map(lambda title: {**title, **base, **self.keywords, **iconed})
        seq.iter(lambda chosen: getattr(layout, function.identifier)(owner, prop_name, search_owner, search_prop, **chosen))(identity.telemetry.settled(options).to_list())


class PopoverButton(Iconed, frozen=True, kw_only=True):
    """Blender 5.4 `UILayout.popover` button opening a panel by class or extension key."""

    panel: type[bpy.types.Panel] | Key
    text: str = ""
    direction: Literal["VERTICAL", "HORIZONTAL"] = "VERTICAL"

    def drawn(self, identity: Identity, /) -> Outcome[RowDraw]:
        """Resolves panel `bl_idname` and icon once."""
        panel_id = idname(identity, PopupTarget(self.panel, PopupKind.PANEL))
        return Icons.value(identity, self.icon).map(lambda value: partial(self.shown, panel_id, value))

    def shown(self, panel_id: str, icon: Option[IconValue], layout: bpy.types.UILayout, _holder: Struct, context: bpy.types.Context) -> None:
        """Draws `layout.popover` with tinted icon."""
        function = FUNCTIONS["popover"]
        iconed = icon_keywords(function, self.icon, icon, layout, context, lambda: (Some(lambda ui: ui.wcol_menu), False))
        getattr(layout, function.identifier)(panel_id, text=self.text, direction=self.direction, **self.keywords, **iconed)


class ShelfPopover(Iconed, frozen=True, kw_only=True):
    """Blender 5.4 `UILayout.template_asset_shelf_popover` button opening an asset shelf by class or extension key."""

    shelf: type[bpy.types.AssetShelf] | Key
    name: str = ""

    def drawn(self, identity: Identity, /) -> Outcome[RowDraw]:
        """Resolves asset shelf `bl_idname` and icon once."""
        shelf_id = idname(identity, PopupTarget(self.shelf, PopupKind.SHELF))
        return Icons.value(identity, self.icon).map(lambda value: partial(self.shown, shelf_id, value))

    def shown(self, shelf_id: str, icon: Option[IconValue], layout: bpy.types.UILayout, _holder: Struct, context: bpy.types.Context) -> None:
        """Draws `layout.template_asset_shelf_popover` with tinted icon."""
        function = FUNCTIONS["template_asset_shelf_popover"]
        iconed = icon_keywords(function, self.icon, icon, layout, context, lambda: (Some(lambda ui: ui.wcol_menu), False))
        getattr(layout, function.identifier)(shelf_id, name=self.name, **self.keywords, **iconed)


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
    target = INVOKED_CONTEXTS[prior] if invoked else prior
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
    "Emboss",
    "FilePath",
    "Iconed",
    "Keywords",
    "Label",
    "Layout",
    "LayoutOwner",
    "LightLinking",
    "Link",
    "MarkdownLabel",
    "MultilineLabel",
    "Opens",
    "OperatorButton",
    "PopoverButton",
    "PopupConfirm",
    "Progress",
    "PropSearch",
    "Property",
    "Row",
    "RowContent",
    "RowDraw",
    "SceneCompositorEffects",
    "Separator",
    "ShelfPopover",
    "TextAlign",
    "TextBox",
    "aligned",
    "even",
    "gridded",
    "grouped",
    "layout_method",
    "operator_button",
    "operator_context",
    "realized",
    "split",
]

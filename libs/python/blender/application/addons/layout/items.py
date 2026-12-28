"""Compose the content of native layouts."""

from collections.abc import Callable, Iterable, Mapping
from dataclasses import dataclass, KW_ONLY
from functools import partial
from pathlib import Path
from typing import Final, Literal, Protocol, runtime_checkable, TYPE_CHECKING, TypedDict, Unpack

import bpy
from expression import Error, Ok, Option, option, Some
from expression.extra.result import catch

from rasm.addons.addon import Addon
from rasm.addons.icons import Icon, icon_declarations, icon_value, IconValue
from rasm.addons.operators.operator import documented, Draw
from rasm.addons.registration.declarations import Declaration, Declarations, declared_by
from rasm.addons.theme import CLEAR, label_color, WidgetRole
from rasm.datablocks.errors import report
from rasm.datablocks.rna.conditions import Condition
from rasm.datablocks.rna.structs import BpyStruct
from rasm.records.faults import Fault, Faults, Outcome, Reason

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------

type Content = LayoutItem | Draw[BpyStruct]
type ContextMember = Callable[[Addon, bpy.types.Context, BpyStruct], Option[BpyStruct | str]]


@runtime_checkable
class LayoutItem(Protocol):
    """Declared content of a layout. An item reaching commands, classes or settings also defines `declarations`."""

    def drawn(self, addon: Addon, /) -> Outcome[Draw[BpyStruct]]:
        """Resolves what stays fixed between redraws into the item's draw. A refusal shows in the item's place."""
        ...


# --- [LAYOUTS]


class LayoutStyle(TypedDict, total=False):
    """Native layout properties, each condition read on every redraw."""

    activate_init: bool
    active: Condition | bool
    active_default: bool
    alert: Condition | bool
    alignment: Literal["EXPAND", "LEFT", "CENTER", "RIGHT"]
    emboss: Literal["NORMAL", "NONE", "PULLDOWN_MENU", "PIE_MENU", "NONE_OR_STATUS"]
    enabled: Condition | bool
    operator_context: "rna_enums.OperatorContextItems"
    scale_x: float
    scale_y: float
    ui_units_x: float
    ui_units_y: float
    use_property_decorate: bool
    use_property_split: bool


class LayoutOptions(LayoutStyle, total=False):
    """Style, visibility and context members of a layout, items it builds for one extension and what they reach besides themselves."""

    build: Callable[[Addon], Outcome[tuple[Content, ...]]]
    context: Mapping[str, ContextMember]
    prerequisites: tuple[Declaration, ...]
    visible: Condition


class Layout:
    """Items drawn in order, under a sublayout with its own style while `visible` holds.

    Items `build` makes for the extension follow the stated ones and register with them.
    """

    __slots__ = ("items", "options", "sublayout")

    def __init__(self, *items: Content, sublayout: Callable[[bpy.types.UILayout], bpy.types.UILayout] | None = None, **options: Unpack[LayoutOptions]) -> None:
        """Group items under the sublayout a native layout function opens."""
        self.items: Final = items
        self.sublayout: Final = sublayout
        self.options: Final = options

    @staticmethod
    def row(*items: Content, align: bool = False, heading: str = "", **options: Unpack[LayoutOptions]) -> "Layout":
        """Places items side by side."""
        return Layout(*items, sublayout=lambda layout: layout.row(align=align, heading=heading), **options)

    @staticmethod
    def column(*items: Content, align: bool = False, heading: str = "", **options: Unpack[LayoutOptions]) -> "Layout":
        """Places items under each other."""
        return Layout(*items, sublayout=lambda layout: layout.column(align=align, heading=heading), **options)

    @staticmethod
    def grid(*items: Content, columns: int = 0, align: bool = False, **options: Unpack[LayoutOptions]) -> "Layout":
        """Fills even columns row by row, as many as the region fits while `columns` is zero."""
        return Layout(*items, sublayout=lambda layout: layout.grid_flow(row_major=True, columns=columns, even_columns=True, align=align), **options)

    @staticmethod
    def split(*items: Content, factor: float = 0.0, align: bool = False, **options: Unpack[LayoutOptions]) -> "Layout":
        """Gives the first item a share of the width and the others the rest, even shares while `factor` is zero."""
        return Layout(*items, sublayout=lambda layout: layout.split(factor=factor, align=align), **options)

    @staticmethod
    def box(*items: Content, **options: Unpack[LayoutOptions]) -> "Layout":
        """Frames items in a box."""
        return Layout(*items, sublayout=lambda layout: layout.box(), **options)

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """What the items reach besides themselves."""
        return self.options.get("prerequisites", ())

    def declarations(self, addon: Addon, /) -> Outcome[Declarations]:
        """Acquires what the stated and built items reach."""
        return self._content(addon).map(declared_by)

    def _content(self, addon: Addon, /) -> Outcome[tuple[Content, ...]]:
        build = self.options.get("build")
        return Ok(self.items) if build is None else build(addon).map(lambda built: (*self.items, *built))

    def drawn(self, addon: Addon, /) -> Outcome[Draw[BpyStruct]]:
        """Realizes the items once, reading the conditions and context members each redraw."""
        style = tuple((name, value) for name, value in self.options.items() if name in LayoutStyle.__annotations__)
        members, visible = tuple(self.options.get("context", {}).items()), self.options.get("visible")
        sublayout = self.sublayout or (_continued if style or members else None)

        def opened(draw: Draw[BpyStruct], layout: bpy.types.UILayout, context: bpy.types.Context, data: BpyStruct, held: Addon) -> None:
            if visible is not None and not visible.holds(context, Some(data)):
                return
            inner = layout if sublayout is None else sublayout(layout)
            for name, value in style:
                setattr(inner, name, value.holds(context, Some(data)) if isinstance(value, Condition) else value)
            for name, member in members:
                match member(held, context, data):
                    case Some(str(text)):
                        inner.context_string_set(name, text)
                    case Some(struct):
                        inner.context_pointer_set(name, struct)
                    case _:
                        pass
            draw(inner, context, data, held)

        return self._content(addon).map(lambda items: partial(opened, drawing(addon, items)))


# --- [TEXT]


class IconKeywords(TypedDict, total=False):
    """Icon argument of a layout function."""

    icon: "rna_enums.IconItems"
    icon_value: int


@dataclass(frozen=True, slots=True)
class LayoutIcon:
    """Icon resolved for one extension and tinted for the control showing it."""

    source: Icon | None
    value: IconValue | None = None

    @staticmethod
    def of(addon: Addon, source: Icon | None, /) -> "Outcome[LayoutIcon]":
        """Resolves the icon, refusing a name Blender lacks or a file the package lacks."""
        return icon_value(addon, option.of_optional(source)).map(lambda value: LayoutIcon(source, value.to_optional()))

    @property
    def name(self) -> "rna_enums.IconItems":
        """Built-in icon for a layout function that takes a name alone, `NONE` for a packaged icon or a data-block."""
        match self.source:
            case None | Path() | bpy.types.ID():
                return "NONE"
            case name:
                return name

    def keywords(self, layout: bpy.types.UILayout, context: bpy.types.Context, widget: WidgetRole | None = None, /, *, selected: bool = False) -> IconKeywords:
        """Keyword showing the icon, a packaged one in the text color of its widget."""
        match self.source, self.value:
            case str(), _:
                return {"icon": self.name}
            case _, None:
                return {}
            case Path(), tinted:
                return {"icon_value": tinted(label_color(context, layout.emboss, option.of_optional(widget), selected=selected))}
            case _, value:
                return {"icon_value": value(CLEAR)}


@dataclass(frozen=True, slots=True)
class Label:
    """Text wrapped to the region's width, or a text or lines read each redraw and drawn untranslated.

    A line can name a built-in icon of its own. `url` opens a web page from the text, and `markdown` draws headers, lists, emphasis, code and links.
    """

    text: "str | Callable[[Addon, bpy.types.Context], str | Iterable[str | tuple[str, rna_enums.IconItems]]]"
    _: KW_ONLY
    icon: Icon | None = None
    url: str | Callable[[Addon, bpy.types.Context], str] | None = None
    text_ctxt: str = ""
    translate: bool | None = None
    alignment: Literal["LEFT", "RIGHT", "CENTER"] = "LEFT"
    max_lines: int = 0
    markdown: bool = False

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Packaged icon the text sits beside."""
        return icon_declarations(option.of_optional(self.icon))

    def drawn(self, addon: Addon, /) -> Outcome[Draw[BpyStruct]]:
        """Resolves the icon once."""
        return LayoutIcon.of(addon, self.icon).map(lambda icon: partial(self._shown, icon))

    def _shown(self, icon: LayoutIcon, layout: bpy.types.UILayout, context: bpy.types.Context, _data: BpyStruct, addon: Addon) -> None:
        read = self.text if isinstance(self.text, str) else self.text(addon, context)
        translate = isinstance(self.text, str) if self.translate is None else self.translate
        for line in (read,) if isinstance(read, str) else read:
            text, symbol = (line, icon.keywords(layout, context)) if isinstance(line, str) else (line[0], IconKeywords(icon=line[1]))
            if self.url is not None:
                layout.link(url=self.url if isinstance(self.url, str) else self.url(addon, context), text=text, text_ctxt=self.text_ctxt, translate=translate, **symbol)
            elif self.markdown:
                layout.label_markdown(text=text, text_ctxt=self.text_ctxt, translate=translate)
            elif layout.direction == "HORIZONTAL":
                layout.label(text=text, text_ctxt=self.text_ctxt, translate=translate, **symbol)
            else:
                layout.label_multiline(text=text, text_ctxt=self.text_ctxt, translate=translate, alignment=self.alignment, max_lines=self.max_lines, **symbol)


# --- [OPERATIONS] -----------------------------------------------------------------------


def separator(kind: Literal["AUTO", "SPACE", "LINE"] = "AUTO", /, *, factor: float = 1.0) -> Draw[BpyStruct]:
    """Returns a draw leaving a space or a line between items."""
    return lambda layout, _context, _data, _addon: layout.separator(factor=factor, type=kind)


def drawing(addon: Addon, items: Iterable[Content], /, *, order: Callable[[Addon, bpy.types.Context], Iterable[int]] | None = None) -> Draw[BpyStruct]:
    """Returns one draw of the items, realized once, `order` choosing and arranging them by index each redraw.

    An item that refuses, or raises while it draws, shows the reason in its place, logs it and leaves the others as they are.
    """

    def realized(item: Content) -> Draw[BpyStruct]:
        match item.drawn(addon) if isinstance(item, LayoutItem) else Ok(item):
            case Ok(draw):
                return guarded(documented(item)[0], draw)
            case Error(faults):
                return refusal(addon, faults)

    def every(layout: bpy.types.UILayout, context: bpy.types.Context, data: BpyStruct, held: Addon) -> None:
        for part in parts if order is None else (parts[index] for index in order(held, context) if 0 <= index < len(parts)):
            part(layout, context, data, held)

    parts = tuple(map(realized, items))
    return parts[0] if order is None and len(parts) == 1 else every


def refusal(addon: Addon, faults: Faults, /) -> Draw[BpyStruct]:
    """Logs why something cannot be drawn and returns the draw saying so."""
    addon.log.record(faults)
    return partial(_draw_faults, faults)


def guarded(subject: str, draw: Draw[BpyStruct], /) -> Draw[BpyStruct]:
    """Returns a draw that shows and logs what the given one raises, where it stands."""
    attempted = catch(draw, exception=Exception)

    def shown(layout: bpy.types.UILayout, context: bpy.types.Context, data: BpyStruct, addon: Addon) -> None:
        if isinstance(answer := attempted(layout, context, data, addon), Error):
            faults = Fault.of(Reason.FAILED, subject, answer.error)
            addon.log.record(faults)
            _draw_faults(faults, layout, context, data, addon)

    return shown


def host_draw(subject: str, draw: Draw[BpyStruct], addon: Addon, /) -> Callable[[object, bpy.types.Context], None]:
    """Returns the draw method of a registered class, drawing over the context."""
    shown = guarded(subject, draw)

    def method(owner: object, context: bpy.types.Context) -> None:
        if isinstance(owner, bpy.types.Panel | bpy.types.Menu | bpy.types.Header) and (layout := owner.layout) is not None:
            shown(layout, context, context, addon)

    return method


def _draw_faults(faults: Faults, layout: bpy.types.UILayout, context: bpy.types.Context, data: BpyStruct, addon: Addon) -> None:
    for draw in Label(lambda _addon, _context: ((report(fault)[1], "ERROR") for fault in faults)).drawn(addon).to_option().to_list():
        draw(layout, context, data, addon)


def _continued(layout: bpy.types.UILayout, /) -> bpy.types.UILayout:
    return layout.row() if layout.direction == "HORIZONTAL" else layout.column()


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Content", "Label", "Layout", "LayoutItem", "separator"]

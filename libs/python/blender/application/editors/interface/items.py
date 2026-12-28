"""Compose the content of native layouts."""

from collections.abc import Callable, Iterable, Mapping
from dataclasses import dataclass
from functools import partial
from pathlib import Path
from types import MappingProxyType
from typing import Final, Literal, override, Protocol, runtime_checkable, TYPE_CHECKING, TypedDict, Unpack

import bpy
from expression import Ok, Option, option, Some
import msgspec

from rasm.addons.commands.operators import Draw
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.declarations import acquired_rows, Acquisitions, Declaration
from rasm.datablocks.rna.conditions import Condition
from rasm.datablocks.rna.structs import BpyStruct
from rasm.editors.icons import Icon, icon_value, IconValue
from rasm.editors.theme import CLEAR, label_color, WidgetRole
from rasm.records.faults import accumulated, Outcome
from rasm.records.fields import Identifier

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------

type Content = LayoutItem | Draw[BpyStruct]
type ContextMember = Callable[[Identity, bpy.types.Context, BpyStruct], Option[BpyStruct | str]]


@runtime_checkable
class LayoutItem(Protocol):
    """Declared content of a layout. An item reaching commands, classes or settings also defines `acquisitions`."""

    def drawn(self, identity: Identity, /) -> Outcome[Draw[BpyStruct]]:
        """Resolves what stays fixed between redraws into the item's draw, or every refusal."""
        ...


class Keyed(msgspec.Struct, frozen=True, kw_only=True):
    """Declaration of one native class, equal to any other of its kind under the same key."""

    key: Identifier

    @override
    def __eq__(self, other: object) -> bool:
        """Whether other declares the same class."""
        return type(other) is type(self) and other.key == self.key

    @override
    def __hash__(self) -> int:
        return hash((type(self), self.key))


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
    """Style, visibility, context members and identity-built items of a layout."""

    build: Callable[[Identity], Outcome[tuple[Content, ...]]]
    context: Mapping[str, ContextMember]
    prerequisites: tuple[Declaration, ...]
    visible: Condition


class IconKeywords(TypedDict, total=False):
    """Icon argument of a layout function."""

    icon: "rna_enums.IconItems"
    icon_value: int


class Layout:
    """Items drawn in order, under a sublayout with its own style while `visible` holds.

    Items `build` makes from the extension's identity follow the stated ones and register with them.
    """

    __slots__ = ("build", "context", "items", "prerequisites", "style", "sublayout", "visible")

    def __init__(
        self,
        *items: Content,
        sublayout: Callable[[bpy.types.UILayout], bpy.types.UILayout] | None = None,
        visible: Condition | None = None,
        context: Mapping[str, ContextMember] = MappingProxyType({}),
        build: Callable[[Identity], Outcome[tuple[Content, ...]]] | None = None,
        prerequisites: tuple[Declaration, ...] = (),
        **style: Unpack[LayoutStyle],
    ) -> None:
        """Group items under the sublayout a native layout function opens."""
        self.items: Final = items
        self.sublayout: Final = sublayout
        self.visible: Final = visible
        self.context: Final = context
        self.build: Final = build
        self.prerequisites: Final = prerequisites
        self.style: Final = style

    # --- [SUBLAYOUTS]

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

    # --- [REGISTRATION]

    def acquisitions(self, identity: Identity, /) -> Outcome[Acquisitions]:
        """Acquires what the stated and built items reach."""
        return self._content(identity).map(acquired_rows)

    def _content(self, identity: Identity, /) -> Outcome[tuple[Content, ...]]:
        return Ok(self.items) if self.build is None else self.build(identity).map(lambda built: (*self.items, *built))

    # --- [DRAWING]

    def drawn(self, identity: Identity, /) -> Outcome[Draw[BpyStruct]]:
        """Realizes the items once, reading the conditions and context members each redraw."""
        style, members = tuple(self.style.items()), tuple(self.context.items())
        sublayout = self.sublayout or (_continued if style or members else None)

        def opened(draw: Draw[BpyStruct], layout: bpy.types.UILayout, context: bpy.types.Context, data: BpyStruct, held: Identity) -> None:
            if self.visible is not None and not self.visible.holds(context, Some(data)):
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

        return self._content(identity).bind(partial(drawing, identity)).map(lambda draw: partial(opened, draw))


@dataclass(frozen=True, slots=True)
class LayoutIcon:
    """Icon resolved for one extension and tinted for the control showing it."""

    source: Icon | None
    value: IconValue | None = None

    @staticmethod
    def of(identity: Identity, source: Icon | None, /) -> "Outcome[LayoutIcon]":
        """Resolves the icon, refusing a name Blender lacks or a file the package lacks."""
        return icon_value(identity, option.of_optional(source)).map(lambda value: LayoutIcon(source, value.to_optional()))

    @property
    def named(self) -> IconKeywords:
        """Keyword of a built-in icon, for a layout function that takes a name alone."""
        return {"icon": self.source} if isinstance(self.source, str) else {}

    def keywords(self, layout: bpy.types.UILayout, context: bpy.types.Context, widget: WidgetRole | None = None, /, *, selected: bool = False) -> IconKeywords:
        """Keyword showing the icon, a packaged one in the text color of its widget."""
        match self.source, self.value:
            case str(), _:
                return self.named
            case _, None:
                return {}
            case Path(), tinted:
                return {"icon_value": tinted(label_color(context, layout.emboss, option.of_optional(widget), selected=selected))}
            case _, value:
                return {"icon_value": value(CLEAR)}


# --- [OPERATIONS] -----------------------------------------------------------------------


def separator(kind: Literal["AUTO", "SPACE", "LINE"] = "AUTO", /, *, factor: float = 1.0) -> Draw[BpyStruct]:
    """Returns a draw leaving a space or a line between items."""
    return lambda layout, _context, _data, _identity: layout.separator(factor=factor, type=kind)


def drawing(identity: Identity, items: Iterable[Content], /, *, order: Callable[[Identity, bpy.types.Context], Iterable[int]] | None = None) -> Outcome[Draw[BpyStruct]]:
    """Realizes items into one draw, `order` choosing and arranging them by index each redraw."""

    def realized(item: Content) -> Outcome[Draw[BpyStruct]]:
        return item.drawn(identity) if isinstance(item, LayoutItem) else Ok(item)

    def every(parts: tuple[Draw[BpyStruct], ...], layout: bpy.types.UILayout, context: bpy.types.Context, data: BpyStruct, held: Identity) -> None:
        for index in range(len(parts)) if order is None else order(held, context):
            if 0 <= index < len(parts):
                parts[index](layout, context, data, held)

    return accumulated(map(realized, items)).map(lambda parts: parts[0] if order is None and len(parts) == 1 else partial(every, parts))


def host_draw(draw: Draw[BpyStruct], identity: Identity, /) -> Callable[[bpy.types.Panel | bpy.types.Menu | bpy.types.Header, bpy.types.Context], None]:
    """Returns the draw method of a registered class, drawing over the context."""

    def method(owner: bpy.types.Panel | bpy.types.Menu | bpy.types.Header, context: bpy.types.Context) -> None:
        if (layout := owner.layout) is not None:
            draw(layout, context, context, identity)

    return method


def _continued(layout: bpy.types.UILayout, /) -> bpy.types.UILayout:
    return layout.row() if layout.direction == "HORIZONTAL" else layout.column()


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Content", "Layout", "LayoutItem", "separator"]

"""Menu and header classes an extension registers or appends to stock ones with `SEARCH_ON_KEY_PRESS` support."""

from collections.abc import Callable, Generator, Iterable
from contextlib import contextmanager, ExitStack
from functools import partial
from itertools import dropwhile
import operator
from typing import TYPE_CHECKING

from bl_ui import UI_MT_button_context_menu, UI_MT_list_item_context_menu
import bpy
from expression import NOTHING, Ok, Option, option, Some
from expression.collections import seq
import msgspec

from rasm.records.faults import accumulated, combined, Outcome
from rasm.records.fields import label

from ...commands.native import Operation, operator_type
from ...commands.operators import Command
from ...commands.placements import idname, Placement, PopupKind, PopupTarget
from ...data.lifecycle.acquisitions import Classes, hook_draw, Tier
from ...data.lifecycle.identity import Identity, Key
from ...data.lifecycle.registration import acquired_rows, Acquisitions
from ...data.rna.conditions import Condition, polled, satisfied
from ...data.rna.descriptors import Scalar
from ...data.rna.paths import rna_definition, Struct, subclass
from ...data.rna.snapshots import Snapshot
from ..layout.members import Member
from ..layout.presets import Captured, Listing
from ..layout.rows import Layout, layout_method, Opens, operator_context, OperatorButton, Property, realized, RowContent, RowDraw
from ..layout.stores import Store
from ..resources.icons import Icon
from .panels import Panel

if TYPE_CHECKING:
    import _bpy_types
    from bpy.stub_internal import rna_enums

    type StockLayout = bpy.types.Panel | bpy.types.Menu | bpy.types.Header | _bpy_types.Panel | _bpy_types.Menu | _bpy_types.Header

# --- [TYPES] ----------------------------------------------------------------------------


# --- [MODELS] ---------------------------------------------------------------------------


class Dropdown(msgspec.Struct, frozen=True, kw_only=True):
    """Entries in declaration order, or in the order `order` reads from context, with optional `SEARCH_ON_KEY_PRESS`."""

    entries: tuple[RowContent, ...]
    order: Option[Callable[[bpy.types.Context], Iterable[int]]] = NOTHING
    search: bool = False


class Submenus(msgspec.Struct, frozen=True, kw_only=True):
    """Entries grouped by first appearance of each key, with `SEARCH_ON_KEY_PRESS` when enabled and a flat menu for a single group."""

    entries: tuple[tuple[Key, RowContent], ...]
    search: bool = False


class Pie(msgspec.Struct, frozen=True, kw_only=True):
    """Pie slots in radial fill order, an empty slot kept free before a filled one."""

    west: Option[RowContent] = NOTHING
    east: Option[RowContent] = NOTHING
    south: Option[RowContent] = NOTHING
    north: Option[RowContent] = NOTHING
    north_west: Option[RowContent] = NOTHING
    north_east: Option[RowContent] = NOTHING
    south_west: Option[RowContent] = NOTHING
    south_east: Option[RowContent] = NOTHING


class Menu(msgspec.Struct, frozen=True, kw_only=True):
    """Extension menu with poll condition, acronym-preserving title, and `SEARCH_ON_KEY_PRESS` support."""

    # --- [STATE]

    key: Key
    description: str
    body: Dropdown | Submenus | Pie
    title: Option[str] = NOTHING
    condition: Option[Condition] = NOTHING

    # --- [PLACEMENT]

    @property
    def target(self) -> PopupTarget:
        """Native identifier shared by the menu, its opener, and its keymap placement."""
        return PopupTarget(self.key, PopupKind.PIE if isinstance(self.body, Pie) else PopupKind.MENU)

    @property
    def popup(self) -> Placement:
        """Open the dropdown or pie from a keymap or operator button."""
        return Placement(self.target)

    def opener(self, *, icon: Option[Icon] = NOTHING, **keywords: Scalar) -> Opens | OperatorButton:
        """Draw a native submenu or a button that invokes the pie at the pointer."""
        match self.body:
            case Pie():
                return OperatorButton(target=self.popup, icon=icon, keywords=keywords)
            case _:
                return Opens(target=self.target, icon=icon, keywords=keywords)

    # --- [REGISTRATION]

    def acquisitions(self, identity: Identity) -> Acquisitions:
        """Returns submenus, row acquisitions, then the menu class built when the interface tier opens."""
        match self.body:
            case Dropdown(entries=rows, order=order, search=search):
                submenus: tuple[Menu, ...] = ()
                drawing = order.map(lambda read: partial(ordered_draws, identity, rows, read)).default_value(partial(realized, rows, identity))
            case Submenus(entries=entries, search=search):
                groups: dict[Key, list[RowContent]] = {}
                seq.iter(lambda entry: groups.setdefault(entry[0], []).append(entry[1]))(entries)
                submenus = tuple(
                    Menu(
                        key=f"{self.key}_{group}",
                        title=Some(group_title := label(group)),
                        description=f"{group_title}: {self.description}",
                        body=Dropdown(entries=tuple(members)),
                        condition=self.condition,
                    )
                    for group, members in groups.items()
                    if len(groups) > 1
                )
                rows = tuple(group.opener() for group in submenus) if submenus else tuple(row for _, row in entries)
                drawing = partial(realized, rows, identity)
            case Pie():
                slots, search, submenus = msgspec.structs.astuple(self.body), False, ()
                rows = tuple(row for slot in slots for row in slot.to_list())
                drawing = partial(radial_drawing, identity, slots)
        title = self.title.default_with(lambda: label(self.key))
        return (*submenus, *acquired_rows(rows), (Tier.INTERFACE, Classes(build=partial(build_menu, identity, self.key, title, self.description, drawing, search=search, condition=self.condition))))


class PresetMenu[T: msgspec.Struct = Snapshot](msgspec.Struct, frozen=True, kw_only=True):
    """Searchable preset listing with trailing rows."""

    source: Store | Listing[T] | Captured
    entries: tuple[RowContent, ...] = ()

    def acquisitions(self, identity: Identity) -> Acquisitions | Outcome[Acquisitions]:
        """Returns source acquisitions, then the preset menu, none while a store holds no presets."""
        match self.source:
            case Store() as store:
                return (
                    store,
                    *acquired_rows(self.entries),
                    (Tier.INTERFACE, Classes(build=lambda: store.listing(identity).bind(lambda found: found.map(partial(build_preset_menu, identity, self.entries)).default_value(Ok(()))))),
                )
            case Listing() as listing:
                return listed_menu(identity, self.entries, listing)
            case Captured() as captured:
                return captured.listing().map(partial(listed_menu, identity, self.entries))


# --- [HEADERS]


class Header(msgspec.Struct, frozen=True, kw_only=True):
    """Extension header drawn after an editor region's stock headers while its condition holds."""

    key: Key
    space: "rna_enums.SpaceTypeItems"
    rows: tuple[RowContent, ...]
    menus: "Option[type[bpy.types.Menu | _bpy_types.Menu] | Menu]" = NOTHING
    region: "rna_enums.RegionTypeItems" = "HEADER"
    condition: Option[Condition] = NOTHING

    def acquisitions(self, identity: Identity) -> Acquisitions:
        """Returns the editor menus, row acquisitions, then the header class built when the interface tier opens."""

        def built() -> Outcome[tuple[type, ...]]:
            name = identity.name(bpy.types.Header, self.key)
            members = {"bl_idname": name, "bl_space_type": self.space, "bl_region_type": self.region}

            def menu_class(menu: "type[bpy.types.Menu | _bpy_types.Menu] | Menu") -> "Outcome[type[bpy.types.Menu | _bpy_types.Menu]]":
                return subclass(bpy.types.Menu, identity.name(bpy.types.Menu, menu.key)) if isinstance(menu, Menu) else Ok(menu)

            def classed(menu: "Option[type[bpy.types.Menu | _bpy_types.Menu]]") -> Outcome[tuple[type, ...]]:
                def collapsed(layout: bpy.types.UILayout, _holder: Struct, context: bpy.types.Context) -> None:
                    seq.iter(lambda held: held.draw_collapsible(context, layout))(menu.to_list())

                rows = (collapsed, *self.rows) if menu.is_some() else self.rows
                return Layout(rows=rows, visible=self.condition).drawn(identity).map(lambda draw: (type(name, (bpy.types.Header,), {**members, "draw": layout_method(draw)}),))

            return self.menus.map(lambda menu: menu_class(menu).map(Some)).default_value(Ok(NOTHING)).bind(classed)

        return (*acquired_rows((*self.menus.to_list(), *self.rows)), (Tier.INTERFACE, Classes(build=built)))


# --- [EXTENSIONS]


class ContextMenu(msgspec.Struct, frozen=True, kw_only=True):
    """Button or list row context menu showing content only over the hovered button a struct type, a bound member, or an operator names."""

    menu: type[UI_MT_button_context_menu | UI_MT_list_item_context_menu]
    hovered: type[Struct] | Member | Command | Operation | Condition

    def pointing(self, identity: Identity) -> Outcome[Callable[[bpy.types.Context], bool]]:
        """Resolves the hovered button test once."""
        match self.hovered:
            case Condition() as requirement:
                return Ok(requirement.holds)
            case Member() as member:
                return member.realized(identity).map(lambda held: partial(hovered_member, "button_prop", partial(operator.eq, held.descriptor.prop)))
            case type() as kind:
                return Ok(partial(hovered_member, "button_pointer", lambda pointer: isinstance(pointer, kind)))
            case command:
                return operator_type(idname(identity, command)).map(lambda kind: partial(hovered_member, "button_operator", lambda held: rna_definition(held) == kind))


class Append(msgspec.Struct, frozen=True, kw_only=True):
    """Rows prepended or appended to a stock or extension panel, menu, or header."""

    target: "type[StockLayout] | Menu | Header | Panel | ContextMenu"
    rows: tuple[RowContent, ...]
    prepend: bool = False
    condition: Option[Condition] = NOTHING

    def acquisitions(self, identity: Identity) -> Acquisitions:
        """Returns what the content holds, then the draw function held on the target for the scope."""
        return (*acquired_rows((self.target, *self.rows)), (Tier.APPENDS, extended(self, identity)))


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [CLASSES]


def build_menu(
    identity: Identity, key: Key, title: str, description: str, drawing: Callable[[], Outcome[RowDraw]], *, search: bool, condition: Option[Condition] = NOTHING
) -> Outcome[tuple[type, ...]]:
    """Builds the menu class with `SEARCH_ON_KEY_PRESS` when `search` is enabled."""
    name = identity.name(bpy.types.Menu, key)
    entry = OperatorButton(target=Placement(bpy.ops.wm.search_single_menu, {"menu_idname": name}), keywords={"text": "Search..."}, icon=Some("VIEWZOOM"))
    heading = realized((entry,), identity).map(Some) if search else Ok(NOTHING)
    members = {"bl_idname": name, "bl_label": title, "bl_description": description, "bl_owner_id": identity.package, "bl_options": {"SEARCH_ON_KEY_PRESS"} if search else set(), **polled(condition)}
    return combined(lambda heading, drawn: (type(name, (bpy.types.Menu,), {**members, "draw": layout_method(partial(headed_draw, heading, drawn))}),), heading, drawing())


def build_preset_menu[S: msgspec.Struct](identity: Identity, entries: tuple[RowContent, ...], listing: Listing[S]) -> Outcome[tuple[type, ...]]:
    """Builds the searchable preset menu titled after the listing's preset."""
    name = label(listing.preset.key)
    owned = (listing, *entries)
    return build_menu(identity, listing.key, f"{name} Presets", f"Apply, add, or import {name.lower()} presets", partial(realized, owned, identity), search=True)


def listed_menu[S: msgspec.Struct](identity: Identity, entries: tuple[RowContent, ...], listing: Listing[S]) -> Acquisitions:
    """Returns the listing and trailing rows, then the preset menu over them."""
    return (*acquired_rows((listing, *entries)), (Tier.INTERFACE, Classes(build=partial(build_preset_menu, identity, entries, listing))))


@contextmanager
def extended(append: Append, identity: Identity) -> Generator[Outcome[None]]:
    """Adds the draw function to the target for the scope once the content and hovered test realize."""
    target: Outcome[type[StockLayout]]
    pointed: Outcome[Option[Callable[[bpy.types.Context], bool]]]
    match append.target:
        case ContextMenu(menu=stock) as context_menu:
            target, pointed = Ok(stock), context_menu.pointing(identity).map(Some)
        case Menu(key=key):
            target, pointed = subclass(bpy.types.Menu, identity.name(bpy.types.Menu, key)), Ok(NOTHING)
        case Header(key=key):
            target, pointed = subclass(bpy.types.Header, identity.name(bpy.types.Header, key)), Ok(NOTHING)
        case Panel(section=section):
            target, pointed = subclass(bpy.types.Panel, identity.name(bpy.types.Panel, section.key)), Ok(NOTHING)
        case stock:
            target, pointed = Ok(stock), Ok(NOTHING)
    with ExitStack() as stack:

        def installed(kind: "type[StockLayout]", draw: RowDraw, test: Option[Callable[[bpy.types.Context], bool]]) -> None:
            stack.callback(hook_draw(kind, partial(shown_append, append, draw, test), prepend=append.prepend))

        yield combined(installed, target, realized(append.rows, identity), pointed)


# --- [DRAWING]


def ordered_draws(identity: Identity, rows: tuple[RowContent, ...], order: Callable[[bpy.types.Context], Iterable[int]]) -> Outcome[RowDraw]:
    """Realize each entry once for the order supplied at draw time."""
    return accumulated(realized((row,), identity) for row in rows).map(lambda draws: partial(picked_draws, draws, order))


def picked_draws(draws: tuple[RowDraw, ...], order: Callable[[bpy.types.Context], Iterable[int]], layout: bpy.types.UILayout, holder: Struct, context: bpy.types.Context) -> None:
    """Draws the entries the order names, skipping an index past them."""
    seq.iter(lambda draw: draw(layout, holder, context))(draws[index] for index in order(context) if 0 <= index < len(draws))


def headed_draw(heading: Option[RowDraw], draw: RowDraw, layout: bpy.types.UILayout, holder: Struct, context: bpy.types.Context) -> None:
    """Leads with the search entry under `EXEC_REGION_WIN`, then runs entries under `INVOKE_REGION_WIN` so nested searchable submenus never duplicate Search."""
    match heading:
        case Some(entry):
            match layout.operator_context:
                case "EXEC_REGION_WIN":
                    entry(layout, holder, context)
                    layout.separator()
                case _:
                    pass
            with operator_context(layout, "INVOKE_REGION_WIN"):
                draw(layout, holder, context)
        case _:
            draw(layout, holder, context)


def radial_drawing(identity: Identity, slots: tuple[Option[RowContent], ...]) -> Outcome[RowDraw]:
    """Keep explicit gaps and group composite rows into one native radial slot."""

    def slot(row: RowContent) -> Outcome[RowDraw]:
        content = row if isinstance(row, OperatorButton | Opens | Property) else Layout(rows=(row,), container=Some(lambda layout: layout.column()))
        return realized((content,), identity)

    filled = reversed(tuple(dropwhile(option.is_none, reversed(slots))))
    return accumulated(each.map(lambda row: slot(row).map(Some)).default_with(lambda: Ok(NOTHING)) for each in filled).map(lambda draws: partial(radial_draw, draws))


def radial_draw(draws: tuple[Option[RowDraw], ...], layout: bpy.types.UILayout, holder: Struct, context: bpy.types.Context) -> None:
    """Draws each slot into the pie, a separator keeping an empty slot free."""
    pie = layout.menu_pie()
    seq.iter(lambda drawn: drawn.map(lambda slot: slot(pie, holder, context)).default_with(pie.separator))(draws)


def shown_append(append: Append, draw: RowDraw, pointed: Option[Callable[[bpy.types.Context], bool]], extended: object, context: bpy.types.Context) -> None:
    """Draws the content while the condition holds and a context menu's hovered button passes its test."""
    match extended:
        case bpy.types.Panel(layout=layout) | bpy.types.Menu(layout=layout) | bpy.types.Header(layout=layout):
            pass
        case _:
            return
    match extended, layout, append.prepend:
        case _, None, _:
            return
        case _, _, _ if not (pointed.map(lambda test: test(context)).default_value(value=True) and satisfied(append.condition, context)):
            return
        case bpy.types.Menu(), layout, False:
            layout.separator()
            draw(layout, context, context)
        case bpy.types.Menu(), layout, True:
            draw(layout, context, context)
            layout.separator()
        case _, layout, _:
            draw(layout, context, context)


def hovered_member(member: str, test: Callable[[Struct], bool], context: bpy.types.Context) -> bool:
    """Whether the context member a button context menu publishes passes the test."""
    return option.of_optional(getattr(context, member, None)).filter(test).is_some()


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Append", "ContextMenu", "Dropdown", "Header", "Menu", "Pie", "PresetMenu", "Submenus"]

"""Menu and header classes an extension registers or appends to stock ones with `SEARCH_ON_KEY_PRESS` support."""

from collections.abc import Callable, Generator, Iterable
from contextlib import contextmanager, ExitStack
from functools import partial
from itertools import dropwhile
import operator
from typing import Protocol, TYPE_CHECKING

from bl_ui import UI_MT_button_context_menu, UI_MT_list_item_context_menu
import bpy
from expression import NOTHING, Ok, Option, option, Some
from expression.collections import seq
from expression.extra.result import catch
import msgspec

from rasm.records import accumulated, combined, Fault, label, Outcome, Reason

from ...commands.operators import Command, idname, Operation, Placement, PopupKind, PopupTarget
from ...data.lifecycle.identity import Identity, Key
from ...data.lifecycle.registration import acquired_rows, Acquisitions, Classes, Tier
from ...data.rna.conditions import Condition, polled, satisfied
from ...data.rna.paths import rna_definition, Struct, subclass
from ...data.rna.snapshots import Snapshot
from ..layout.members import Member
from ..layout.rows import ConditionalRow, Layout, layout_method, LayoutOwner, Opens, operator_context, OperatorButton, Property, realized, RowContent, RowDraw
from ..layout.values import Captured, Listing, Store

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------


class ExtendableLayout(Protocol):
    """Stock or extension panel, menu, or header class supporting `append`, `prepend`, and `remove` without private `_bpy_types`."""

    bl_rna: bpy.types.Struct

    @classmethod
    def append(cls, draw_func: Callable[..., None]) -> None:
        """Appends a draw callback after the layout's native draw."""
        ...

    @classmethod
    def prepend(cls, draw_func: Callable[..., None]) -> None:
        """Prepends a draw callback before the layout's native draw."""
        ...

    @classmethod
    def remove(cls, draw_func: Callable[..., None]) -> None:
        """Removes a previously registered draw callback."""
        ...


type Slot = OperatorButton | Opens | Property | RowDraw

# --- [MODELS] ---------------------------------------------------------------------------

# --- [MENUS]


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

    west: Option[Slot] = NOTHING
    east: Option[Slot] = NOTHING
    south: Option[Slot] = NOTHING
    north: Option[Slot] = NOTHING
    north_west: Option[Slot] = NOTHING
    north_east: Option[Slot] = NOTHING
    south_west: Option[Slot] = NOTHING
    south_east: Option[Slot] = NOTHING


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
    def popup(self) -> Placement:
        """Placement buttons and keymaps open the menu through, as a pie for a pie body."""
        return Placement(PopupTarget(self.key, PopupKind.PIE if isinstance(self.body, Pie) else PopupKind.MENU))

    # --- [REGISTRATION]

    def acquisitions(self, identity: Identity) -> Acquisitions:
        """Returns submenus, row acquisitions, then the menu class built when the interface tier opens."""
        match self.body:
            case Dropdown(entries=rows, order=order, search=search):
                submenus: tuple[Menu, ...] = ()
                drawing = partial(ordered_draws, identity, rows, order)
            case Submenus(entries=entries, search=search) if len(dict.fromkeys(group for group, _ in entries)) < 2:
                return msgspec.structs.replace(self, body=Dropdown(entries=tuple(row for _, row in entries), search=search)).acquisitions(identity)
            case Submenus(entries=entries, search=search):
                submenus = tuple(
                    Menu(
                        key=f"{self.key}_{group}",
                        title=Some(group_title := label(group)),
                        description=f"{group_title}: {self.description}",
                        body=Dropdown(entries=tuple(row for held, row in entries if held == group)),
                        condition=self.condition,
                    )
                    for group in dict.fromkeys(held for held, _ in entries)
                )
                rows = tuple(Opens(target=PopupTarget(group.key, PopupKind.MENU)) for group in submenus)
                drawing = partial(realized, rows, identity)
            case Pie():
                slots, search, submenus = msgspec.structs.astuple(self.body), False, ()
                rows = tuple(row for slot in slots for row in slot.to_list())
                drawing = partial(radial_drawing, identity, slots)
        title = self.title.default_with(lambda: label(self.key))
        return (*submenus, *acquired_rows(rows), (Tier.INTERFACE, Classes(build=partial(build_menu, identity, self.key, title, self.description, drawing, search=search, condition=self.condition))))


class PresetMenu[T: msgspec.Struct = Snapshot](msgspec.Struct, frozen=True, kw_only=True):
    """Searchable preset listing with trailing rows."""

    source: Store[bpy.types.PropertyGroup] | Listing[T] | Captured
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
    menus: Option[Menu] = NOTHING
    region: "rna_enums.RegionTypeItems" = "HEADER"
    condition: Option[Condition] = NOTHING

    def acquisitions(self, identity: Identity) -> Acquisitions:
        """Returns the editor menus, row acquisitions, then the header class built when the interface tier opens."""
        menus = self.menus.map(lambda menu: partial(collapsed_menu, identity, identity.name(bpy.types.Menu, menu.key)))
        layout = Layout(rows=(*menus.to_list(), *self.rows), visible=self.condition)

        def built() -> Outcome[tuple[type, ...]]:
            name = identity.name(bpy.types.Header, self.key)
            members = {"bl_idname": name, "bl_space_type": self.space, "bl_region_type": self.region}
            return layout.drawn(identity).map(lambda draw: (type(name, (bpy.types.Header,), {**members, "draw": layout_method(draw)}),))

        return (*self.menus.to_list(), *acquired_rows(self.rows), (Tier.INTERFACE, Classes(build=built)))


# --- [EXTENSIONS]


class ContextMenu(msgspec.Struct, frozen=True, kw_only=True):
    """Button or list row context menu showing content only over the hovered button a struct type, a bound member, or an operator names."""

    menu: type[UI_MT_button_context_menu | UI_MT_list_item_context_menu]
    hovered: type[Struct] | Member | Command | Operation

    def pointing(self, identity: Identity) -> Outcome[Callable[[bpy.types.Context], bool]]:
        """Resolves the hovered button test once."""
        match self.hovered:
            case Member() as member:
                return member.realized(identity).map(lambda held: partial(hovered_member, "button_prop", partial(operator.eq, held.descriptor.prop)))
            case type() as kind:
                return Ok(partial(hovered_member, "button_pointer", lambda pointer: isinstance(pointer, kind)))
            case command:
                dotted = idname(identity, command)

                def operation() -> bpy.types.Struct:
                    module, _, name = dotted.partition(".")
                    definition: bpy.types.Struct = getattr(getattr(bpy.ops, module), name).get_rna_type()
                    return definition

                return (
                    catch(operation, exception=KeyError)()
                    .map_error(partial(Fault.of, Reason.ABSENT, "bpy.ops", member=dotted))
                    .map(lambda kind: partial(hovered_member, "button_operator", lambda held: rna_definition(held) == kind))
                )


class Append(msgspec.Struct, frozen=True, kw_only=True):
    """Layout content drawn after (or before with `prepend`) a stock panel, menu, header, or context menu."""

    target: type[ExtendableLayout] | ContextMenu
    rows: tuple[RowContent, ...]
    prepend: bool = False
    condition: Option[Condition] = NOTHING

    def acquisitions(self, identity: Identity) -> Acquisitions:
        """Returns what the content holds, then the draw function held on the target for the scope."""
        return (*acquired_rows(self.rows), (Tier.APPENDS, extended(self, identity)))


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [CLASSES]


def build_menu(
    identity: Identity, key: Key, title: str, description: str, drawing: Callable[[], Outcome[RowDraw]], *, search: bool, condition: Option[Condition] = NOTHING
) -> Outcome[tuple[type, ...]]:
    """Builds the menu class with `SEARCH_ON_KEY_PRESS` when `search` is enabled."""
    name = identity.name(bpy.types.Menu, key)
    entry = OperatorButton(target=Placement(bpy.ops.wm.search_single_menu, {"menu_idname": name}), keywords={"text": "Search..."}, icon=Some("VIEWZOOM"))
    heading = realized((entry,), identity).map(Some) if search else Ok(NOTHING)
    members = {"bl_idname": name, "bl_label": title, "bl_description": description, "bl_options": {"SEARCH_ON_KEY_PRESS"} if search else set(), **polled(condition)}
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
    target = append.target.menu if isinstance(append.target, ContextMenu) else append.target
    pointed: Outcome[Option[Callable[[bpy.types.Context], bool]]] = append.target.pointing(identity).map(Some) if isinstance(append.target, ContextMenu) else Ok(NOTHING)
    drawn = pointed.bind(lambda test: realized(append.rows, identity).map(lambda draw: partial(shown_append, append, draw, test)))
    with ExitStack() as stack:

        def installed(draw: Callable[[LayoutOwner, bpy.types.Context], None]) -> None:
            (target.prepend if append.prepend else target.append)(draw)  # ty: ignore[invalid-argument-type]
            stack.callback(target.remove, draw)  # ty: ignore[invalid-argument-type]

        yield drawn.map(installed)


# --- [DRAWING]


def ordered_draws(identity: Identity, rows: tuple[RowContent, ...], order: Option[Callable[[bpy.types.Context], Iterable[int]]]) -> Outcome[RowDraw]:
    """Realizes each entry into a draw picked by the context's order, declaration order while none is stated."""
    return accumulated(realized((row,), identity) for row in rows).map(lambda draws: partial(picked_draws, draws, order))


def picked_draws(draws: tuple[RowDraw, ...], order: Option[Callable[[bpy.types.Context], Iterable[int]]], layout: bpy.types.UILayout, holder: Struct, context: bpy.types.Context) -> None:
    """Draws the entries the order names, skipping an index past them."""
    available = range(len(draws))
    chosen = order.map(lambda read: read(context)).default_value(available)
    seq.iter(lambda draw: draw(layout, holder, context))(draws[index] for index in chosen if 0 <= index < len(draws))


def headed_draw(heading: Option[RowDraw], draw: RowDraw, layout: bpy.types.UILayout, holder: Struct, context: bpy.types.Context) -> None:
    """Leads with the search entry under `EXEC_REGION_WIN`, then runs entries under `INVOKE_REGION_WIN` so nested searchable submenus never duplicate Search."""
    match heading:
        case Some(entry):
            if layout.operator_context == "EXEC_REGION_WIN":
                entry(layout, holder, context)
                layout.separator()
            with operator_context(layout, "INVOKE_REGION_WIN"):
                draw(layout, holder, context)
        case _:
            draw(layout, holder, context)


def collapsed_menu(identity: Identity, menu: str, layout: bpy.types.UILayout, _holder: Struct, context: bpy.types.Context) -> None:
    """Draws the host's collapsible header menu."""
    identity.telemetry.faulted(subclass(bpy.types.Menu, menu).map(lambda kind: kind.draw_collapsible(context, layout)))


def radial_drawing(identity: Identity, slots: tuple[Option[Slot], ...]) -> Outcome[RowDraw]:
    """Realizes slots up to the last filled one into the pie draw, a plain draw taking one column slot."""

    def slot(row: Slot) -> Outcome[RowDraw]:
        return realized((row if isinstance(row, ConditionalRow) else Layout(rows=(row,), container=Some(bpy.types.UILayout.column)),), identity)

    filled = reversed(tuple(dropwhile(option.is_none, reversed(slots))))
    return accumulated(each.map(lambda row: slot(row).map(Some)).default_with(lambda: Ok(NOTHING)) for each in filled).map(lambda draws: partial(radial_draw, draws))


def radial_draw(draws: tuple[Option[RowDraw], ...], layout: bpy.types.UILayout, holder: Struct, context: bpy.types.Context) -> None:
    """Draws each slot into the pie, a separator keeping an empty slot free."""
    pie = layout.menu_pie()
    seq.iter(lambda drawn: drawn.map(lambda slot: slot(pie, holder, context)).default_with(pie.separator))(draws)


def shown_append(append: Append, draw: RowDraw, pointed: Option[Callable[[bpy.types.Context], bool]], extended: LayoutOwner, context: bpy.types.Context) -> None:
    """Draws the content while the condition holds and a context menu's hovered button passes its test."""
    match extended, extended.layout, append.prepend:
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

__all__ = ["Append", "ContextMenu", "Dropdown", "ExtendableLayout", "Header", "Menu", "Pie", "PresetMenu", "Submenus"]

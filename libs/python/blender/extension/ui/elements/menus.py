"""Native menus, pies, editor headers, and scoped contributions to their layout."""

from collections import defaultdict
from collections.abc import Callable, Generator, Iterable
from contextlib import contextmanager, ExitStack
from functools import partial
from itertools import dropwhile
from typing import TYPE_CHECKING

from bl_ui import UI_MT_button_context_menu, UI_MT_list_item_context_menu
import bpy
from expression import NOTHING, Ok, Option, Some
from expression.collections import seq
import msgspec

from rasm.records.faults import accumulated, combined, Outcome
from rasm.records.fields import label

from ...commands.native import Operation, operator_type
from ...commands.operators import Command
from ...commands.placements import idname, Placement, PopupKind, PopupTarget
from ...data.lifecycle.acquisitions import Classes, hook_draw, Tier
from ...data.lifecycle.identity import Identity, Key
from ...data.lifecycle.registration import acquired_rows, Acquisitions, Declaration
from ...data.rna.conditions import Condition, polled, satisfied
from ...data.rna.descriptors import Scalar
from ...data.rna.paths import rna_definition, Struct, subclass
from ...data.rna.snapshots import Snapshot
from ..layout.members import Member
from ..layout.presets import Captured, Listing
from ..layout.rows import Layout, layout_method, native_row, Opens, operator_button, operator_context, OperatorButton, realized, RowContent, RowDraw
from ..layout.stores import Store
from ..resources.icons import Icon
from .panels import Panel, PanelCopy

if TYPE_CHECKING:
    import _bpy_types
    from bpy.stub_internal import rna_enums

    type StockLayout = bpy.types.Panel | bpy.types.Menu | bpy.types.Header | _bpy_types.Panel | _bpy_types.Menu | _bpy_types.Header

# --- [MODELS] ---------------------------------------------------------------------------


class Dropdown(msgspec.Struct, frozen=True, kw_only=True):
    """Menu rows and their optional draw-time order and keyboard search."""

    entries: tuple[RowContent, ...]
    order: Option[Callable[[bpy.types.Context], Iterable[int]]] = NOTHING
    search: bool = False


class Submenus(msgspec.Struct, frozen=True, kw_only=True):
    """Menu rows grouped in first-appearance order. A single group draws inline."""

    entries: tuple[tuple[Key, RowContent], ...]
    search: bool = False


class Pie(msgspec.Struct, frozen=True, kw_only=True):
    """Directional slots in Blender's fill order. Unoccupied directions stay empty."""

    west: Option[RowContent] = NOTHING
    east: Option[RowContent] = NOTHING
    south: Option[RowContent] = NOTHING
    north: Option[RowContent] = NOTHING
    north_west: Option[RowContent] = NOTHING
    north_east: Option[RowContent] = NOTHING
    south_west: Option[RowContent] = NOTHING
    south_east: Option[RowContent] = NOTHING


class Menu(msgspec.Struct, frozen=True, kw_only=True):
    """Registered dropdown, grouped menu, or radial menu."""

    key: Key
    description: str
    body: Dropdown | Submenus | Pie
    title: Option[str] = NOTHING
    condition: Option[Condition] = NOTHING

    @property
    def target(self) -> PopupTarget:
        """Native identity for this dropdown or pie."""
        return PopupTarget(self.key, PopupKind.PIE if isinstance(self.body, Pie) else PopupKind.MENU)

    @property
    def popup(self) -> Placement:
        """Open the menu at the pointer from a shortcut or operator control."""
        return Placement(self.target)

    def opener(self, *, icon: Option[Icon] = NOTHING, **keywords: Scalar) -> Opens | OperatorButton:
        """Draw a submenu or invoke a pie through its native operator."""
        target = self.target
        return Opens(target=target, icon=icon, keywords=keywords) if target.kind.button.is_some() else OperatorButton(target=Placement(target), icon=icon, keywords=keywords)

    def acquisitions(self, identity: Identity) -> Acquisitions:
        """Acquire nested menus and rows before registering the menu."""
        rows: tuple[RowContent, ...]
        drawing: Callable[[], Outcome[RowDraw]]
        submenus: tuple[Menu, ...] = ()
        search = not isinstance(self.body, Pie) and self.body.search
        match self.body:
            case Submenus(entries=entries):
                groups: defaultdict[Key, list[RowContent]] = defaultdict(list)
                for group, row in entries:
                    groups[group].append(row)
                submenus = (
                    tuple(
                        Menu(key=f"{self.key}_{group}", description=f"{group_title}: {self.description}", body=Dropdown(entries=tuple(group_rows)), title=Some(group_title), condition=self.condition)
                        for group, group_rows in groups.items()
                        for group_title in (label(group),)
                    )
                    if len(groups) > 1
                    else ()
                )
                rows = tuple(menu.opener() for menu in submenus) or tuple(row for _, row in entries)
                drawing = partial(realized, rows, identity)
            case Dropdown(entries=rows, order=Some(order)):
                drawing = lambda: accumulated(realized((row,), identity) for row in rows).map(
                    lambda draws: lambda layout, holder, context: seq.iter(lambda index: draws[index](layout, holder, context))(index for index in order(context) if 0 <= index < len(draws))
                )
            case Dropdown(entries=rows):
                drawing = partial(realized, rows, identity)
            case Pie():
                slots = tuple(reversed(tuple(dropwhile(lambda slot: slot.is_none(), reversed(msgspec.structs.astuple(self.body))))))
                rows = tuple(row for slot in slots for row in slot.to_list())
                drawing = lambda: realized((_pie_slot(slot) for slot in slots), identity).map(lambda draw: lambda layout, holder, context: draw(layout.menu_pie(), holder, context))
        return (*submenus, *acquired_rows(rows), (Tier.INTERFACE, Classes(build=lambda: drawing().map(partial(self._classed, identity, search=search)))))

    def _classed(self, identity: Identity, draw: RowDraw, *, search: bool) -> tuple[type, ...]:
        name = idname(identity, self.target)
        search_menu = Placement(bpy.ops.wm.search_single_menu, {"menu_idname": name})

        def searched(layout: bpy.types.UILayout, holder: Struct, context: bpy.types.Context) -> None:
            match layout.operator_context:
                case "EXEC_REGION_WIN":
                    identity.telemetry.faulted(operator_button(layout, identity, search_menu, {"text": "Search...", "icon": "VIEWZOOM"}))
                    layout.separator()
                case _:
                    pass
            with operator_context(layout, "INVOKE_REGION_WIN"):
                draw(layout, holder, context)

        return (
            type(
                name,
                (bpy.types.Menu,),
                {
                    "bl_idname": name,
                    "bl_label": self.title.default_with(lambda: label(self.key)),
                    "bl_description": self.description,
                    "bl_owner_id": identity.package,
                    "bl_options": {"SEARCH_ON_KEY_PRESS"} if search else set(),
                    **polled(self.condition),
                    "draw": layout_method(searched if search else draw),
                },
            ),
        )


class PresetMenu[T: msgspec.Struct = Snapshot](msgspec.Struct, frozen=True, kw_only=True):
    """Searchable preset listing with trailing rows."""

    source: Store | Listing[T] | Captured
    entries: tuple[RowContent, ...] = ()

    def acquisitions(self, identity: Identity) -> Outcome[Acquisitions]:
        """Build a searchable menu over the selected preset source."""

        def menu[S: msgspec.Struct](listing: Listing[S]) -> Menu:
            title = label(listing.preset.key)
            return Menu(key=listing.key, title=Some(f"{title} Presets"), description=f"Apply, add, or import {title.lower()} presets", body=Dropdown(entries=(listing, *self.entries), search=True))

        match self.source:
            case Store() as store:
                return store.listing(identity).map(lambda listing: (store, *map(menu, listing.to_list())))
            case Captured() as captured:
                return captured.listing().map(lambda listing: (menu(listing),))
            case Listing() as listing:
                return Ok((menu(listing),))

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Acquire a store before reading the listing it supplies."""
        return (self.source,) if isinstance(self.source, Store) else ()


class Header(msgspec.Struct, frozen=True, kw_only=True):
    """Editor header with collapsible menus and extension rows."""

    key: Key
    space: "rna_enums.SpaceTypeItems"
    rows: tuple[RowContent, ...]
    menus: "Option[type[bpy.types.Menu | _bpy_types.Menu] | Menu]" = NOTHING
    region: "rna_enums.RegionTypeItems" = "HEADER"
    condition: Option[Condition] = NOTHING

    def acquisitions(self, identity: Identity) -> Acquisitions:
        """Acquire header rows and any menu before binding the native header."""

        def built() -> Outcome[tuple[type, ...]]:
            name = identity.name(bpy.types.Header, self.key)
            menus = accumulated(subclass(bpy.types.Menu, idname(identity, menu.target)) if isinstance(menu, Menu) else Ok(menu) for menu in self.menus.to_list())

            def classed(draw: RowDraw, held: "tuple[type[bpy.types.Menu | _bpy_types.Menu], ...]") -> tuple[type, ...]:
                def shown(layout: bpy.types.UILayout, holder: Struct, context: bpy.types.Context) -> None:
                    if satisfied(self.condition, context):
                        seq.iter(lambda menu: menu.draw_collapsible(context, layout))(held)
                        draw(layout, holder, context)

                return (type(name, (bpy.types.Header,), {"bl_idname": name, "bl_space_type": self.space, "bl_region_type": self.region, "draw": layout_method(shown)}),)

            return combined(classed, realized(self.rows, identity), menus)

        return (*acquired_rows((*self.menus.to_list(), *self.rows)), (Tier.INTERFACE, Classes(build=built)))


class ContextMenu(msgspec.Struct, frozen=True, kw_only=True):
    """Native context menu scoped to a hovered property, operator, pointer type, or condition."""

    hovered: type[Struct] | Member | Command | Operation | Condition
    menu: type[UI_MT_button_context_menu | UI_MT_list_item_context_menu] = UI_MT_button_context_menu

    def pointing(self, identity: Identity) -> Outcome[Callable[[bpy.types.Context], bool]]:
        """Bind the hover test to the native property, operator, or pointer."""
        match self.hovered:
            case Condition() as requirement:
                return Ok(requirement.holds)
            case Member() as member:
                return member.realized(identity).map(lambda held: lambda context: getattr(context, "button_prop", None) == held.descriptor.prop)
            case type() as kind:
                return Ok(lambda context: isinstance(getattr(context, "button_pointer", None), kind))
            case command:
                return operator_type(idname(identity, command)).map(lambda kind: lambda context: (held := getattr(context, "button_operator", None)) is not None and rna_definition(held) == kind)


class Append(msgspec.Struct, frozen=True, kw_only=True):
    """Scoped rows on a stock or extension menu, header, panel, or panel copy."""

    target: "type[StockLayout] | Menu | Header | Panel | tuple[Panel, PanelCopy] | ContextMenu"
    rows: tuple[RowContent, ...]
    prepend: bool = False
    condition: Option[Condition] = NOTHING

    def acquisitions(self, identity: Identity) -> Acquisitions:
        """Acquire the target and content before attaching the draw callback."""
        kind: Callable[[], Outcome[type[StockLayout]]]
        dependencies: tuple[Declaration, ...]
        pointing: Callable[[], Outcome[Callable[[bpy.types.Context], bool]]] = lambda: Ok(lambda _: True)
        match self.target:
            case Panel() as panel:
                dependencies = (panel,)
                kind = partial(subclass, bpy.types.Panel, idname(identity, panel.target()))
            case Panel() as panel, PanelCopy() as copy:
                dependencies = (panel,)
                kind = partial(subclass, bpy.types.Panel, idname(identity, panel.target(copy)))
            case ContextMenu(menu=stock) as hovered:
                dependencies = acquired_rows((hovered.hovered,))
                pointing = partial(hovered.pointing, identity)
                kind = partial(Ok, stock)
            case Menu() as menu:
                dependencies = (menu,)
                kind = partial(subclass, bpy.types.Menu, idname(identity, menu.target))
            case Header(key=key) as header:
                dependencies = (header,)
                kind = partial(subclass, bpy.types.Header, identity.name(bpy.types.Header, key))
            case native:
                dependencies = acquired_rows((native,))
                kind = partial(Ok, native)
        return (*dependencies, *acquired_rows(self.rows), (Tier.APPENDS, self._extended(identity, kind, pointing)))

    @contextmanager
    def _extended(self, identity: Identity, target: "Callable[[], Outcome[type[StockLayout]]]", pointing: Callable[[], Outcome[Callable[[bpy.types.Context], bool]]]) -> Generator[Outcome[None]]:
        with ExitStack() as stack:

            def installed(kind: "type[StockLayout]", draw: RowDraw, test: Callable[[bpy.types.Context], bool]) -> None:
                menu = issubclass(kind, bpy.types.Menu)

                def shown(owner: "StockLayout", context: bpy.types.Context) -> None:
                    match owner:
                        case bpy.types.Panel(layout=layout) | bpy.types.Menu(layout=layout) | bpy.types.Header(layout=layout) if (
                            layout is not None and satisfied(self.condition, context) and test(context)
                        ):
                            if menu and not self.prepend:
                                layout.separator()
                            draw(layout, context, context)
                            if menu and self.prepend:
                                layout.separator()

                stack.callback(hook_draw(kind, shown, prepend=self.prepend))

            yield combined(installed, target(), realized(self.rows, identity), pointing())


# --- [OPERATIONS] -----------------------------------------------------------------------


def _pie_slot(slot: Option[RowContent]) -> RowContent:
    match slot:
        case Some(OperatorButton() | Opens() as row):
            return row
        case Some(row):
            return Layout(rows=(row,), container=Some(lambda layout: layout.column()))
        case _:
            return native_row(lambda layout: layout.separator())

"""Declare menus, pie menus and editor headers, and add items to Blender's own."""

from collections import defaultdict
from collections.abc import Callable, Generator, Iterable
from contextlib import contextmanager, ExitStack
from functools import partial
from typing import Self, TYPE_CHECKING

from bl_ui import UI_MT_button_context_menu, UI_MT_list_item_context_menu
import bpy
from expression import Ok, option
import msgspec

from rasm.addons.commands.operators import Command, Draw, polled
from rasm.addons.commands.placements import idname, Placement, PopupKind, PopupTarget
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.acquisitions import Classes, hook_draw, Tier
from rasm.addons.registration.declarations import acquired_rows, Acquisitions
from rasm.datablocks.operators import operator_type, OperatorFunction
from rasm.datablocks.rna.conditions import Condition
from rasm.datablocks.rna.structs import bpy_type, BpyStruct, rna_definition
from rasm.editors.interface.buttons import Button, operator_context
from rasm.editors.interface.data_paths import DataPath
from rasm.editors.interface.items import Content, drawing, host_draw, Keyed, Layout, separator
from rasm.editors.interface.panels import Panel
from rasm.records.faults import accumulated, combined, Outcome
from rasm.records.fields import Identifier
from rasm.records.names import label

if TYPE_CHECKING:
    import _bpy_types
    from bpy.stub_internal import rna_enums

    type StockMenu = type[bpy.types.Menu | _bpy_types.Menu]
    type StockLayout = type[bpy.types.Panel | bpy.types.Menu | bpy.types.Header | _bpy_types.Panel | _bpy_types.Menu | _bpy_types.Header]

# --- [TYPES] ----------------------------------------------------------------------------


class Pie(msgspec.Struct, frozen=True, kw_only=True):
    """Items around the pointer, in the order Blender fills directions."""

    west: Content | None = None
    east: Content | None = None
    south: Content | None = None
    north: Content | None = None
    north_west: Content | None = None
    north_east: Content | None = None
    south_west: Content | None = None
    south_east: Content | None = None

    @property
    def slots(self) -> tuple[Content, ...]:
        """One item per direction up to the last stated, a space where none is stated."""

        def slot(item: Content | None) -> Content:
            return separator() if item is None else item if isinstance(item, Button) else Layout.column(item)

        stated = msgspec.structs.astuple(self)
        return tuple(map(slot, stated[: next((end for end in range(len(stated), 0, -1) if stated[end - 1] is not None), 0)]))


class Menu(Keyed, frozen=True, kw_only=True):
    """Menu of items, or a pie menu of the items around the pointer.

    `order` picks and arranges items by index each time the menu opens. `search` finds an item by typing.
    """

    description: str
    items: tuple[Content, ...] | Pie
    title: str | None = None
    condition: Condition | None = None
    order: Callable[[Identity, bpy.types.Context], Iterable[int]] | None = None
    search: bool = False

    @classmethod
    def grouped(
        cls, entries: Iterable[tuple[Identifier, Content]], /, *, key: Identifier, description: str, title: str | None = None, condition: Condition | None = None, search: bool = False
    ) -> Self:
        """Returns a menu with a submenu per group in the order groups appear, or the items themselves where one group holds all."""
        groups: defaultdict[Identifier, list[Content]] = defaultdict(list)
        for group, item in entries:
            groups[group].append(item)
        submenus = tuple(cls(key=f"{key}_{group}", title=label(group), description=f"{label(group)}: {description}", items=tuple(items), condition=condition) for group, items in groups.items())
        flat = submenus[0].items if len(submenus) == 1 else tuple(map(Button, submenus))
        return cls(key=key, title=title, description=description, items=flat, condition=condition, search=search)

    @property
    def target(self) -> PopupTarget:
        """Menu as buttons and shortcuts open it."""
        return PopupTarget(self.key, PopupKind.PIE if isinstance(self.items, Pie) else PopupKind.MENU)

    @property
    def popup(self) -> Placement:
        """Opens the menu at the pointer from a shortcut."""
        return Placement(self.target)

    @property
    def _content(self) -> tuple[Content, ...]:
        return (Layout(*self.items.slots, sublayout=lambda layout: layout.menu_pie()),) if isinstance(self.items, Pie) else self.items

    def acquisitions(self, identity: Identity, /) -> Acquisitions:
        """Acquires what the items reach, then the menu class."""
        return (*acquired_rows(self._content), (Tier.INTERFACE, Classes(build=lambda: drawing(identity, self._content, order=self.order).map(partial(self._class, identity)))))

    def _class(self, identity: Identity, draw: Draw[BpyStruct], /) -> tuple[type[bpy.types.Menu]]:
        name = idname(identity, self.target)
        find = Button(Placement(bpy.ops.wm.search_single_menu, {"menu_idname": name}), text="Search...", icon="VIEWZOOM")

        def searched(layout: bpy.types.UILayout, context: bpy.types.Context, data: BpyStruct, held: Identity) -> None:
            if layout.operator_context == "EXEC_REGION_WIN":
                find.draw(layout, context, held)
                layout.separator()
            with operator_context(layout, "INVOKE_REGION_WIN"):
                draw(layout, context, data, held)

        members = {
            "bl_idname": name,
            "bl_label": label(self.key) if self.title is None else self.title,
            "bl_description": self.description,
            "bl_owner_id": identity.package,
            "bl_options": {"SEARCH_ON_KEY_PRESS"} if self.search else set(),
            **polled(option.of_optional(self.condition)),
            "draw": host_draw(searched if self.search else draw, identity),
        }
        return (type(name, (bpy.types.Menu,), members),)


class Header(Keyed, frozen=True, kw_only=True):
    """Header of an editor, its menus folding where the user hides them."""

    space: "rna_enums.SpaceTypeItems"
    items: tuple[Content, ...] = ()
    menus: "Menu | StockMenu | None" = None
    region: "rna_enums.RegionTypeItems" = "HEADER"
    condition: Condition | None = None

    def acquisitions(self, identity: Identity, /) -> Acquisitions:
        """Acquires what the items and menus reach, then the header class."""

        def classed(draw: Draw[BpyStruct], menus: "StockMenu | None") -> tuple[type[bpy.types.Header]]:
            name = identity.name(bpy.types.Header, self.key)

            def shown(layout: bpy.types.UILayout, context: bpy.types.Context, data: BpyStruct, held: Identity) -> None:
                if self.condition is None or self.condition.holds(context):
                    if menus is not None:
                        menus.draw_collapsible(context, layout)
                    draw(layout, context, data, held)

            return (type(name, (bpy.types.Header,), {"bl_idname": name, "bl_space_type": self.space, "bl_region_type": self.region, "draw": host_draw(shown, identity)}),)

        def build() -> Outcome[tuple[type[bpy.types.Header]]]:
            menus: Outcome[StockMenu | None] = bpy_type(bpy.types.Menu, idname(identity, self.menus.target)) if isinstance(self.menus, Menu) else Ok(self.menus)
            return combined(drawing(identity, self.items), menus).map(classed)

        return (*acquired_rows((self.menus, *self.items)), (Tier.INTERFACE, Classes(build=build)))


class ContextMenu(msgspec.Struct, frozen=True):
    """Blender's right-click menu while the pointer is over one property, operator, kind of data or condition."""

    hovered: type[BpyStruct] | DataPath | Command | OperatorFunction | Condition
    menu: type[UI_MT_button_context_menu | UI_MT_list_item_context_menu] = UI_MT_button_context_menu

    def test(self, identity: Identity, /) -> Outcome[Callable[[bpy.types.Context], bool]]:
        """Resolves what the pointer has to be over once."""
        match self.hovered:
            case Condition() as condition:
                return Ok(condition.holds)
            case DataPath() as path:
                return path.resolved(identity).map(lambda found: lambda context: getattr(context, "button_prop", None) == found.descriptor.prop)
            case type() as kind:
                return Ok(lambda context: isinstance(getattr(context, "button_pointer", None), kind))
            case operator:
                return operator_type(idname(identity, operator)).map(lambda kind: lambda context: (held := getattr(context, "button_operator", None)) is not None and rna_definition(held) == kind)


class Append(msgspec.Struct, frozen=True, kw_only=True):
    """Items added after the content of a menu, header or panel, or before it with `prepend`.

    A panel takes them at each of its places, and a `ContextMenu` while the pointer is over what it names.
    """

    target: "Menu | Header | Panel | ContextMenu | StockLayout"
    items: tuple[Content, ...]
    prepend: bool = False
    condition: Condition | None = None

    def acquisitions(self, identity: Identity, /) -> Acquisitions:
        """Acquires the target and what the items reach, then the added draw."""
        target = self.target.hovered if isinstance(self.target, ContextMenu) else self.target
        return (*acquired_rows((target, *self.items)), (Tier.APPENDS, self._added(identity)))

    def _targets(self, identity: Identity, /) -> "Outcome[tuple[StockLayout, ...]]":
        match self.target:
            case Panel() as panel:
                return accumulated(bpy_type(bpy.types.Panel, name) for name in panel.names(identity))
            case Menu(target=target):
                return bpy_type(bpy.types.Menu, idname(identity, target)).map(lambda kind: (kind,))
            case Header(key=key):
                return bpy_type(bpy.types.Header, identity.name(bpy.types.Header, key)).map(lambda kind: (kind,))
            case ContextMenu(menu=menu):
                return Ok((menu,))
            case stock:
                return Ok((stock,))

    @contextmanager
    def _added(self, identity: Identity, /) -> Generator[Outcome[None]]:
        hovering = self.target.test(identity) if isinstance(self.target, ContextMenu) else Ok(lambda _context: True)
        with ExitStack() as stack:

            def added(kinds: "tuple[StockLayout, ...]", draw: Draw[BpyStruct], hovers: Callable[[bpy.types.Context], bool]) -> None:
                def around(kind: "StockLayout") -> Draw[BpyStruct]:
                    spaced = issubclass(kind, bpy.types.Menu)

                    def shown(layout: bpy.types.UILayout, context: bpy.types.Context, data: BpyStruct, held: Identity) -> None:
                        if (self.condition is None or self.condition.holds(context)) and hovers(context):
                            if spaced and not self.prepend:
                                layout.separator()
                            draw(layout, context, data, held)
                            if spaced and self.prepend:
                                layout.separator()

                    return shown

                for kind in kinds:
                    stack.callback(hook_draw(kind, host_draw(around(kind), identity), prepend=self.prepend))

            yield combined(self._targets(identity), drawing(identity, self.items), hovering).map(added)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Append", "ContextMenu", "Header", "Menu", "Pie"]

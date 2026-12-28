"""Declare panels, drawn inside a layout, placed in editors or opened as popovers."""

from collections.abc import Callable
from dataclasses import dataclass
from functools import partial
import re
from typing import Final, Literal, override, Protocol, runtime_checkable, Self, TYPE_CHECKING

import bpy
from expression import NOTHING, Ok, Option, Some
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.icons import Icon, icon_declarations, LayoutIcon
from rasm.addons.layout.items import Content, drawing, host_draw, refusal
from rasm.addons.layout.properties import DataPath, owner_key, Place, ResolvedPath
from rasm.addons.operators.calls import PopupClass, PopupKind, PopupTarget
from rasm.addons.operators.operator import Draw
from rasm.addons.registration.classes import Interface
from rasm.addons.registration.declarations import Declarations, declared_by
from rasm.addons.registration.lifetimes import class_name
from rasm.addons.theme import display_color, Metrics
from rasm.datablocks.rna.conditions import Condition
from rasm.datablocks.rna.structs import BpyStruct, is_collection, rna_definition, struct_at
from rasm.records.faults import combined, Outcome
from rasm.records.names import label

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [VALUES] ---------------------------------------------------------------------------

DEFAULT_CONTEXT: Final = msgspec.convert(bpy.app.translations.contexts.default, str)

# --- [TYPES] ----------------------------------------------------------------------------

type StructReader = Callable[[bpy.types.Context, BpyStruct], tuple[BpyStruct, ...]]


@runtime_checkable
class Headed(Protocol):
    """Item that also draws in the header of the panel listing it."""

    @property
    def panel_header(self) -> Content:
        """Content of the header."""
        ...


class NativePanel(Protocol):
    """Registered panel class that places another beside or under it."""

    @property
    def __name__(self) -> str:
        """Name of the class."""
        ...

    @property
    def bl_space_type(self) -> "rna_enums.SpaceTypeItems":
        """Editor showing the panel."""
        ...

    @property
    def bl_region_type(self) -> "rna_enums.RegionTypeItems":
        """Region showing the panel."""
        ...


class EditorRegion(msgspec.Struct, frozen=True, kw_only=True):
    """Place of a panel: a region of an editor and its tab, the sidebar unless stated, or beneath a `parent` panel."""

    space: "rna_enums.SpaceTypeItems"
    region: "rna_enums.RegionTypeItems" = "UI"
    category: str = ""
    context: str = ""
    parent: NativePanel | None = None
    order: int | None = None
    condition: Condition | None = None

    @classmethod
    def of(cls, panel: NativePanel, /, *, condition: Condition | None = None) -> Self:
        """Returns the place beside one of Blender's panels, in its region, tab and order."""
        category, context, order = (getattr(panel, member, None) for member in ("bl_category", "bl_context", "bl_order"))
        return cls(space=panel.bl_space_type, region=panel.bl_region_type, category=category or "", context=context or "", order=order, condition=condition)

    @classmethod
    def under(cls, parent: NativePanel, /, *, condition: Condition | None = None) -> Self:
        """Returns the place beneath one of Blender's panels."""
        return cls(space=parent.bl_space_type, region=parent.bl_region_type, parent=parent, condition=condition)

    @classmethod
    def popover(cls, *, condition: Condition | None = None) -> Self:
        """Returns a region that draws no panels, for one that shows only when a button or shortcut opens it."""
        return cls(space="TOPBAR", region="HEADER", condition=condition)

    @property
    def members(self) -> dict[str, object]:
        """Class members placing a panel here."""
        stated = {"bl_category": self.category or None, "bl_context": self.context or None, "bl_order": self.order, "bl_parent_id": None if self.parent is None else class_name(self.parent)}
        return {"bl_space_type": self.space, "bl_region_type": self.region, **{member: value for member, value in stated.items() if value is not None}}

    def popover_group(self) -> Draw[BpyStruct]:
        """Returns a draw of one popover button per panel registered here."""
        return lambda layout, _context, _data, _addon: layout.popover_group(self.space, self.region, self.context, self.category)


class Panel(PopupClass, frozen=True, kw_only=True):
    """Items under a title that folds them, drawn where a layout lists the panel and registered at each place in `at`.

    `data` finds what the items draw over: a struct, the selected item of a list through `UIList.selected`, or a collection, which draws one panel per item. `absent` draws while it finds nothing.
    `switch` is a checkbox in the header that dims the items while off, and `expanded` a boolean holding the open state in place of the region.
    `condition` hides the panel and `active` dims it. `icon` marks the sidebar tab. A panel that a button opens and no place holds registers as a popover.
    """

    items: tuple[Content, ...] = ()
    title: str | None = None
    description: str | None = None
    header: tuple[Content, ...] = ()
    data: DataPath | Callable[[Addon], Outcome[StructReader]] | None = None
    absent: tuple[Content, ...] = ()
    switch: DataPath | None = None
    expanded: DataPath | None = None
    default_closed: bool = False
    condition: Condition | None = None
    active: Condition | None = None
    use_property_split: bool = True
    translation_context: str = DEFAULT_CONTEXT
    at: tuple[EditorRegion, ...] = ()
    subpanels: "tuple[Panel, ...]" = ()
    options: frozenset[Literal["HIDE_HEADER", "HEADER_LAYOUT_EXPAND", "INSTANCED"]] = frozenset()
    order: int | None = None
    ui_units_x: int | None = None
    icon: Icon | None = None

    # --- [PLACEMENT]

    @property
    @override
    def identity(self) -> object:
        """Key and places, as one panel can be placed apart from another of its key."""
        return self.key, self.at

    @property
    @override
    def kind(self) -> PopupKind:
        """Opens as a popover."""
        return PopupKind.PANEL

    @property
    @override
    def opened(self) -> "Panel":
        """Panel where it is placed, else as a popover."""
        return self if self.at else self.placed(EditorRegion.popover())

    @property
    def label(self) -> str:
        """Title, read from the key while none is stated."""
        return label(self.key) if self.title is None else self.title

    def placed(self, *at: EditorRegion, subpanels: "tuple[Panel, ...]" = ()) -> "Panel":
        """Returns the panel registered at other places, over its own subpanels unless others are given."""
        return msgspec.structs.replace(self, at=at, subpanels=subpanels or self.subpanels)

    @override
    def names(self, addon: Addon, /) -> tuple[str, ...]:
        """Returns the class name at each place, the first by the key alone and each further one by its editor and tab or its parent as well."""

        def words(place: EditorRegion) -> str:
            return f"{place.space} {'' if place.region == 'UI' else place.region} {place.category} {place.context}" if place.parent is None else place.parent.__name__

        keys = ("_".join((self.key, *re.findall(r"\w+", words(place).lower()))) if index else self.key for index, place in enumerate(self.at))
        return tuple(PopupTarget.panel(key).idname(addon) for key in keys)

    # --- [REGISTRATION]

    @property
    def header_items(self) -> tuple[Content, ...]:
        """Stated header, then what the items add to it."""
        return (*self.header, *(item.panel_header for item in self.items if isinstance(item, Headed)))

    @override
    def declarations(self, addon: Addon, /) -> Declarations:
        """Acquires what the panel draws, then a class for each place."""
        content = declared_by((*icon_declarations(self.icon), self.data, self.switch, self.expanded, *self.header_items, *self.items, *self.absent, *self.subpanels))
        return (*content, Interface(lambda: LayoutIcon.of(addon, self.icon).map(partial(self._classes, addon)))) if self.at else content

    def _classes(self, addon: Addon, icon: LayoutIcon, /) -> tuple[type[bpy.types.Panel], ...]:
        parent, *children = (panel.draws(addon) for panel in (self, *self.subpanels))
        tab = {} if icon.value is None else {"bl_icon": icon.name} if isinstance(icon.source, str) else {"bl_icon_value": icon.value(display_color(Metrics.read().theme.user_interface.wcol_tab.text))}

        def placed(place: EditorRegion, name: str) -> tuple[type[bpy.types.Panel], ...]:
            location = {**place.members, "bl_owner_id": addon.package, **({} if self.order is None else {"bl_order": self.order})}
            width = {} if self.ui_units_x is None else {"bl_ui_units_x": self.ui_units_x}
            return (parent.registered(name, {**location, **width, **tab}, place.condition), *(child.registered(f"{name}_{child.panel.key}", {**location, "bl_parent_id": name}) for child in children))

        return tuple(cls for place, name in zip(self.at, self.names(addon), strict=True) for cls in placed(place, name))

    # --- [DRAWING]

    def drawn(self, addon: Addon, /) -> Outcome[Draw[BpyStruct]]:
        """Realizes the panel as one that folds inside a layout."""
        return Ok(self.draws(addon).folding)

    def draws(self, addon: Addon, /) -> "_PanelDraws":
        """Resolves what every place of the panel draws from. A path that leads nowhere shows why in place of the items."""

        def resolved(path: DataPath | None) -> Outcome[ResolvedPath | None]:
            return Ok(None) if path is None else path.resolved(addon, bpy.types.BoolProperty)

        def built(switch: ResolvedPath | None, expanded: ResolvedPath | None, source: tuple[StructReader, bool]) -> _PanelDraws:
            header, absent = (drawing(addon, content) if content else None for content in (self.header_items, self.absent))
            return _PanelDraws(panel=self, addon=addon, items=drawing(addon, self.items), header=header, absent=absent, switch=switch, expanded=expanded, read=source[0], repeated=source[1])

        found = combined(resolved(self.switch), resolved(self.expanded), self._source(addon)).map(built)
        return found.default_with(lambda faults: _PanelDraws(panel=self, addon=addon, items=refusal(addon, faults)))

    def _source(self, addon: Addon, /) -> Outcome[tuple[StructReader, bool]]:
        def reached(path: ResolvedPath, context: bpy.types.Context, data: BpyStruct) -> tuple[BpyStruct, ...]:
            found = path.at(context, data).bind(lambda place: struct_at(place[0], place[1])).to_optional()
            return tuple(found) if is_collection(found) else () if found is None else (found,)

        match self.data:
            case None:
                return Ok((_itself, False))
            case DataPath() as path:
                return path.resolved(addon).map(lambda found: (partial(reached, found), isinstance(found.descriptor.prop, bpy.types.CollectionProperty)))
            case select:
                return select(addon).map(lambda read: (read, False))


def _itself(_context: bpy.types.Context, data: BpyStruct, /) -> tuple[BpyStruct, ...]:
    return (data,)


@dataclass(frozen=True, slots=True, kw_only=True)
class _PanelDraws:
    panel: Panel
    addon: Addon
    items: Draw[BpyStruct]
    header: Draw[BpyStruct] | None = None
    absent: Draw[BpyStruct] | None = None
    switch: ResolvedPath | None = None
    expanded: ResolvedPath | None = None
    read: StructReader = _itself
    repeated: bool = False

    # --- [NATIVE]

    def registered(self, name: str, members: dict[str, object], condition: Condition | None = None) -> type[bpy.types.Panel]:
        panel = self.panel
        conditions = tuple(held for held in (panel.condition, condition) if held is not None)

        def poll(_cls: type[bpy.types.Panel], context: bpy.types.Context) -> bool:
            return all(held.holds(context) for held in conditions) and (self.absent is not None or bool(self.read(context, context)))

        def over(draw: Draw[BpyStruct], *, absent: bool = False) -> Callable[[object, bpy.types.Context], None]:
            return host_draw(panel.label, partial(self._each, draw, absent=absent), self.addon)

        return type(
            name,
            (bpy.types.Panel,),
            {
                **members,
                "bl_idname": name,
                "bl_label": panel.label,
                **({} if panel.description is None else {"bl_description": panel.description}),
                "bl_translation_context": panel.translation_context,
                "bl_options": {*panel.options, *(("DEFAULT_CLOSED",) if panel.default_closed else ())},
                **({"poll": classmethod(poll)} if conditions or panel.data is not None else {}),
                "draw": over(self._folding if self.repeated else self._body, absent=True),
                **({} if self.repeated or self.switch is None else {"draw_header": over(self._checkbox)}),
                **({} if self.repeated or self.header is None else {"draw_header_preset": over(self._tools)}),
            },
        )

    # --- [LAYOUT]

    def folding(self, layout: bpy.types.UILayout, context: bpy.types.Context, data: BpyStruct, addon: Addon) -> None:
        if self.panel.condition is None or self.panel.condition.holds(context, data):
            self._each(self._folding, layout, context, data, addon, absent=True)

    def _each(self, draw: Draw[BpyStruct], layout: bpy.types.UILayout, context: bpy.types.Context, data: BpyStruct, addon: Addon, *, absent: bool) -> None:
        found = self.read(context, data)
        for struct in found:
            draw(layout, context, struct, addon)
        if absent and not found and self.absent is not None:
            self.absent(layout, context, data, addon)

    def _folding(self, layout: bpy.types.UILayout, context: bpy.types.Context, data: BpyStruct, addon: Addon) -> None:
        panel = self.panel
        match NOTHING if self.expanded is None else self.expanded.at(context, data):
            case Some((owner, name)):
                top, inner = layout.panel_prop(owner, name)
            case _:
                key = self.addon.identifier(panel.key)
                top, inner = layout.panel(f"{key}_{owner_key(data)}" if self.repeated else key, default_closed=panel.default_closed)
        if top is not None:
            named = rna_definition(data).name_property if self.repeated else None
            self._checkbox(top, context, data, addon)
            top.label(text=panel.label if named is None else str(getattr(data, named.identifier)), text_ctxt=panel.translation_context, translate=named is None)
            if self.header is not None:
                right = top.row(align=True)
                right.alignment = "RIGHT"
                self.header(right.row(align=True), context, data, addon)
        if inner is not None:
            self._body(inner, context, data, addon)

    def _body(self, layout: bpy.types.UILayout, context: bpy.types.Context, data: BpyStruct, addon: Addon) -> None:
        layout.use_property_split = layout.use_property_decorate = self.panel.use_property_split
        layout.active = self._available(layout, context, data) and self._switched(context, data).map(lambda place: bool(getattr(*place))).default_value(value=True)
        self.items(layout, context, data, addon)

    def _checkbox(self, layout: bpy.types.UILayout, context: bpy.types.Context, data: BpyStruct, _addon: Addon) -> None:
        layout.use_property_split = layout.use_property_decorate = False
        layout.active = self._available(layout, context, data)
        for owner, name in self._switched(context, data).to_list():
            layout.prop(owner, name, text="")

    def _tools(self, layout: bpy.types.UILayout, context: bpy.types.Context, data: BpyStruct, addon: Addon) -> None:
        layout.active = self._available(layout, context, data)
        if self.header is not None:
            self.header(layout.row(align=True), context, data, addon)

    def _available(self, layout: bpy.types.UILayout, context: bpy.types.Context, data: BpyStruct, /) -> bool:
        return bool(layout.active) and (self.panel.active is None or self.panel.active.holds(context, data))

    def _switched(self, context: bpy.types.Context, data: BpyStruct, /) -> Option[Place]:
        return NOTHING if self.switch is None else self.switch.at(context, data)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["EditorRegion", "Panel"]

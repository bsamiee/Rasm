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
from rasm.addons.layout.data_paths import DataPath, owner_key, Place, ResolvedPath
from rasm.addons.layout.items import Content, drawing, host_draw
from rasm.addons.operators.calls import OperatorCall, PopupTarget
from rasm.addons.operators.operator import Draw
from rasm.addons.registration.classes import Interface
from rasm.addons.registration.declarations import Declarations, declared_by
from rasm.addons.registration.lifetimes import class_name
from rasm.datablocks.rna.conditions import Condition
from rasm.datablocks.rna.structs import BpyStruct, is_collection, rna_definition, struct_at
from rasm.records.faults import accumulated, combined, Outcome
from rasm.records.fields import Identifier
from rasm.records.names import label

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [VALUES] ---------------------------------------------------------------------------

DEFAULT_CONTEXT: Final = msgspec.convert(bpy.app.translations.contexts.default, str)

# --- [TYPES] ----------------------------------------------------------------------------

type StructReader = Callable[[bpy.types.Context, BpyStruct], tuple[BpyStruct, ...]]


@runtime_checkable
class Selection(Protocol):
    """Item that picks the data a panel draws over."""

    def selected(self, addon: Addon, /) -> Outcome[StructReader]:
        """Returns the reader of the picked data."""
        ...


@runtime_checkable
class Headed(Protocol):
    """Item that also draws in the header of the panel listing it."""

    @property
    def panel_header(self) -> Content:
        """Content of the header."""
        ...


# --- [PLACES]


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
    """Region of an editor and its tab, the sidebar unless stated."""

    space: "rna_enums.SpaceTypeItems"
    region: "rna_enums.RegionTypeItems" = "UI"
    category: str = ""
    context: str = ""
    order: int | None = None
    condition: Condition | None = None

    @classmethod
    def of(cls, panel: NativePanel, /, *, condition: Condition | None = None) -> Self:
        """Returns the region, tab and order of one of Blender's panels."""
        category, context, order = (getattr(panel, member, None) for member in ("bl_category", "bl_context", "bl_order"))
        return cls(space=panel.bl_space_type, region=panel.bl_region_type, category=category or "", context=context or "", order=order, condition=condition)

    def members(self) -> dict[str, object]:
        """Returns the class members placing a panel here."""
        order = {} if self.order is None else {"bl_order": self.order}
        return {"bl_space_type": self.space, "bl_region_type": self.region, "bl_category": self.category, "bl_context": self.context, **order}

    def popover_group(self) -> Draw[BpyStruct]:
        """Returns a draw of one popover button per panel registered here."""
        return lambda layout, _context, _data, _addon: layout.popover_group(self.space, self.region, self.context, self.category)


class Subpanel(msgspec.Struct, frozen=True):
    """Place under one of Blender's panels."""

    parent: NativePanel
    condition: Condition | None = None

    def members(self) -> dict[str, object]:
        """Returns the class members placing a panel here."""
        return {"bl_space_type": self.parent.bl_space_type, "bl_region_type": self.parent.bl_region_type, "bl_parent_id": class_name(self.parent)}


class Popover(msgspec.Struct, frozen=True):
    """Place of a panel that shows only when a button or shortcut opens it."""

    condition: Condition | None = None

    @staticmethod
    def members() -> dict[str, object]:
        """Returns the class members of a region that draws no panels."""
        return {"bl_space_type": "TOPBAR", "bl_region_type": "HEADER"}


# --- [PANELS]


class Panel(msgspec.Struct, frozen=True, kw_only=True):
    """Items under a title that folds them, drawn where a layout lists the panel and registered at each place in `at`.

    `data` names what the items draw over: a struct, a list's selected item, or a collection, which draws one panel per item. `absent` draws while it holds nothing.
    `switch` is a checkbox in the header that dims the items while off, and `expanded` a boolean holding the open state in place of the region.
    `condition` hides the panel and `active` dims it. Panels of one key and place are one native class.
    """

    key: Identifier
    items: tuple[Content, ...] = ()
    title: str | None = None
    description: str | None = None
    header: tuple[Content, ...] = ()
    data: DataPath | Selection | None = None
    absent: tuple[Content, ...] = ()
    switch: DataPath | None = None
    expanded: DataPath | None = None
    default_closed: bool = False
    condition: Condition | None = None
    active: Condition | None = None
    use_property_split: bool = True
    translation_context: str = DEFAULT_CONTEXT
    at: tuple[EditorRegion | Subpanel | Popover, ...] = ()
    subpanels: "tuple[Panel, ...]" = ()
    options: frozenset[Literal["HIDE_HEADER", "HEADER_LAYOUT_EXPAND", "INSTANCED"]] = frozenset()
    order: int | None = None
    ui_units_x: int | None = None
    icon: "rna_enums.IconItems | int | None" = None

    @override
    def __eq__(self, other: object) -> bool:
        """Whether other is the same panel in the same places."""
        return isinstance(other, Panel) and (other.key, other.at) == (self.key, self.at)

    @override
    def __hash__(self) -> int:
        return hash((Panel, self.key))

    @property
    def label(self) -> str:
        """Title, read from the key while none is stated."""
        return label(self.key) if self.title is None else self.title

    # --- [PLACEMENT]

    def placed(self, *at: EditorRegion | Subpanel | Popover, subpanels: "tuple[Panel, ...]" = ()) -> "Panel":
        """Returns the panel registered at other places, over its own subpanels unless others are given."""
        return msgspec.structs.replace(self, at=at, subpanels=subpanels or self.subpanels)

    @property
    def target(self) -> PopupTarget:
        """Panel as buttons and shortcuts open it."""
        return PopupTarget.panel(self.key)

    def popup(self, *, keep_open: bool = True, auto_keymap: bool = False) -> OperatorCall:
        """Opens the panel at the pointer from a shortcut."""
        return OperatorCall(self.target, {"keep_open": keep_open, "auto_keymap": auto_keymap})

    def names(self, addon: Addon, /) -> tuple[str, ...]:
        """Returns the class name at each place."""
        return tuple(PopupTarget.panel(key).idname(addon) for key in self._keys)

    @property
    def _keys(self) -> tuple[Identifier, ...]:
        def named(place: EditorRegion | Subpanel | Popover) -> str:
            match place:
                case EditorRegion(space=space, region=region, category=category, context=context):
                    return f"{space} {'' if region == 'UI' else region} {category} {context}"
                case Subpanel(parent=parent):
                    return parent.__name__
                case Popover():
                    return "popover"

        return tuple("_".join((self.key, *re.findall(r"[a-z0-9]+", named(place).lower()))) if index else self.key for index, place in enumerate(self.at))

    # --- [REGISTRATION]

    @property
    def header_items(self) -> tuple[Content, ...]:
        """Stated header, then what the items add to it."""
        return (*self.header, *(item.panel_header for item in self.items if isinstance(item, Headed)))

    def declarations(self, addon: Addon, /) -> Declarations:
        """Acquires what the panel draws, then a class for each place."""
        content = declared_by((*(path for path in (self.data, self.switch, self.expanded) if path is not None), *self.header_items, *self.items, *self.absent, *self.subpanels))
        return (*content, Interface(partial(self._classes, addon))) if self.at else content

    def _classes(self, addon: Addon, /) -> Outcome[tuple[type, ...]]:
        def classed(draws: tuple[_PanelDraws, ...]) -> tuple[type, ...]:
            return tuple(cls for place, key, name in zip(self.at, self._keys, self.names(addon), strict=True) for cls in placed(draws, place, key, name))

        def placed(draws: tuple[_PanelDraws, ...], place: EditorRegion | Subpanel | Popover, key: Identifier, name: str) -> tuple[type, ...]:
            location = {**place.members(), "bl_owner_id": addon.package, **({} if self.order is None else {"bl_order": self.order})}
            width = {} if self.ui_units_x is None else {"bl_ui_units_x": self.ui_units_x}
            icon = {} if self.icon is None else {"bl_icon" if isinstance(self.icon, str) else "bl_icon_value": self.icon}
            parent, *children = draws
            return (
                parent.registered(name, {**location, **width, **icon}, place.condition),
                *(child.registered(addon.name(bpy.types.Panel, f"{key}_{child.panel.key}"), {**location, "bl_parent_id": name}) for child in children),
            )

        return accumulated(panel.draws(addon) for panel in (self, *self.subpanels)).map(classed)

    # --- [DRAWING]

    def drawn(self, addon: Addon, /) -> Outcome[Draw[BpyStruct]]:
        """Realizes the panel as one that folds inside a layout."""
        return self.draws(addon).map(lambda draws: draws.folding)

    def draws(self, addon: Addon, /) -> "Outcome[_PanelDraws]":
        """Resolves what every place of the panel draws from."""
        switch: Outcome[ResolvedPath | None] = Ok(None) if self.switch is None else self.switch.resolved(addon, bpy.types.BoolProperty)
        expanded: Outcome[ResolvedPath | None] = Ok(None) if self.expanded is None else self.expanded.resolved(addon, bpy.types.BoolProperty)
        return combined(switch, expanded, self._source(addon), drawing(addon, self.header_items), drawing(addon, self.items), drawing(addon, self.absent)).map(partial(_PanelDraws, self, addon))

    def _source(self, addon: Addon, /) -> Outcome[tuple[StructReader, bool]]:
        def reached(path: ResolvedPath, context: bpy.types.Context, data: BpyStruct) -> tuple[BpyStruct, ...]:
            found = path.at(context, data).bind(lambda place: struct_at(place[0], place[1])).to_optional()
            return tuple(found) if is_collection(found) else () if found is None else (found,)

        match self.data:
            case None:
                return Ok((lambda _context, data: (data,), False))
            case DataPath() as path:
                return path.resolved(addon).map(lambda found: (partial(reached, found), isinstance(found.descriptor.prop, bpy.types.CollectionProperty)))
            case listed:
                return listed.selected(addon).map(lambda read: (read, False))


@dataclass(frozen=True, slots=True)
class _PanelDraws:
    panel: Panel
    addon: Addon
    switch: ResolvedPath | None
    expanded: ResolvedPath | None
    source: tuple[StructReader, bool]
    header: Draw[BpyStruct]
    items: Draw[BpyStruct]
    absent: Draw[BpyStruct]

    # --- [NATIVE]

    def registered(self, name: str, members: dict[str, object], condition: Condition | None = None) -> type[bpy.types.Panel]:
        panel, repeated = self.panel, self.source[1]
        conditions = tuple(held for held in (panel.condition, condition) if held is not None)

        def poll(_cls: type[bpy.types.Panel], context: bpy.types.Context) -> bool:
            return all(held.holds(context) for held in conditions) and bool(panel.absent or self.source[0](context, context))

        def over(draw: Draw[BpyStruct], *, absent: bool = False) -> Callable[[object, bpy.types.Context], None]:
            return host_draw(partial(self._each, draw, absent=absent), self.addon)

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
                "poll": classmethod(poll),
                "draw": over(self._folding if repeated else self._body, absent=True),
                **({} if repeated or self.switch is None else {"draw_header": over(self._checkbox)}),
                **({} if repeated or not panel.header_items else {"draw_header_preset": over(self._tools)}),
            },
        )

    # --- [LAYOUT]

    def folding(self, layout: bpy.types.UILayout, context: bpy.types.Context, data: BpyStruct, addon: Addon) -> None:
        if self.panel.condition is None or self.panel.condition.holds(context, Some(data)):
            self._each(self._folding, layout, context, data, addon, absent=True)

    def _each(self, draw: Draw[BpyStruct], layout: bpy.types.UILayout, context: bpy.types.Context, data: BpyStruct, addon: Addon, *, absent: bool) -> None:
        found = self.source[0](context, data)
        for struct in found:
            draw(layout, context, struct, addon)
        if absent and not found:
            self.absent(layout, context, data, addon)

    def _folding(self, layout: bpy.types.UILayout, context: bpy.types.Context, data: BpyStruct, addon: Addon) -> None:
        panel, repeated = self.panel, self.source[1]
        match NOTHING if self.expanded is None else self.expanded.at(context, data):
            case Some((owner, name)):
                top, inner = layout.panel_prop(owner, name)
            case _:
                key = self.addon.identifier(panel.key)
                top, inner = layout.panel(f"{key}_{owner_key(data)}" if repeated else key, default_closed=panel.default_closed)
        if top is not None:
            named = rna_definition(data).name_property if repeated else None
            self._checkbox(top, context, data, addon)
            top.label(text=panel.label if named is None else str(getattr(data, named.identifier)), text_ctxt=panel.translation_context, translate=named is None)
            if panel.header_items:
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
        layout.active = self._available(layout, context, data)
        for owner, name in self._switched(context, data).to_list():
            layout.prop(owner, name, text="")

    def _tools(self, layout: bpy.types.UILayout, context: bpy.types.Context, data: BpyStruct, addon: Addon) -> None:
        layout.active = self._available(layout, context, data)
        self.header(layout.row(align=True), context, data, addon)

    def _available(self, layout: bpy.types.UILayout, context: bpy.types.Context, data: BpyStruct, /) -> bool:
        return bool(layout.active) and (self.panel.active is None or self.panel.active.holds(context, Some(data)))

    def _switched(self, context: bpy.types.Context, data: BpyStruct, /) -> Option[Place]:
        return NOTHING if self.switch is None else self.switch.at(context, data)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["EditorRegion", "Panel", "Popover", "Subpanel"]

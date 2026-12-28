"""Draw native properties, icons, and collapsible sections."""

from abc import abstractmethod
from collections.abc import Callable
from functools import partial
from pathlib import Path
from types import MappingProxyType
from typing import override

import bpy
from expression import Error, NOTHING, Option, Some

from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.declarations import acquired_rows, Acquisitions, Declaration
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.structs import BpyStruct, RnaOwner
from rasm.editors.icons import Icon, icon_declarations, icon_value, IconValue
from rasm.editors.layout.members import At, bound, LocatedMembers, Member
from rasm.editors.layout.rows import ConditionalRow, FUNCTIONS, Keywords, realized, RowContent, RowDraw
from rasm.editors.theme import CLEAR, label_color, WidgetRole
from rasm.records.faults import combined, Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.records.names import label

# --- [TYPES] ----------------------------------------------------------------------------


class Iconed(ConditionalRow, frozen=True, kw_only=True):
    """Row drawn under an optional icon with its layout function's `keywords`, declaring the icon set a packaged icon reads."""

    icon: Option[Icon] = NOTHING
    keywords: Keywords = MappingProxyType({})

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Icon set a packaged icon reads."""
        return icon_declarations(self.icon)


class MemberControl(ConditionalRow, frozen=True, kw_only=True):
    """Native control drawing one bound RNA member."""

    target: Member

    def acquisitions(self, _identity: Identity, /) -> Acquisitions:
        """Acquires declarations needed by the control's owner."""
        return acquired_rows((self.target,))

    def drawn(self, identity: Identity, /) -> Outcome[RowDraw]:
        """Binds the member once and places its native control over the live owner."""
        return bound(identity, (self.target,), lambda held, layout, _holder, _context: self.draw_member(layout, *held[0]))

    @abstractmethod
    def draw_member(self, layout: bpy.types.UILayout, descriptor: Descriptor, at: At, /) -> None:
        """Places the control over the live owner and RNA definition."""


class Property(Iconed, frozen=True, kw_only=True):
    """Bound RNA property, native search field, or a caller-drawn member control."""

    target: Member
    search: Option[Member] = NOTHING
    control: Callable[[bpy.types.UILayout, RnaOwner, str], None] | None = None

    @property
    @override
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Attachments the target and search items read, and the icon set a packaged icon reads."""
        return (*self.target.prerequisites, *(held for member in self.search.to_list() for held in member.prerequisites), *super().prerequisites)

    def drawn(self, identity: Identity, /) -> Outcome[RowDraw]:
        """Locates and binds the target and search items, the icon resolved once for every redraw."""
        match self.control:
            case None:
                return icon_value(identity, self.icon).bind(lambda value: bound(identity, (self.target, *self.search.to_list()), partial(self.shown, identity, value)))
            case control:
                return bound(identity, (self.target,), lambda held, layout, _holder, _context: control(layout, *held[0][1]))

    def shown(self, identity: Identity, icon: Option[IconValue], held: LocatedMembers, layout: bpy.types.UILayout, _holder: BpyStruct, context: bpy.types.Context, /) -> None:
        """Draws the native edit control and qualified mixed-value label."""
        member, at = held[0]
        title = identity.telemetry.settled(self.target.labelled(member, context))
        match held[1:]:
            case ((_, search),):
                method, args, options, button = FUNCTIONS["prop_search"], (*at, *search), self.keywords, lambda: (Some(lambda ui: ui.wcol_text), False)
            case _:
                index = member.array_index.map(lambda element: {"index": element}).default_value({})
                method, args, options = FUNCTIONS["prop"], at, {**self.keywords, **index}
                button = partial(self.widget, member, at)
        place = getattr(layout, method.identifier)
        if isinstance(title, Some):
            styled = icon_keywords(method, self.icon, icon, layout, context, button)
            place(*args, **{**title.value, **options, **styled})

    def widget(self, descriptor: Descriptor, at: At) -> tuple[Option[WidgetRole], bool]:
        """Returns the widget Blender draws the button as and whether it draws selected, Nothing for a button drawing as a label."""
        keywords = self.keywords
        match descriptor.prop:
            case bpy.types.BoolProperty(array_length=length):
                return Some(lambda ui: ui.wcol_toggle), length == 0 and bool(descriptor.read(at[0])) != (keywords.get("invert_checkbox") is True)
            case bpy.types.EnumProperty():
                return Some((lambda ui: ui.wcol_radio) if keywords.get("expand") is True else (lambda ui: ui.wcol_menu)), False
            case bpy.types.IntProperty() | bpy.types.FloatProperty():
                return Some((lambda ui: ui.wcol_numslider) if keywords.get("slider") is True else (lambda ui: ui.wcol_num)), False
            case bpy.types.StringProperty() | bpy.types.PointerProperty():
                return Some(lambda ui: ui.wcol_text), False
            case _:
                return NOTHING, False


class Collapsible(ConditionalRow, frozen=True, kw_only=True):
    """Collapsible layout panel with open state in the region or a bound boolean."""

    key: Option[Identifier] = NOTHING
    prop: Option[Member] = NOTHING
    title: Option[str] = NOTHING
    header: tuple[RowContent, ...] = ()
    rows: tuple[RowContent, ...] = ()
    default_closed: bool = False

    @property
    def children(self) -> tuple[RowContent, ...]:
        """Header and body rows."""
        return (*self.header, *self.rows)

    def acquisitions(self, _identity: Identity, /) -> Acquisitions:
        """Acquires any state attachment and the header and body rows."""
        return acquired_rows((*self.prop.to_list(), *self.children))

    def drawn(self, identity: Identity, /) -> Outcome[RowDraw]:
        """Realizes header and body draws for either `prop` or `key`."""
        draws = combined(realized(self.header, identity), realized(self.rows, identity)).outcome

        def property_panel(parts: tuple[RowDraw, RowDraw], held: LocatedMembers, layout: bpy.types.UILayout, holder: BpyStruct, context: bpy.types.Context) -> None:
            descriptor, at = held[0]
            header = parts[0] if self.header else self.title.default_value(descriptor.prop.name)
            draw_panel((header, parts[1]), layout.panel_prop(*at), holder, context)

        if isinstance(member := self.prop, Some):
            return draws.bind(lambda parts: bound(identity, (member.value,), partial(property_panel, parts)))
        if not isinstance(self.key, Some):
            return Error(Fault.of(Reason.INVALID, Collapsible.__name__, member="key or prop"))
        panel_key = self.key.value
        panel_id, title = identity.identifier(panel_key), self.title.default_with(lambda: label(panel_key))

        def regional_panel(parts: tuple[RowDraw, RowDraw], layout: bpy.types.UILayout, holder: BpyStruct, context: bpy.types.Context) -> None:
            draw_panel((parts[0] if self.header else title, parts[1]), layout.panel(panel_id, default_closed=self.default_closed), holder, context)

        return draws.map(lambda parts: partial(regional_panel, parts))


# --- [OPERATIONS] -----------------------------------------------------------------------


def draw_panel(draws: tuple[RowDraw | str, RowDraw], layouts: tuple[bpy.types.UILayout | None, bpy.types.UILayout | None], holder: BpyStruct, context: bpy.types.Context, /) -> None:
    """Draws the header and open body of a native layout panel."""
    for draw, layout in zip(draws, layouts):
        if layout is None:
            continue
        if isinstance(draw, str):
            layout.label(text=draw)
        else:
            draw(layout, holder, context)


def icon_keywords(
    function: bpy.types.Function,
    source: Option[str | Path | bpy.types.ID],
    icon: Option[IconValue],
    layout: bpy.types.UILayout,
    context: bpy.types.Context,
    button: Callable[[], tuple[Option[WidgetRole], bool]] | None = None,
) -> Keywords:
    """Returns the function's supported icon argument, tinting previews only where they draw."""
    parameters = function.parameters
    native = source.to_optional()
    if isinstance(native, str) and "icon" in parameters:
        return {"icon": native}
    if not isinstance(icon, Some) or "icon_value" not in parameters:
        return {}
    tint = CLEAR
    if isinstance(native, Path):
        widget, selected = (NOTHING, False) if button is None else button()
        tint = label_color(context, layout.emboss, widget, selected=selected)
    return {"icon_value": icon.value(tint)}


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Collapsible", "Iconed", "MemberControl", "Property"]

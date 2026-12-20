"""Native panels, their placement and popovers."""

from collections.abc import Iterable
from functools import partial
import re
from typing import Literal, Protocol, TYPE_CHECKING

import bpy
from expression import NOTHING, Option
import msgspec

from rasm.addons.commands.placements import idname, Placement, PopupKind, PopupTarget
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.acquisitions import Classes, Tier
from rasm.addons.registration.declarations import Acquisitions
from rasm.datablocks.ids.marks import Key
from rasm.datablocks.rna.conditions import Condition, satisfied
from rasm.datablocks.rna.paths import rna_definition
from rasm.datablocks.rna.values import Scalar
from rasm.editors.layout.buttons import Opens
from rasm.editors.layout.rows import layout_method, native_row, RowDraw
from rasm.editors.layout.sections import Section, SectionDraws, sections_in
from rasm.editors.resources.icons import Icon
from rasm.records.faults import accumulated, Outcome

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

    type PanelIcon = rna_enums.IconItems | int | None

# --- [TYPES] ----------------------------------------------------------------------------

type FixedPlacement = Beside | Child | EditorRegion
type PanelOption = Literal["HIDE_HEADER", "HEADER_LAYOUT_EXPAND", "INSTANCED"]


class PanelAnchor(Protocol):
    """Editor location declared by a registered stock panel class."""

    @property
    def __name__(self) -> str:
        """Name used to derive a copy's key."""
        ...

    @property
    def bl_space_type(self) -> str:
        """Editor owning the panel."""
        ...

    @property
    def bl_region_type(self) -> str:
        """Region owning the panel."""
        ...


# --- [MODELS] ---------------------------------------------------------------------------


class Beside(msgspec.Struct, frozen=True):
    """Place alongside a stock panel in its editor, region, and tab."""

    panel: PanelAnchor | type[bpy.types.Panel]

    def members(self) -> dict[str, object]:
        """Read native placement and ordering from the neighboring panel."""
        return {
            "bl_space_type": self.panel.bl_space_type,
            "bl_region_type": self.panel.bl_region_type,
            **{member: value for member in ("bl_context", "bl_category", "bl_order") if (value := getattr(self.panel, member, None)) is not None},
        }


class Child(msgspec.Struct, frozen=True, kw_only=True):
    """Place under a native parent panel."""

    parent: PanelAnchor | type[bpy.types.Panel]

    def members(self) -> dict[str, object]:
        """Read placement and the registered parent identifier."""
        return {"bl_space_type": self.parent.bl_space_type, "bl_region_type": self.parent.bl_region_type, "bl_parent_id": rna_definition(self.parent).identifier}


class EditorRegion(msgspec.Struct, frozen=True, kw_only=True):
    """Place in any native editor region, with optional context and tab."""

    space: "rna_enums.SpaceTypeItems"
    region: "rna_enums.RegionTypeItems"
    context: str = ""
    category: str = ""

    def members(self) -> dict[str, object]:
        """Supply the native editor, region, context, and tab."""
        return {"bl_space_type": self.space, "bl_region_type": self.region, "bl_context": self.context, "bl_category": self.category}

    def popovers(self) -> RowDraw:
        """Draw native popover buttons for the panels in this region and category."""
        return native_row(lambda layout: layout.popover_group(self.space, self.region, self.context, self.category))


class Sidebar(EditorRegion, frozen=True, kw_only=True):
    """Place in a sidebar tab with an optional native icon."""

    category: str
    region: Literal["UI"] = "UI"
    icon: "PanelIcon" = None


class PanelCopy(msgspec.Struct, frozen=True, kw_only=True):
    """Another placement of a panel, with its own condition and optional explicit key."""

    at: FixedPlacement
    condition: Option[Condition] = NOTHING
    key: Key | None = None


class Panel(msgspec.Struct, frozen=True, kw_only=True):
    """A section, its native child panels, and optional copies in other editors."""

    section: Section
    at: FixedPlacement = EditorRegion(space="TOPBAR", region="HEADER")
    condition: Option[Condition] = NOTHING
    copies: tuple[PanelCopy, ...] = ()
    children: tuple[Section, ...] = ()
    options: frozenset[PanelOption] = frozenset()
    units: Option[int] = NOTHING
    icon: "PanelIcon" = None
    order: int | None = None

    def target(self, copy: PanelCopy | None = None) -> PopupTarget:
        """Identify the primary panel or a copy for native controls."""
        match copy:
            case None:
                return PopupTarget(self.section.key, PopupKind.PANEL)
            case PanelCopy(at=at, key=key):
                return PopupTarget(f"{self.section.key}_{key if key is not None else placement_suffix(at)}", PopupKind.PANEL)

    def popup(self, *, keep_open: bool = True, auto_keymap: bool = False, copy: PanelCopy | None = None) -> Placement:
        """Open the chosen panel with native popup lifetime and accelerators."""
        return Placement(self.target(copy), {"keep_open": keep_open, "auto_keymap": auto_keymap})

    def popover(self, *, icon: Option[Icon] = NOTHING, copy: PanelCopy | None = None, **keywords: Scalar) -> Opens:
        """Draw a native opener for the primary panel or a copy."""
        return Opens(target=self.target(copy), icon=icon, keywords=keywords)

    def acquisitions(self, identity: Identity) -> Acquisitions:
        """Acquire section content and register every panel placement."""
        sections = (self.section, *self.children)
        return (*sections, *section_popovers(sections), (Tier.INTERFACE, Classes(build=partial(self._classes, identity, sections))))

    def _classes(self, identity: Identity, sections: tuple[Section, ...]) -> Outcome[tuple[type, ...]]:
        def placed(draws: tuple[SectionDraws, ...], copy: PanelCopy | None) -> tuple[type[bpy.types.Panel], ...]:
            at, condition = (self.at, self.condition) if copy is None else (copy.at, copy.condition)
            target = self.target(copy)
            name = idname(identity, target)
            location = {**at.members(), "bl_owner_id": identity.package, **({"bl_order": self.order} if self.order is not None else {})}
            icon = at.icon if isinstance(at, Sidebar) and self.icon is None else self.icon
            match icon:
                case str():
                    icon_members = {"bl_icon": icon}
                case int():
                    icon_members = {"bl_icon_value": icon}
                case _:
                    icon_members = {}
            parent = {**location, **self.units.map(lambda width: {"bl_ui_units_x": width}).default_value({}), **icon_members}
            return (
                panel_class(self.section, draws[0], name, parent, self.options, condition),
                *(panel_class(child, draw, identity.name(bpy.types.Panel, f"{target.target}_{child.key}"), {**location, "bl_parent_id": name}) for child, draw in zip(self.children, draws[1:])),
            )

        return accumulated(section.realized(identity) for section in sections).map(lambda draws: tuple(cls for copy in (None, *self.copies) for cls in placed(draws, copy)))


# --- [OPERATIONS] -----------------------------------------------------------------------


def placement_suffix(at: FixedPlacement) -> str:
    match at:
        case Beside(panel=stock) | Child(parent=stock):
            text = stock.__name__
        case Sidebar(space=space, category=category):
            text = f"{space} {category}"
        case EditorRegion(space=space, region=region, category=category, context=context):
            text = f"{space} {region} {category} {context}"
    return "_".join(re.findall(r"[a-z0-9]+", text.lower()))


def section_popovers(sections: Iterable[Section]) -> tuple[Panel, ...]:
    """Return popover panels declared by a section or any of its children."""
    return tuple(Panel(section=popover) for section in sections_in(sections) for popover in section.popover.to_list())


def panel_class(
    section: Section, draws: SectionDraws, name: str, members: dict[str, object], options: frozenset[PanelOption] = frozenset(), condition: Option[Condition] = NOTHING
) -> type[bpy.types.Panel]:
    def poll(_cls: type[bpy.types.Panel], context: bpy.types.Context) -> bool:
        return satisfied(condition, context) and draws.present(context)

    return type(
        name,
        (bpy.types.Panel,),
        {
            **members,
            "bl_idname": name,
            "bl_label": section.label,
            **({"bl_description": section.description} if section.description is not None else {}),
            "bl_translation_context": section.translation_context,
            "bl_options": set(options) if section.opened else {*options, "DEFAULT_CLOSED"},
            "poll": classmethod(poll),
            "draw": layout_method(draws.draw),
            **{member: layout_method(draw) for member, shown in (("draw_header", draws.draw_header), ("draw_header_preset", draws.draw_header_preset)) for draw in shown.to_list()},
        },
    )


# --- [EXPORTS] -------------------------------------------------------------------------

__all__ = ["Beside", "Child", "EditorRegion", "FixedPlacement", "Panel", "PanelAnchor", "PanelCopy", "PanelOption", "Sidebar", "section_popovers"]

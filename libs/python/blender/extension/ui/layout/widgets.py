"""Native Blender layout widgets over members, operators, and popovers."""

from collections.abc import Callable
from functools import partial
from typing import Literal

import bpy
from expression import NOTHING, Ok, Option, Some

from rasm.records.faults import Outcome

from ...commands.native import Operation
from ...commands.operators import Command
from ...commands.placements import idname, Pairs, Placement, PopupKind, PopupTarget
from ...data.lifecycle.identity import Identity, Key
from ...data.lifecycle.registration import acquired_rows, Acquisitions
from ...data.rna.paths import Struct
from ..resources.icons import Icon, Icons, IconValue
from .members import bound, LocatedMembers, Member
from .rows import ConditionalRow, draw_button, FUNCTIONS, icon_keywords, Iconed, Keywords, realized, RowContent, RowDraw

# --- [MODELS] ---------------------------------------------------------------------------


class FilePath(ConditionalRow, frozen=True, kw_only=True):
    """Blender 5.4 `UILayout.template_filepath` bound to a file-path string member."""

    target: Member
    open_operator: Option[Command | Operation | str] = NOTHING
    filter_glob: str = ""
    placeholder: str = ""
    text: str = ""
    split_name: bool = False

    def acquisitions(self, _identity: Identity, /) -> Acquisitions:
        """Acquires the member's attachment and any extension command opening its file."""
        return acquired_rows((self.target, *self.open_operator.to_list()))

    def drawn(self, identity: Identity, /) -> Outcome[RowDraw]:
        """Locates and binds the target string member and resolves `open_operator`."""
        opener = self.open_operator.map(lambda op: op if isinstance(op, str) else idname(identity, op)).default_value("")
        return self.target.located(identity).bind(lambda located: bound(identity, (located,), partial(self.shown, opener)))

    def shown(self, opener: str, held: LocatedMembers, layout: bpy.types.UILayout, _holder: Struct, _context: bpy.types.Context) -> None:
        """Draws `template_filepath` with open operator and glob filter."""
        _, (owner, prop_name) = held[0]
        layout.template_filepath(owner, prop_name, open=opener, filter_glob=self.filter_glob, text=self.text, placeholder=self.placeholder, split_name=self.split_name)


class Progress(ConditionalRow, frozen=True, kw_only=True):
    """Blender 5.4 `UILayout.progress` bar or ring indicator."""

    factor: float | Callable[[bpy.types.Context], float]
    text: str | Callable[[bpy.types.Context], str] = ""
    kind: Literal["BAR", "RING"] = "BAR"
    translate: bool = True

    def drawn(self, _identity: Identity, /) -> Outcome[RowDraw]:
        """Returns the progress draw."""
        return Ok(self.shown)

    def shown(self, layout: bpy.types.UILayout, _holder: Struct, context: bpy.types.Context) -> None:
        """Draws progress clamped into `[0.0, 1.0]`."""
        raw = self.factor if isinstance(self.factor, int | float) else self.factor(context)
        caption = self.text if isinstance(self.text, str) else self.text(context)
        layout.progress(text=caption, translate=self.translate, factor=min(1.0, max(0.0, raw)), type=self.kind)


class SceneCompositorEffects(ConditionalRow, frozen=True, kw_only=True):
    """Blender 5.4 `UILayout.template_scene_compositor_effects()` compositor effects stack widget."""

    @staticmethod
    def drawn(_identity: Identity, /) -> Outcome[RowDraw]:
        """Returns the scene compositor effects template draw."""
        return Ok(SceneCompositorEffects.shown)

    @staticmethod
    def shown(layout: bpy.types.UILayout, _holder: Struct, _context: bpy.types.Context) -> None:
        """Draws the native Blender 5.4 scene compositor effects UI stack."""
        layout.template_scene_compositor_effects()


class LightLinking(ConditionalRow, frozen=True, kw_only=True):
    """Blender 5.4 `UILayout.template_light_linking_collection(context_layout, data, property)` over a shared `context_layout`."""

    target: Member
    controls: tuple[RowContent, ...] = ()

    def acquisitions(self, _identity: Identity, /) -> Acquisitions:
        """Acquires the collection's attachment and controls sharing its layout."""
        return acquired_rows((self.target, *self.controls))

    def drawn(self, identity: Identity, /) -> Outcome[RowDraw]:
        """Locates and binds the light-linking collection member and any sibling controls."""
        side = realized(self.controls, identity).map(Some) if self.controls else Ok(NOTHING)
        return self.target.located(identity).bind(lambda located: side.bind(lambda drawn_controls: bound(identity, (located,), partial(LightLinking.shown, drawn_controls))))

    @staticmethod
    def shown(controls: Option[RowDraw], held: LocatedMembers, layout: bpy.types.UILayout, holder: Struct, context: bpy.types.Context) -> None:
        """Draws the linking collection bound to the enclosing `layout` directly when standalone, or inside one shared `row` alongside `controls`."""
        _, (owner, prop_name) = held[0]
        match controls:
            case Some(draw_controls):
                row = layout.row()
                row.column().template_light_linking_collection(row, owner, prop_name)
                draw_controls(row.column(align=True), holder, context)
            case _:
                layout.column().template_light_linking_collection(layout, owner, prop_name)


class PopupConfirm(Iconed, frozen=True, kw_only=True):
    """Blender 5.4 `UILayout.template_popup_confirm` confirmation button bar."""

    target: Placement | Command
    text: str = ""
    cancel_text: str = ""
    cancel_default: bool = False

    @property
    def placement(self) -> Placement:
        """Placement the confirmation executes."""
        return self.target if isinstance(self.target, Placement) else Placement(self.target)

    def acquisitions(self, _identity: Identity, /) -> Acquisitions:
        """Acquires an extension command target."""
        return acquired_rows((self.placement,))

    def drawn(self, identity: Identity, /) -> Outcome[RowDraw]:
        """Resolves the confirmation operator placement once."""
        placement = self.placement
        operator = placement.resolved(identity)
        icon = self.icon.or_else(placement.operator.icon if isinstance(placement.operator, Command) else NOTHING)
        return Icons.value(identity, icon).map(lambda value: partial(self.shown, identity, operator, icon, value))

    def shown(self, identity: Identity, operator: tuple[str, Pairs], source: Option[Icon], icon: Option[IconValue], layout: bpy.types.UILayout, _holder: Struct, context: bpy.types.Context) -> None:
        """Draws the native confirm/cancel row and populates operator properties."""
        function = FUNCTIONS["template_popup_confirm"]
        iconed = icon_keywords(function, source, icon, layout, context, lambda: (Some(lambda ui: ui.wcol_tool), False))
        keywords: Keywords = {**self.keywords, "text": self.text, "cancel_text": self.cancel_text, "cancel_default": self.cancel_default, **iconed}
        identity.telemetry.faulted(draw_button(layout, function, operator, keywords, invoked=False))


class PopoverButton(Iconed, frozen=True, kw_only=True):
    """Blender 5.4 `UILayout.popover` button opening a panel by class or extension key."""

    panel: type[bpy.types.Panel] | Key
    text: str = ""
    direction: Literal["VERTICAL", "HORIZONTAL"] = "VERTICAL"

    def drawn(self, identity: Identity, /) -> Outcome[RowDraw]:
        """Resolves panel `bl_idname` and icon once."""
        panel_id = idname(identity, PopupTarget(self.panel, PopupKind.PANEL))
        return Icons.value(identity, self.icon).map(lambda value: partial(self.shown, panel_id, value))

    def shown(self, panel_id: str, icon: Option[IconValue], layout: bpy.types.UILayout, _holder: Struct, context: bpy.types.Context) -> None:
        """Draws `layout.popover` with tinted icon."""
        function = FUNCTIONS["popover"]
        iconed = icon_keywords(function, self.icon, icon, layout, context, lambda: (Some(lambda ui: ui.wcol_menu), False))
        getattr(layout, function.identifier)(panel_id, text=self.text, direction=self.direction, **self.keywords, **iconed)


class ShelfPopover(Iconed, frozen=True, kw_only=True):
    """Blender 5.4 `UILayout.template_asset_shelf_popover` button opening an asset shelf by class or extension key."""

    shelf: type[bpy.types.AssetShelf] | Key
    name: str = ""

    def drawn(self, identity: Identity, /) -> Outcome[RowDraw]:
        """Resolves asset shelf `bl_idname` and icon once."""
        shelf_id = idname(identity, PopupTarget(self.shelf, PopupKind.SHELF))
        return Icons.value(identity, self.icon).map(lambda value: partial(self.shown, shelf_id, value))

    def shown(self, shelf_id: str, icon: Option[IconValue], layout: bpy.types.UILayout, _holder: Struct, context: bpy.types.Context) -> None:
        """Draws `layout.template_asset_shelf_popover` with tinted icon."""
        function = FUNCTIONS["template_asset_shelf_popover"]
        iconed = icon_keywords(function, self.icon, icon, layout, context, lambda: (Some(lambda ui: ui.wcol_menu), False))
        getattr(layout, function.identifier)(shelf_id, name=self.name, **self.keywords, **iconed)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["FilePath", "LightLinking", "PopoverButton", "PopupConfirm", "Progress", "SceneCompositorEffects", "ShelfPopover"]

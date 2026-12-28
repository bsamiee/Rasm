"""Draw native preview, output format, and shortcut controls."""

from typing import override

import bpy
from expression import Ok, option
from expression.collections import seq

from rasm.addons.input.keymaps import Keymap
from rasm.addons.lifecycle.identity import Identity
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.structs import BpyStruct, owning_id
from rasm.editors.layout.controls import MemberControl
from rasm.editors.layout.members import At
from rasm.editors.layout.rows import ConditionalRow, RowDraw
from rasm.records.faults import Outcome

# --- [TYPES] ----------------------------------------------------------------------------


class Preview(MemberControl, frozen=True, kw_only=True):
    """Data-block pointer drawn as its `template_preview` shaded preview where the host renders one, else as the ID's own preview image."""

    show_buttons: bool = True
    parent: bpy.types.ID | None = None
    slot: bpy.types.TextureSlot | None = None
    preview_id: str = ""
    icon_scale: float = 1.0

    @override
    def draw_member(self, layout: bpy.types.UILayout, _descriptor: Descriptor, at: At, /) -> None:
        """Draws the located data-block's shaded preview or icon."""
        match getattr(*at):
            case bpy.types.Material() | bpy.types.Texture() | bpy.types.World() | bpy.types.Light() | bpy.types.FreestyleLineStyle() as data:
                layout.template_preview(data, show_buttons=self.show_buttons, parent=self.parent, slot=self.slot, preview_id=self.preview_id)
            case bpy.types.ID() as data:
                seq.iter(lambda preview: layout.template_icon(preview.icon_id, scale=self.icon_scale))(option.of_optional(data.preview_ensure()).to_list())
            case _:
                pass


class ImageFormat(MemberControl, frozen=True, kw_only=True):
    """Image format settings through `template_image_settings`, then view settings while the owning scene renders multiview."""

    color_management: bool = False

    @override
    def draw_member(self, layout: bpy.types.UILayout, _descriptor: Descriptor, at: At, /) -> None:
        """Draws the located settings and their views under a multiview owner scene."""
        match getattr(*at):
            case bpy.types.ImageFormatSettings() as settings:
                layout.template_image_settings(settings, color_management=self.color_management)
                seq.iter(lambda _: layout.template_image_views(settings))(owning_id(settings, bpy.types.Scene).filter(lambda scene: scene.render.use_multiview).to_list())
            case _:
                pass


class Shortcut(ConditionalRow, frozen=True, kw_only=True):
    """User keymap items of a keymap as key caps."""

    keymap: Keymap

    def drawn(self, _identity: Identity, /) -> Outcome[RowDraw]:
        """Returns key caps reading user keymap items each draw."""
        return Ok(self.shown)

    def shown(self, layout: bpy.types.UILayout, _holder: BpyStruct, context: bpy.types.Context) -> None:
        """Draws one key cap per user keymap item under the operator name the host translates."""
        seq.iter(lambda item: layout.template_event_from_keymap_item(item, text=item.name, translate=False))(item for _, item in self.keymap.counterparts(context))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ImageFormat", "Preview", "Shortcut"]

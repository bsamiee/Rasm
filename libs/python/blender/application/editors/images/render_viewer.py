"""Read the image and render viewer shown in a native Image Editor."""

import bpy
from expression import NOTHING, Option, option, try_downcast

from rasm.datablocks.rna.structs import context_member

# --- [OPERATIONS] -----------------------------------------------------------------------


def render_viewer(space: bpy.types.Space | None, /) -> Option[bpy.types.SpaceImageEditor]:
    """Returns the native image editor when Blender uses it as a Render Viewer."""
    return option.of_optional(try_downcast(bpy.types.SpaceImageEditor, space)).filter(lambda editor: editor.is_render_viewer)


def render_viewer_image(scene: bpy.types.Scene, space: bpy.types.SpaceImageEditor, /) -> Option[bpy.types.Image]:
    """Returns the native editor image when its render viewer belongs to the requested scene."""
    return option.of_optional(space.image) if not space.is_render_viewer or space.render_scene == scene else NOTHING


def editor_image(context: bpy.types.Context, /) -> Option[bpy.types.Image]:
    """Returns the image Blender displays for this editor and its selected render stage."""
    return context_member(context, bpy.types.SpaceImageEditor).to_option().bind(lambda space: option.of_optional(space.image))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["editor_image", "render_viewer", "render_viewer_image"]

"""Material designs as node trees, in what Blender tells of the objects that wear them."""

from collections.abc import Callable

import bpy

from rasm.addons.addon import Addon
from rasm.addons.registration.declarations import Declarations
from rasm.materials.designs.definitions import shared_definitions
from rasm.materials.designs.materials import MaterialDesign
from rasm.materials.designs.trees import DesignTree
from rasm.testing.outcomes import settled
from rasm.textures.materials.listing import packaged_listing, Role, SlotKind

# --- [TESTS] ----------------------------------------------------------------------------


def test_blender_reports_what_a_worn_design_reads(registered: Callable[[Declarations], Addon], linked: Callable[[bpy.types.Mesh | bpy.types.Curve], bpy.types.Object]) -> None:
    """Hear a stroke on an image inside a shared design, and an edit of that design, on the object whose wall lays it."""
    registered((shared_definitions(packaged_listing),))
    shared, wall = (settled(DesignTree.new(name)) for name in ("Wall", "North Wall"))
    image, mask = bpy.data.images.new("Damage", 8, 8), shared.add("field_picture")
    next(iter(mask.sources(SlotKind.PICTURE).values())).image = image
    stages = (stage for stage in settled(packaged_listing()).stages.values() if stage.role is Role.SUBSTANCE)
    stage, path = next((stage, control.path) for stage in stages for control in stage.controls if control.code == "m" and control.varies and control.lanes == 1)
    settled(shared.follow(shared.add(stage.name), path, mask))
    wall.lay(shared)
    settled(MaterialDesign.place(linked(bpy.data.meshes.new("Wall")), wall))
    heard, layer = set[bpy.types.ID | None](), bpy.context.view_layer
    assert layer is not None

    def listen(_scene: bpy.types.Scene, graph: bpy.types.Depsgraph) -> None:
        heard.update(update.id.original for update in graph.updates if update.id is not None)

    layer.update()
    bpy.app.handlers.depsgraph_update_post.append(listen)
    try:
        image.update_tag()
        shared.update_tag()
        layer.update()
    finally:
        bpy.app.handlers.depsgraph_update_post.remove(listen)
    assert {image, shared} <= heard

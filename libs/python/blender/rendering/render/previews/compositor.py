"""Preview input images and routed compositor effect instances."""

from collections.abc import Callable, Collection, Mapping
from contextlib import ExitStack
from typing import Final, Self

import bpy
from expression import Ok, option
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.addons.addon import Addon
from rasm.datablocks.errors import bpy_call
from rasm.datablocks.evaluation.depsgraph import SceneFrame
from rasm.datablocks.ids.ownership import Ownership, Persistence
from rasm.datablocks.ids.references import IdName
from rasm.datablocks.rna.values import Value
from rasm.datablocks.snapshots.records import Snapshot
from rasm.image_data.pixels import write_pixels
from rasm.image_data.settings import ImageSettings
from rasm.nodes.expressions.values import Expr
from rasm.nodes.groups.definitions import NodeGroup
from rasm.nodes.interfaces.panels import Interface
from rasm.nodes.interfaces.sockets import Socket
from rasm.nodes.settings.contents import EditorSettings
from rasm.nodes.trees.keys import KeyedTree, runtime_properties
from rasm.nodes.trees.links import nested
from rasm.rasters.frames import Raster, Rectangle
from rasm.records.faults import accumulated, combined, Outcome
from rasm.records.fields import Identifier
from rasm.render.compositor_effects import add_effect, Enabled, without_outputs
from rasm.render.execution.render import reads_render
from rasm.render.previews.studio import CameraPose, PreviewLighting
from rasm.render.resolution.framing import state_rasters

# --- [VALUES] ---------------------------------------------------------------------------

INPUT_IMAGE: Final = Ownership(kind=bpy.types.Image, key="preview_image", persistence=Persistence.RUNTIME)
INPUT_GROUP: Final = Ownership(kind=bpy.types.CompositorNodeTree, key="preview_input", persistence=Persistence.RUNTIME)

# --- [TYPES] ----------------------------------------------------------------------------


class RoutedEntry(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Source effect entry with own or routed group."""

    entry: bpy.types.SceneCompositorEffect
    group: bpy.types.NodeTree
    values: Mapping[Identifier, Value | EditorSettings] | None = None

    @classmethod
    def of(cls, source: bpy.types.Scene, enabled: Enabled, *, also: Collection[str] = ()) -> tuple[Self, ...]:
        """Returns enabled source entries, and those of the names in `also`, with groups reading no scene render."""
        return tuple(
            cls(entry=entry, group=group)
            for entry in source.compositor_effects
            for group in option.of_optional(entry.node_group).to_list()
            if (enabled.descriptor.read(entry) is True or entry.name in also) and not any(reads_render(node) for tree in nested((group,)) for node in tree.nodes)
        )


class Staging(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """What one preview shows, and the scene whose engine, frame and rate it is rendered with.

    Attributes:
        source: Scene the preview belongs to.
        input: Picture the effects run over, or the width and height of a render of the lighting's surface or the viewpoint's object.
        lighting: Surface and light of a render.
        entries: Effects of the scene to run, in order.
        place: Adds effects of its own after them, called with the scope of the preview, the add-on, `source` and the preview scene.
        material: Material of the surface.
        viewpoint: Fixed camera, a camera to look through, or an object to frame.
        value: Whether the surface writes the shader AOV `PreviewScene.value` to read back.
        rasters: Data and camera grids where the picture is a part of another frame.
        time: Frame, the current one of `source` without it.
    """

    source: bpy.types.Scene
    input: tuple[int, int] | NDArray[numpy.float32]
    lighting: PreviewLighting = PreviewLighting()
    entries: tuple[RoutedEntry, ...] = ()
    place: Callable[[ExitStack, Addon, bpy.types.Scene, bpy.types.Scene], Outcome[None]] | None = None
    material: bpy.types.Material | None = None
    viewpoint: CameraPose | bpy.types.Object = CameraPose.TOP
    value: bool = False
    rasters: tuple[Raster, Raster] | None = None
    time: SceneFrame | None = None

    @property
    def pixels(self) -> NDArray[numpy.float32] | None:
        """The picture, `None` for a render."""
        return None if isinstance(self.input, tuple) else self.input

    @property
    def size(self) -> tuple[int, int]:
        """Width and height."""
        return (self.input.shape[1], self.input.shape[0]) if isinstance(self.input, numpy.ndarray) else self.input


# --- [OPERATIONS] -----------------------------------------------------------------------


def compose_preview(addon: Addon, staging: Staging, scene: bpy.types.Scene, release: ExitStack, /) -> Outcome[None]:
    """Installs the input, routed entries and optional placement under the preview scene's lifetime."""
    (width, height), pixels = staging.size, staging.pixels
    greater = max(width, height)
    raster = Raster(bounds=Rectangle(right=width / greater, top=height / greater), shape=(height, width))

    def copied(held: RoutedEntry, entry: bpy.types.SceneCompositorEffect) -> Outcome[None]:
        return (
            combined(runtime_properties(held.entry, "inputs").bind(Snapshot.capture), runtime_properties(entry, "inputs"))
            .bind(lambda snapshot, inputs: snapshot.apply(inputs).outcome)
            .bind(lambda _: Ok(None) if held.values is None else KeyedTree.used_by(entry, addon.manifest.id).bind(lambda keys: keys.write(entry, held.values or {})).map(lambda _: None))
        )

    silent = without_outputs(release)
    with bpy.context.temp_override(scene=scene):
        return (
            state_rasters(release, scene, addon.manifest.id, staging.rasters or (raster, raster))
            .bind(lambda _: Ok(None) if pixels is None else build_preview_input(addon, pixels).bind(lambda group: add_effect(scene, group, scope=release)).map(lambda _: None))
            .bind(lambda _: accumulated(silent(held.group).bind(lambda tree: add_effect(scene, tree, scope=release)).bind(lambda entry: copied(held, entry)) for held in staging.entries))
            .bind(lambda _: staging.place(release, addon, staging.source, scene) if staging.place is not None else Ok(None))
        )


def build_preview_input(addon: Addon, pixels: NDArray[numpy.float32], /) -> Outcome[bpy.types.NodeTree]:
    """Returns the group reading pixels through a runtime image."""
    height, width, _ = pixels.shape
    settings = ImageSettings(colorspace=bpy.data.colorspace.working_space, alpha_mode="PREMUL")

    def new_image() -> Outcome[bpy.types.Image]:
        return bpy_call(INPUT_IMAGE.key, bpy.data.images.new, "Preview Input", width=width, height=height, alpha=True, float_buffer=True)

    def graphed(image: bpy.types.Image) -> Outcome[bpy.types.NodeTree]:
        source = Expr(kind=bpy.types.CompositorNodeImage, members={"image": IdName.of(image)}, socket="Image", socket_type=bpy.types.NodeSocketColor)
        face = Interface(outputs=(Socket(key="image", name="Image", kind=bpy.types.NodeSocketColor),))
        return (
            (Ok(None) if tuple(image.size) == (width, height) else bpy_call(INPUT_IMAGE.key, image.scale, width, height))
            .bind(lambda _: write_pixels(image, pixels))
            .bind(lambda _: NodeGroup.of(INPUT_GROUP.key, face, {"image": source}, bpy.types.CompositorNodeTree, name="Preview Input"))
            .bind(lambda group: msgspec.structs.replace(group, saved=Persistence.RUNTIME).install(addon.manifest.id))
        )

    return INPUT_IMAGE.acquire(addon.manifest.id, new_image, fill=lambda image: settings.apply(image).map(lambda _: image)).bind(graphed)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["RoutedEntry", "Staging"]

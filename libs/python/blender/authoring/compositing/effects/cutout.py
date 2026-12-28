"""Part a subject from a rough matte and exchange the light along its edge with another scene."""

from collections.abc import Mapping
from enum import auto
from functools import partial
from typing import Annotated, Final, final, override

import bpy
from expression import Error, Ok, Option
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.bindings.metal import Queue, Texture
from rasm.compositing.effects.declaration import Capture, CompositorEffect, EffectScale, Mix, Prepared, Stage, Start
from rasm.compositing.effects.drawn import backward_motion, Drawing, DrawnEffect, own_folder
from rasm.compositing.effects.graphs import GroupContext
from rasm.compositing.operations.coordinates import dimensions, PixelGrid, uv_mapped
from rasm.compositing.operations.motion import rate
from rasm.compositing.panels.fields import FilePath
from rasm.datablocks.ids.references import IdName
from rasm.datablocks.rna.enums import DescribedEnum
from rasm.nodes.expressions.values import combine_color, combine_xyz, Expr, Input, math, vector_math
from rasm.nodes.interfaces.sockets import Fixed
from rasm.nodes.settings.images import FileImage, image_texture
from rasm.rasters.files.buffers import rgba
from rasm.records.faults import combined, Fault, Outcome, present, Reason
from rasm.records.fields import Identifier, NonNegative, Unit
from rasm.render.files.nodes import output_ports, render_layer, render_layers
from rasm.render.view_layers.passes import CryptomatteKind, named_entities, PassRequest
from rasm.render.view_layers.selection import rendered_layers
from rasm.visual_effects.operations import Operation, Result

# --- [TYPES] ----------------------------------------------------------------------------


class MatteSource(DescribedEnum):
    """Where Blender finds the rough outline of the subject."""

    LAYER = auto(), "Coverage of the entering picture, or of a named view layer"
    MASK = auto(), "Blender mask at this frame, with its feather"
    OBJECT = auto(), "Object Cryptomatte of a view layer"
    MATERIAL = auto(), "Material Cryptomatte of a view layer"
    ASSET = auto(), "Cryptomatte of an object and its children"

    @property
    def entity(self) -> CryptomatteKind | None:
        """Kind of identity the render needs to keep."""
        return CryptomatteKind.__members__.get(self.name)


class CutoutOutput(DescribedEnum):
    """Picture the next effect receives."""

    CUTOUT = auto(), "Subject on transparency"
    COMPOSED = auto(), "Subject before the replacement picture, with the light along its edge exchanged"
    COVERAGE = auto(), "Refined matte in white on black"
    SUBJECT = auto(), "Estimated colors of the subject across the picture"
    BACKDROP = auto(), "Estimated colors of the original background"


@final
class Separation(msgspec.Struct, frozen=True, kw_only=True):
    """How the picture guides the matte and how the two sides share the light at its edge."""

    behind: Annotated[bool, msgspec.Meta(description="The matte marks the background, as a sky mask does")] = False
    reach: Annotated[
        float, msgspec.Meta(ge=0.0, le=0.25, description="How far loose hair reaches past the matte, in shares of the short side. Zero keeps the outline", extra={"usual": (0.01, 0.06)})
    ] = 0.03
    tolerance: Annotated[float, msgspec.Meta(ge=0.0001, le=1.0, description="Variation in light within each side of the edge, relative to the light around it", extra={"usual": (0.01, 0.1)})] = 0.02
    subject: Annotated[Unit, msgspec.Meta(description="Up to this share of background a pixel belongs entirely to the subject")] = 0.2
    backdrop: Annotated[Unit, msgspec.Meta(description="From this share of background a pixel belongs entirely to the backdrop")] = 0.8
    smoothness: Annotated[float, msgspec.Meta(ge=float(numpy.finfo(numpy.float32).tiny), description="Weight keeping colors even inside the outline", extra={"usual": (0.001, 0.02)})] = 0.005
    edge_weight: Annotated[NonNegative, msgspec.Meta(description="Added weight where coverage changes between neighbors", extra={"usual": (0.5, 2.0)})] = 1.0
    sweeps: Annotated[int, msgspec.Meta(ge=1, le=64, description="Rounds of color estimation at each resolution", extra={"usual": (1, 4)})] = 1
    spill: Annotated[Unit, msgspec.Meta(description="Share of the old background light to replace with the new one along the edge")] = 0.3
    spread: Annotated[float, msgspec.Meta(ge=0.0, le=0.25, description="How far the new light reaches into the subject, in shares of the short side", extra={"usual": (0.005, 0.05)})] = 0.015


@final
class Cutout(DrawnEffect, frozen=True, kw_only=True):
    """Cuts out a subject down to single hairs and trades the old background light at its edge for that of a new picture. A Mac draws new frames."""

    matte: Annotated[MatteSource, Fixed, msgspec.Meta(description="Source of the rough matte")] = MatteSource.LAYER
    name: Annotated[str, Fixed, msgspec.Meta(description="Name of the mask, object, material or asset")] = ""
    view_layer: Annotated[str, Fixed, msgspec.Meta(description="Layer to read. Leave empty for the entering picture's coverage or its render layer's Cryptomatte")] = ""
    output: Annotated[CutoutOutput, Fixed, msgspec.Meta(description="Picture to pass on")] = CutoutOutput.CUTOUT
    replacement: Annotated[FilePath | None, Fixed, msgspec.Meta(description="Picture behind the subject in the composed output")] = None
    separation: Separation = Separation()
    half_life: Annotated[NonNegative, Fixed, msgspec.Meta(description="Seconds for the influence of earlier mattes to halve as they follow motion. Zero takes each frame alone")] = 0.0
    start: Annotated[int, Fixed, msgspec.Meta(description="First frame of a shot with a half life")] = 1

    @property
    @override
    def keeps(self) -> bool:
        return self.half_life > 0.0

    @override
    def started(self, frame: Input[float], /) -> Input[float]:
        return frame - (self.start - 1) if self.keeps else 1.0

    @property
    @override
    def requested(self) -> PassRequest | None:
        entity = self.matte.entity
        return None if entity is None else PassRequest(passes=entity.matte_passes.passes, layer=self.view_layer or None, precise=True)

    @property
    @override
    def capture(self) -> Capture:
        """Reads Blender's matte and the replacement under the same frame and view as the entering picture."""

        def pictures(context: GroupContext, entering: Expr) -> Outcome[Mapping[Identifier, Expr]]:
            if self.keeps and context.scene.frame_current < self.start:
                return Ok({})
            match self.output, self.replacement:
                case CutoutOutput.COMPOSED, None:
                    return Error(Fault.of(Reason.ABSENT, self.output, member="replacement picture"))
                case CutoutOutput.COMPOSED, str(path):
                    background = {"scene": covering(image_texture(FileImage(path=path)), entering)}
                case _:
                    background = {}
            return self._coverage(context, entering).map(lambda matte: {"matte": combine_color(matte, matte, matte), **background})

        return pictures

    def _coverage(self, context: GroupContext, entering: Expr) -> Outcome[Expr]:
        scene = context.scene
        match self.matte:
            case MatteSource.MASK:
                return present(bpy.data.masks, self.name or "mask", bpy.data.masks.get(self.name)).map(
                    lambda mask: Expr(kind=bpy.types.CompositorNodeMask, members={"mask": IdName.of(mask)}, socket="Mask")
                )
            case MatteSource.LAYER if not self.view_layer:
                return Ok(entering["Alpha"])
            case _:
                layers = tuple(layer.name for layer in rendered_layers(scene))
                name = self.view_layer or context.view_layer or next(iter(layers), "")
                if name not in layers:
                    return Error(Fault.of(Reason.ABSENT, scene, member=name or "rendered view layer"))
                return render_layers(scene, (name,), partial(self._rendered, scene)).map(lambda found: found[name])

    def _rendered(self, scene: bpy.types.Scene, layer: bpy.types.ViewLayer, node: bpy.types.CompositorNodeRLayers) -> Outcome[Expr]:
        entity = self.matte.entity
        if entity is None:
            return present(layer, "Alpha", output_ports(node).get("Alpha")).map(lambda port: render_layer(scene, layer.name).at(*port))
        source = f"{layer.name}.{entity.pass_name}"
        if f"{entity.pass_name}00" not in output_ports(node):
            return Error(Fault.of(Reason.ABSENT, layer, member=source))
        if "," in self.name or self.name.strip() != self.name:
            return Error(Fault.of(Reason.INVALID, self.name, f"{source} matte IDs split at commas and trim spaces"))
        if not any(name == self.name for name, _, _ in named_entities(layer, entity)):
            return Error(Fault.of(Reason.ABSENT, source, member=self.name or self.matte.name.lower()))
        return Ok(Expr(kind=bpy.types.CompositorNodeCryptomatteV2, members={"source": "RENDER", "scene": IdName.of(scene), "layer_name": source, "matte_id": self.name}, socket="Matte"))

    @override
    def prepare(self, stage: Stage, /) -> Outcome[Option[Prepared]]:
        """Names a layer without an outline before looking for stored frames. A transparent render has one even where its subject fills the frame."""
        if self.matte is MatteSource.LAYER and not stage.scene.render.film_transparent and (matte := stage.pictures.get("matte")) is not None and numpy.all(matte[..., 0] >= 1.0):
            layer = self.view_layer or stage.layer or next((held.name for held in rendered_layers(stage.scene)), stage.name)
            return Error(Fault.of(Reason.ABSENT, layer, member="layer matte"))
        return super().prepare(stage)

    @override
    def drawing(self, stage: Stage, picture: NDArray[numpy.float32], before: NDArray[numpy.float32] | None, queue: Queue, /) -> Outcome[Drawing]:
        """Fits the matte in scene light, carrying coverage along the motion of a shot."""
        rows, columns, _ = picture.shape
        size, interval = (columns, rows), stage.scene.frame_step / rate(stage.scene)
        background = stage.pictures.get("scene")

        def drawn(light: Texture, matte: Texture, scene: Texture | None, previous: Texture | None) -> Drawing:
            inputs: dict[str, Texture | Result] = {"picture": light, "matte": matte, **({"scene": scene} if scene is not None else {})}
            record: dict[str, object] = {**msgspec.structs.asdict(self.separation), "half_life": self.half_life, "interval": interval}
            if previous is not None:
                inputs["motion"], record["motion"] = backward_motion(size, interval, previous, light)
            operation = Operation(name="imaging_foreground", record=record, size=size, inputs=inputs, outputs=(self.output.name.lower(),))
            return Drawing(operation=operation, finished=rgba)

        return combined(
            queue.upload(picture), queue.upload(stage.pictures["matte"][..., 0]), Ok(None) if background is None else queue.upload(background), Ok(None) if before is None else queue.upload(before)
        ).map(drawn)


# --- [OPERATIONS] -----------------------------------------------------------------------


def covering(image: Expr, frame: Expr) -> Expr:
    """Lays an image over the whole frame in its own proportions, middle on middle, and cuts what stands past it."""
    share = vector_math("DIVIDE", dimensions(frame), dimensions(image))
    greater = math("MAXIMUM", share["X"], share["Y"])
    centered = vector_math("SUBTRACT", PixelGrid.of(frame).base, (0.5, 0.5, 0.0))
    place = vector_math("MULTIPLY_ADD", centered, combine_xyz(share["X"] / greater, share["Y"] / greater, 1.0), (0.5, 0.5, 0.0))
    return uv_mapped(image, place, extension=("Extend", "Extend"))


# --- [COMPOSITION] ----------------------------------------------------------------------


cutout: Final = CompositorEffect(
    Cutout,
    category="Filter",
    mix=Mix.RESULT,
    scale=EffectScale.FINE,
    source=lambda scene: msgspec.structs.replace(own_folder(Cutout)(scene), start=scene.frame_start),
    starts=(
        Start(name="Matte as Given", record=Cutout(separation=Separation(reach=0.0, spill=0.0))),
        Start(name="Loose Hair in a Clip", record=Cutout(half_life=0.067)),
        Start(name="Before Another Sky", record=Cutout(output=CutoutOutput.COMPOSED, separation=Separation(behind=True, reach=0.0, spread=0.01))),
    ),
    synonyms=("cut-out", "foreground", "mask", "cryptomatte", "hair", "spill", "replace background"),
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Cutout", "CutoutOutput", "MatteSource", "Separation", "cutout"]

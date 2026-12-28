"""Dither hiding the steps of an 8 or 10-bit file: blue noise in the picture, or an error-diffused PNG beside each float frame."""

from collections.abc import Mapping
from enum import auto
from functools import partial
from pathlib import Path
from typing import Annotated, Final, override

import bpy
from expression import Ok, Some
import msgspec
import numpy
import OpenImageIO
import PyOpenColorIO

from rasm.addons.addon import Addon
from rasm.compositing.color.transforms import space_item
from rasm.compositing.effects.color.display import displayed_frame
from rasm.compositing.effects.declaration import CompositorEffect, CompositorRecord, DerivedInputs, EffectScale, Mix
from rasm.compositing.effects.entries import placed_effects, PlacedEffect
from rasm.compositing.effects.graphs import GraphInputs
from rasm.compositing.effects.scene_settings import Holds
from rasm.compositing.operations.coordinates import dimensions, PixelGrid, uv_mapped
from rasm.datablocks.ids.ownership import Ownership, Persistence
from rasm.datablocks.rna.enums import DescribedEnum
from rasm.datablocks.rna.values import Value
from rasm.datablocks.snapshots.records import Snapshot
from rasm.image_data.generated import GeneratedImage
from rasm.image_data.settings import ImageSettings
from rasm.nodes.expressions.conditions import menu_switch, switch
from rasm.nodes.expressions.values import clamp, Expr, Input, mix, vector_math
from rasm.nodes.interfaces.sockets import Fixed, Socket
from rasm.nodes.settings.images import image_texture
from rasm.rasters.files.buffers import blue_noise_tpdf, Coding, Depth, IntegerDepth
from rasm.rasters.files.formats import Format, Storage
from rasm.rasters.files.images import ImageFile, read_file
from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.records.hashes import content_hash
from rasm.render.capture.results import Finish
from rasm.render.compositor_effects import Enabled
from rasm.render.files.written import Written
from rasm.render.formats import OutputFormat
from rasm.render.view_layers.passes import PassRequest
from rasm.render_jobs.outputs import Output

# --- [VALUES] ---------------------------------------------------------------------------

STEP: Final = Socket(key="step", kind=bpy.types.NodeSocketFloat, description="Output code step")
STRAIGHT: Final = Socket(key="straight", kind=bpy.types.NodeSocketBool, description="Whether the writer rounds straight color")
TILE: Final = Ownership(kind=bpy.types.Image, key="dither_tile", persistence=Persistence.USED)

# --- [TYPES] ----------------------------------------------------------------------------


class DitherMethod(DescribedEnum):
    """How the steps are hidden."""

    BLUE_NOISE = auto(), "Fine noise of one output step, added to the picture"
    DIFFUSED = auto(), "Floyd-Steinberg diffusion of a PNG copy, written beside each EXR frame while the picture stays as it is"


class CopyDepth(DescribedEnum):
    """Channel depth of the diffused copy."""

    UINT8 = auto(), "8 bits per channel"
    UINT16 = auto(), "16 bits per channel"

    @property
    def stored(self) -> IntegerDepth:
        """Depth the file stores."""
        return Depth.UINT8 if self is CopyDepth.UINT8 else Depth.UINT16


class Dither(CompositorRecord, frozen=True, kw_only=True):
    """Hides the steps smooth gradients show in an 8 or 10-bit file."""

    method: Input[DitherMethod] = DitherMethod.BLUE_NOISE
    copy_depth: Annotated[CopyDepth, Fixed, msgspec.Meta(description="Channel depth of the diffused PNG copy")] = CopyDepth.UINT8

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Adds triangular blue noise of one output step, which narrows to nothing at black and white."""
        source, step = inputs.color, inputs.input(STEP)

        def noised(data: str) -> Expr:
            tile = image_texture(
                GeneratedImage(
                    ownership=TILE,
                    content=content_hash(Dither, Coding.BLUE_NOISE.name, providers=(OpenImageIO,)),
                    name="Blue Noise Tile",
                    pixels=lambda: Ok(Some(blue_noise_tpdf())),
                    settings=ImageSettings(colorspace=data),
                )
            )
            uv = vector_math("ADD", vector_math("DIVIDE", PixelGrid.of(source).point, dimensions(tile)), (0.0, 0.0, 1.0))
            noise = uv_mapped(tile, uv, interpolation="Nearest", extension=("Repeat", "Repeat"))
            weight = switch(inputs.input(STRAIGHT), 1.0, source["Alpha"])
            value = vector_math("DIVIDE", source, weight)
            room = clamp(vector_math("DIVIDE", vector_math("MINIMUM", value, vector_math("SUBTRACT", (1.0, 1.0, 1.0), value)), step * 0.5))
            dithered = mix(1.0, source, vector_math("SCALE", vector_math("MULTIPLY", room, noise), step * weight), blend="ADD")
            return menu_switch(self.method, {DitherMethod.BLUE_NOISE: dithered, DitherMethod.DIFFUSED: source})

        return space_item(inputs.config, PyOpenColorIO.ROLE_DATA).map(noised)

    requested = PassRequest(precise=True)


# --- [OPERATIONS] -----------------------------------------------------------------------


def output_codes(placed: PlacedEffect, /) -> Outcome[Mapping[Identifier, Value]]:
    """Reads the output code step and whether the writer rounds straight color from the scene's output format."""
    written = OutputFormat.stored(placed.scene.render.image_settings)
    return Ok({STEP.key: written.code_step, STRAIGHT.key: written.rounds_straight})


def write_diffused_copy(scene: bpy.types.Scene, file: Written, addon: Addon) -> Outcome[None]:
    """Writes the formed camera frame as an error-diffused PNG beside a float frame, when a Dither entry of the scene asks for one."""

    def written(depth: IntegerDepth, extension: str) -> Outcome[None]:
        config, path = PyOpenColorIO.GetCurrentConfig(), Path(file.path)
        target = path.with_suffix(extension) if scene.render.use_file_extension else Path(f"{path}{extension}")

        def cropped(source: ImageFile, window: OpenImageIO.ROI) -> Outcome[ImageFile]:
            header = OpenImageIO.ImageSpec(source.header)
            dx, dy = header.full_x, header.full_y
            header.roi_full = OpenImageIO.ROI(window.xbegin + dx, window.xend + dx, window.ybegin + dy, window.yend + dy, header.full_z, header.full_z + header.full_depth)
            return msgspec.structs.replace(source, header=header).display_pixels().map(lambda values: msgspec.structs.replace(source, pixels=values))

        def diffused(image: ImageFile) -> Outcome[None]:
            match image.pixels.shape[-1]:
                case 1:
                    colors = numpy.repeat(image.pixels, 3, axis=-1)
                case 2:
                    colors = image.rgba()
                case _:
                    colors = image.pixels
            return (
                displayed_frame(addon, scene, colors, image.colorspace, config)
                .bind(
                    lambda shown: msgspec.structs.replace(image, pixels=shown.pixels, colorspace=shown.colorspace).written(
                        target, Storage(depth=depth, coding=Coding.DIFFUSED), addon.manifest.stamp, config
                    )
                )
                .map(lambda _: None)
            )

        def displayed(source: ImageFile) -> Outcome[ImageFile]:
            window = file.display.filter(lambda held: (held.height, held.width) != source.pixels.shape[:2])
            return window.map(partial(cropped, source)).default_value(Ok(source))

        return read_file(path, config).bind(displayed).bind(diffused)

    def copied(found: tuple[Dither, ...]) -> Outcome[None]:
        match tuple(held.copy_depth.stored for held in found if held.method is DitherMethod.DIFFUSED):
            case (depth, *_) if scene.render.use_compositing:
                suffix = Format.writer("png").map(lambda row: row.suffixes[0]).to_result_with(partial(Fault.of, Reason.ABSENT, "OpenImageIO writers", member="png"))
                return suffix.bind(partial(written, depth))
            case _:
                return Ok(None)

    found = accumulated(held.read() for held in placed_effects(scene, dither, addon.manifest.id))
    return found.map(lambda held: tuple(entry.record for entry in held if entry.enables is not None and Enabled.RENDER in entry.enables)).bind(copied)


# --- [COMPOSITION] ----------------------------------------------------------------------

dither: Final = CompositorEffect(
    Dither,
    category="Utilities",
    mix=Mix.RESULT,
    scale=EffectScale.FINE,
    synonyms=("dithering", "blue noise", "banding", "deband", "quantization", "error diffusion", "floyd steinberg", "8-bit"),
    derives=(
        DerivedInputs(
            of=output_codes,
            sockets=(STEP, STRAIGHT),
            reads=tuple((bpy.types.ImageFormatSettings, bpy.types.ImageFormatSettings.bl_rna.properties[name]) for name in ("media_type", "file_format", "color_depth", "color_mode")),
        ),
    ),
    holds=Holds(scene=Snapshot.of(bpy.types.Scene, {"render.dither_intensity": 0.0})),
    registers=(TILE,),
)
diffuse: Final = Finish(run=write_diffused_copy, outputs=frozenset({Output.PREVIEW}), formats=frozenset({"OPEN_EXR"}), depths=frozenset({Depth.HALF, Depth.FLOAT}))

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["CopyDepth", "Dither", "DitherMethod", "diffuse", "dither"]

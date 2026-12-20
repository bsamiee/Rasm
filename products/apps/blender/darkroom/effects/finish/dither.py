"""Output dither: triangular blue-noise offsets at the output code step, or a Floyd-Steinberg diffused PNG copy beside each written float frame."""

from collections.abc import Mapping
from enum import auto, Enum
from functools import partial
from pathlib import Path
from types import MappingProxyType
from typing import Annotated, Final, get_args, override

import bpy
from expression import Ok, Some
import msgspec
import numpy
import OpenImageIO
import PyOpenColorIO

from rasm.addons.lifecycle.identity import Identity
from rasm.addons.settings.attachments import Attachment
from rasm.compositing.color.transforms import space_item
from rasm.compositing.effects.graph_inputs import GraphInputs
from rasm.compositing.effects.holds import Holds
from rasm.compositing.effects.inputs import captured, chosen, CompositorOwner, DerivedInputs, valued
from rasm.compositing.effects.installation import CompositorEffect, precise
from rasm.compositing.effects.records import CompositorRecord, EffectScale, Mix
from rasm.compositing.operations.coordinates import dimensions, PixelGrid, uv_mapped
from rasm.datablocks.ids.marks import Key
from rasm.datablocks.ids.ownership import Ownership, Saved
from rasm.datablocks.rna.enums import choices
from rasm.datablocks.rna.values import Value
from rasm.datablocks.snapshots.records import Snapshot
from rasm.image_data.sources.tags import Tag
from rasm.nodes.controls.images import Generated
from rasm.nodes.expressions.choices import switched
from rasm.nodes.expressions.terms import Expr, mixed, vector
from rasm.nodes.interfaces.declarations import Interface
from rasm.nodes.interfaces.menus import MenuItem, MenuItems
from rasm.nodes.interfaces.ports import Socket
from rasm.rasters.files.buffers import blue_noise_tpdf, Coding, Depth, IntegerDepth
from rasm.rasters.files.formats import Format, Storage
from rasm.rasters.files.images import ImageFile, read_file
from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.stores import content_hash
from rasm.render_jobs.outputs import Output
from rasm.render_outputs.files.receipts import Written
from rasm.render_outputs.formats.images import code_step, rounds_straight
from rasm.render_sessions.capture.results import Finish

from ..formation.display import displayed_frame

# --- [TYPES] ----------------------------------------------------------------------------


class Method(Enum):
    """Triangular blue-noise offsets of one output code step, or Floyd-Steinberg diffusion of a whole-frame copy."""

    BLUE_NOISE = auto()
    DIFFUSED = auto()


# --- [CONSTANTS] ------------------------------------------------------------------------

METHOD: Final = Socket(
    key="method", kind=bpy.types.NodeSocketMenu, description="Blue-noise dither or whole-frame error diffusion", default_value=MenuItem.of(Method.BLUE_NOISE).name, items=MenuItems.of(Method).items
)
STEP: Final = Socket(key="step", kind=bpy.types.NodeSocketFloat, description="Output code step")
STRAIGHT: Final = Socket(key="straight", kind=bpy.types.NodeSocketBool, description="Whether the writer rounds straight color")
COPY_DEPTHS: Final[Mapping[str, IntegerDepth]] = MappingProxyType({f"BIT_{depth.bits}": depth for depth in get_args(IntegerDepth.__value__)})
TILE: Final = Ownership(kind=bpy.types.Image, key="dither_tile", saved=Saved.USED)

# --- [MODELS] ---------------------------------------------------------------------------


class Dither(CompositorRecord, frozen=True, kw_only=True):
    """Blue-noise dither of the output codes, or whole-frame error diffusion of a PNG copy."""

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        """Adds triangular blue-noise offsets of one code step as the last display step, passing the source under diffusion.

        Args:
            shell: Associated display image, method menu, code grid, and config.

        Returns:
            Selected image, or the data space fault.
        """
        source, step, straight = shell.color, shell.input(STEP), shell.input(STRAIGHT)

        def built(data: str) -> Expr:
            generated = Generated(
                ownership=TILE,
                content=content_hash(Dither, Coding.BLUE_NOISE.name, providers=(OpenImageIO,)),
                name="Blue Noise Tile",
                plane=lambda: Ok(Some(blue_noise_tpdf())),
                tag=Tag(space=Some(data)),
            )
            tile = Expr(kind=bpy.types.CompositorNodeImage, content=Some(generated), socket="Image", socket_type=bpy.types.NodeSocketColor)
            tpdf = uv_mapped(tile, vector("ADD", vector("DIVIDE", PixelGrid.of(source).point, dimensions(tile)), (0.0, 0.0, 1.0)), interpolation="Nearest", extension=("Repeat", "Repeat"))
            weight = switched(straight, 1.0, source["Alpha"])
            value = vector("DIVIDE", source, weight)
            nearest = vector("MINIMUM", value, vector("SUBTRACT", (1.0, 1.0, 1.0), value))
            ends = vector("MINIMUM", vector("MAXIMUM", vector("DIVIDE", nearest, step * 0.5), (0.0, 0.0, 0.0)), (1.0, 1.0, 1.0))
            triangular = vector("MULTIPLY", ends, tpdf).keyed("triangular")
            added = mixed(1.0, source, vector("SCALE", triangular, step * weight), blend="ADD")
            return shell.menu(METHOD, cases={MenuItem.of(Method.BLUE_NOISE): added, MenuItem.of(Method.DIFFUSED): source})

        return space_item(shell.config, PyOpenColorIO.ROLE_DATA).map(built)

    requested = staticmethod(precise)


class DiffusedCopy(bpy.types.PropertyGroup):
    """PNG copy written beside each float frame a diffusing dither entry renders."""

    depth: Annotated[
        str,
        bpy.props.EnumProperty(
            name="Copy Depth",
            description="Channel depth of diffused PNG copy",
            items=choices((name, bpy.path.display_name(name.lower()), "") for name in COPY_DEPTHS),
            default=f"BIT_{Depth.UINT8.bits}",
        ),
    ]


# --- [OPERATIONS] -----------------------------------------------------------------------


def coded(_identity: Identity, scene: bpy.types.Scene, _entry: CompositorOwner) -> Outcome[Mapping[Key, Value]]:
    """Reads the output code step and whether the writer rounds straight color from the scene's output format."""
    settings = scene.render.image_settings
    return Ok({STEP.key: code_step(settings), STRAIGHT.key: rounds_straight(settings)})


def copied(scene: bpy.types.Scene, file: Written, identity: Identity) -> Outcome[None]:
    """Writes the formed camera frame as an error-diffused PNG beside the float master."""

    def write(settings: DiffusedCopy, extension: str) -> Outcome[None]:
        config, path = PyOpenColorIO.GetCurrentConfig(), Path(file.path)
        target = path.with_suffix(extension) if scene.render.use_file_extension else Path(f"{path}{extension}")
        storage = Storage(depth=COPY_DEPTHS[settings.depth], coding=Coding.DIFFUSED)

        def displayed(source: ImageFile) -> Outcome[None]:
            def cropped(window: OpenImageIO.ROI) -> Outcome[ImageFile]:
                header = OpenImageIO.ImageSpec(source.header)
                dx, dy = header.full_x, header.full_y
                header.roi_full = OpenImageIO.ROI(window.xbegin + dx, window.xend + dx, window.ybegin + dy, window.yend + dy, header.full_z, header.full_z + header.full_depth)
                return msgspec.structs.replace(source, header=header).display_pixels().map(lambda values: msgspec.structs.replace(source, pixels=values))

            def formed(image: ImageFile) -> Outcome[None]:
                plane = image.pixels
                match plane.shape[-1]:
                    case 1:
                        colors = numpy.repeat(plane, 3, axis=-1)
                    case 2:
                        colors = image.rgba()
                    case _:
                        colors = plane
                return (
                    displayed_frame(identity, scene, colors, image.colorspace, config)
                    .bind(lambda shown: msgspec.structs.replace(image, pixels=shown.pixels, colorspace=shown.colorspace).written(target, storage, identity.manifest.stamp, config))
                    .map(lambda _: None)
                )

            return file.display.filter(lambda window: (window.height, window.width) != source.pixels.shape[:2]).map(cropped).default_value(Ok(source)).bind(formed)

        return read_file(path, config).bind(displayed)

    diffusing = accumulated(
        captured(identity, entry).map(valued).bind(lambda values: chosen(values, Method, METHOD)).map(lambda method: method is Method.DIFFUSED)
        for entry in dither.entries(identity, scene)
        if entry.enable_for_render
    )

    def copy(settings: DiffusedCopy) -> Outcome[None]:
        return Format.writer("png").map(lambda row: row.suffixes[0]).to_result_with(partial(Fault.of, Reason.ABSENT, "OpenImageIO writers", member="png")).bind(partial(write, settings))

    return diffusing.bind(lambda found: COPY.read(identity, scene).bind(copy) if scene.render.use_compositing and any(found) else Ok(None))


# --- [COMPOSITION] ----------------------------------------------------------------------

COPY: Final = Attachment(key="diffusion", form=DiffusedCopy, owner=bpy.types.Scene)
dither: Final = CompositorEffect(
    Dither,
    interface=Interface(inputs=(METHOD,)),
    mix=Mix.RESULT,
    scale=EffectScale.FINE,
    synonyms=("dither", "dithering", "blue noise", "banding", "deband", "quantization", "error diffusion", "floyd steinberg", "8-bit"),
    derives=(
        DerivedInputs(
            of=coded,
            sockets=(STEP, STRAIGHT),
            reads=tuple((bpy.types.ImageFormatSettings, bpy.types.ImageFormatSettings.bl_rna.properties[name]) for name in ("media_type", "file_format", "color_depth", "color_mode")),
        ),
    ),
    holds=Holds(scene=Snapshot.of(bpy.types.Scene, {("render", "dither_intensity"): 0.0})),
    registers=(TILE, COPY),
)
diffuse: Final = Finish(run=copied, outputs=frozenset({Output.PREVIEW}), formats=frozenset({"OPEN_EXR"}), depths=frozenset({Depth.HALF, Depth.FLOAT}))

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["diffuse", "dither"]

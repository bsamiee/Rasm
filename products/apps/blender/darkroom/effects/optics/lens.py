"""Lens optics of the frame: variable-radius bokeh through the iris, GPU FFT aperture PSF convolution, circular radial distortion with ST map export, lateral spectral aberration with axial iris defocus, and highlight-protected edge falloff."""

from collections.abc import Mapping
from enum import auto, Enum
from functools import partial
from math import pi
import sys
from typing import Annotated, Final, override

import bpy
from expression import Error, Ok, option, Some, try_downcast
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.blender.commands.invocations import Save
from rasm.blender.commands.operators import Answer, Call, Done, Operator, Unchanged
from rasm.blender.data.ids.images import Tag
from rasm.blender.data.ids.ownership import Ownership, Saved
from rasm.blender.data.lifecycle.identity import Key
from rasm.blender.data.rna.descriptors import Value
from rasm.blender.data.rna.paths import rooted
from rasm.blender.data.rna.snapshots import Snapshot
from rasm.blender.nodes.content import Generated
from rasm.blender.nodes.expressions import EXPRESSIONS
from rasm.blender.nodes.interface import Interface, InterfacePanel, item_key, Socket
from rasm.blender.nodes.items import MenuItem, MenuItems
from rasm.blender.nodes.terms import Component, Expr, math, mixed, rgba, switched, vector, where
from rasm.blender.render.compositor.color_ops import with_alpha
from rasm.blender.render.compositor.coordinates import Border, BORDERS, extended, shorter
from rasm.blender.render.compositor.effects import CompositorEffect, CompositorRecord, depth_precise, EffectScale, Mix
from rasm.blender.render.compositor.entries import Named
from rasm.blender.render.compositor.filters import convolve_psf
from rasm.blender.render.compositor.holds import Holds
from rasm.blender.render.compositor.inputs import captured, chosen, entered, FRAME_METERS, GraphInputs, path_key, value, valued
from rasm.blender.render.compositor.masks import BOX_ITEM, edge, ELLIPSE_ITEM, SHAPE
from rasm.blender.render.compositor.optics import chief_ray, confusion, IRIS, iris, radial
from rasm.blender.render.compositor.shapes import box, ellipse, turned
from rasm.blender.render.outputs.framing import FrameSize, Whole
from rasm.imaging.files.formats import Storage
from rasm.imaging.files.images import ImageFile
from rasm.imaging.geometry.frames import Raster, StMap
from rasm.imaging.geometry.lenses import Aperture, Radial
from rasm.records.faults import Fault, joined, Outcome, paired, Reason
from rasm.records.fields import NonNegative
from rasm.records.stores import content_hash

# --- [TYPES] ----------------------------------------------------------------------------

type Coefficient = Annotated[float, msgspec.Meta(gt=-1.0, le=sys.float_info.max, description="Barrel above 0, pincushion below 0")]


class Direction(Enum):
    """Distort a rectilinear image, or undistort a lens image."""

    DISTORT = auto()
    UNDISTORT = auto()


# --- [CONSTANTS] ------------------------------------------------------------------------

# --- [DEFOCUS]

F_STOP: Final = Socket(key="f_stop", name="F-Stop", kind=bpy.types.NodeSocketFloat, description="Focal length over aperture diameter", min_value=0.0, default_value=2.8)
ELLIPSE_CENTER: Final = Socket(key="center", kind=bpy.types.NodeSocketVector2D, description="Sharp ellipse center", default_value=(0.5, 0.5))
ELLIPSE_ANGLE: Final = Socket(key="angle", kind=bpy.types.NodeSocketFloatAngle, description="Ellipse turn from horizontal", min_value=-pi / 2.0, max_value=pi / 2.0)
ELLIPSE_SIZE: Final = Socket(key="size", kind=bpy.types.NodeSocketVector2D, description="Ellipse half extents along rotated axes", min_value=0.0, default_value=(0.4, 0.4))
ELLIPSE_FEATHER: Final = Socket(key="feather", kind=bpy.types.NodeSocketFloat, description="Outward distance to full defocus", min_value=0.0, default_value=0.2)
BAND_CENTER: Final = Socket(key="center", kind=bpy.types.NodeSocketVector2D, description="Point sharp band passes through", default_value=(0.5, 0.5))
BAND_ANGLE: Final = Socket(key="angle", kind=bpy.types.NodeSocketFloatAngle, description="Band turn from horizontal", min_value=-pi / 2.0, max_value=pi / 2.0)
BAND_WIDTH: Final = Socket(key="width", kind=bpy.types.NodeSocketFloat, description="Sharp band width", min_value=0.0, default_value=0.16875)
BAND_FEATHER: Final = Socket(key="feather", kind=bpy.types.NodeSocketFloat, description="Outward distance to full defocus", min_value=0.0, default_value=0.140625)
DEPTH_OF_FIELD: Final = InterfacePanel.of("depth_of_field", Interface(inputs=(F_STOP,)), description="Thin-lens circle of confusion from camera and depth pass")
RADIAL: Final = InterfacePanel.of("radial", Interface(inputs=(ELLIPSE_CENTER, ELLIPSE_ANGLE, ELLIPSE_SIZE, ELLIPSE_FEATHER)), description="Defocus growing quadratically beyond a sharp ellipse")
TILT_SHIFT: Final = InterfacePanel.of("tilt_shift", Interface(inputs=(BAND_CENTER, BAND_ANGLE, BAND_WIDTH, BAND_FEATHER)), description="Defocus growing linearly beyond a tilted sharp band")
FOCI: Final = Interface(panels=(DEPTH_OF_FIELD, RADIAL, TILT_SHIFT))
FOCUS: Final = Socket(key="focus", kind=bpy.types.NodeSocketMenu, description="Bokeh size source", default_value=DEPTH_OF_FIELD.title, items=FOCI.menu.items)
MAX_BLUR: Final = Socket(key="max_blur", kind=bpy.types.NodeSocketFloat, description="Largest bokeh radius", min_value=0.0, default_value=0.02)
FRINGE: Final = Socket(key="fringe", kind=bpy.types.NodeSocketFloat, description="Bokeh rim color shift, toward blue above 0", min_value=-1.0, max_value=1.0)
PSF_KERNELS: Final = Ownership(kind=bpy.types.Image, key="aperture_psf_kernel", saved=Saved.USED)
PSF_MIX: Final = Socket(key="mix", kind=bpy.types.NodeSocketFloatFactor, description="Aperture PSF mix share", default_value=1.0)

# --- [DISTORTION]

DISTORTION: Final = Socket.of("distortion", Coefficient, 0.05).value
FIT: Final = Socket(key="fit", kind=bpy.types.NodeSocketBool, description="Barrel fit to frame corners")
DIRECTION: Final = Socket(
    key="direction", kind=bpy.types.NodeSocketMenu, description="Distort rectilinear or undistort lens image", default_value=MenuItem.of(Direction.DISTORT).name, items=MenuItems.of(Direction).items
)
EXTENSION: Final = Socket(key="extension", kind=bpy.types.NodeSocketMenu, description="Source sampling past frame edges", default_value=MenuItem.of(Border.BLACK).name, items=BORDERS.items)
DISPERSION: Final = Socket(key="dispersion", kind=bpy.types.NodeSocketFloat, description="Image height spread from red to blue", min_value=0.0, default_value=0.05)
AXIAL: Final = Socket(key="axial", kind=bpy.types.NodeSocketFloat, description="Blue defocus radius, red at half and green in focus", min_value=0.0)
SPECTRAL_EXTENSION: Final = msgspec.structs.replace(EXTENSION, default_value=MenuItem.of(Border.CLAMP).name)

# --- [VIGNETTE]

NATURAL: Final = MenuItem(name="Natural", description="Relative illumination as fourth power of chief-ray cosine")
SHAPE_OUTLINE, SHAPE_POSITION, SHAPE_SIZE, SHAPE_ROTATION, SHAPE_FEATHER = SHAPE.defaulted({SHAPE.inputs[2].key: (0.8, 0.45), SHAPE.inputs[4].key: 0.2}).inputs
SHAPE_ROUNDNESS: Final = Socket(key="roundness", kind=bpy.types.NodeSocketFloatFactor, description="Corner roundness of a box outline", default_value=0.0)
SHAPE_COLOR: Final = Socket(key="color", kind=bpy.types.NodeSocketColor, description="Scene-linear color outside shape", default_value=(0.0, 0.0, 0.0, 1.0))
SHAPED: Final = InterfacePanel.of(
    "shaped",
    Interface(inputs=(SHAPE_OUTLINE, SHAPE_POSITION, SHAPE_SIZE, SHAPE_ROTATION, SHAPE_ROUNDNESS, SHAPE_FEATHER, SHAPE_COLOR)),
    description="Light kept inside a feathered box or elliptical outline, falling to a color outside",
)
FALLOFF: Final = Socket(key="falloff", kind=bpy.types.NodeSocketMenu, description="Lens falloff or drawn outline", default_value=NATURAL.name, items=(NATURAL, SHAPED.item))
VIGNETTE_AMOUNT: Final = Socket(key="amount", kind=bpy.types.NodeSocketFloatFactor, description="Vignette pull strength toward the edge color", default_value=1.0)
VIGNETTE_HIGHLIGHTS: Final = Socket(key="highlights", kind=bpy.types.NodeSocketFloatFactor, description="Share of highlight detail protected from the vignette", default_value=0.0)

# --- [MODELS] ---------------------------------------------------------------------------


class Defocus(CompositorRecord, frozen=True, kw_only=True):
    """Variable-radius lens blur through the iris."""

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        """Gathers the stage input through the iris at the selected radius field."""
        read, at = shell.input, shell.space
        cap = read(MAX_BLUR)
        projected = confusion(shell.layer("Depth"), read(DEPTH_OF_FIELD, F_STOP), read(FRAME_METERS), cap)
        spread = Expr(kind=bpy.types.CompositorNodeBlur, inputs=(("Image", projected), ("Size", at.pixels(cap))), socket="Image")
        size = read(RADIAL, ELLIPSE_SIZE)
        local = turned(at, read(RADIAL, ELLIPSE_CENTER), read(RADIAL, ELLIPSE_ANGLE))
        curvature = math("DIVIDE", size["Y"] * math("MAXIMUM", vector("LENGTH", local / size) - 1.0, 0.0), read(RADIAL, ELLIPSE_FEATHER), clamp=True)
        across = abs(turned(at, read(TILT_SHIFT, BAND_CENTER), read(TILT_SHIFT, BAND_ANGLE))["Y"])
        tilt = math("DIVIDE", math("MULTIPLY_ADD", read(TILT_SHIFT, BAND_WIDTH), -0.5, across), read(TILT_SHIFT, BAND_FEATHER), clamp=True)
        radius = shell.menu(FOCUS, cases={DEPTH_OF_FIELD.item: math("MINIMUM", spread, projected), RADIAL.item: curvature * curvature * cap, TILT_SHIFT.item: tilt * cap})
        bokeh = iris(read, shift=read(FRINGE))
        return Ok(
            Expr(
                kind=bpy.types.CompositorNodeBokehBlur,
                inputs=(("Image", shell.color), ("Bokeh", bokeh), ("Size", at.pixels(radius.keyed("select")))),
                socket="Image",
                socket_type=bpy.types.NodeSocketColor,
            )
        )

    requested = staticmethod(depth_precise)


class AperturePsf(CompositorRecord, frozen=True, kw_only=True):
    """Spatially invariant aperture point-spread blur through Blender 5.4 GPU FFT `CompositorNodeConvolve`."""

    aperture: Annotated[Aperture, msgspec.Meta(description="Bladed iris aperture")] = Aperture()
    radius: Annotated[NonNegative, msgspec.Meta(description="PSF circumradius over greater frame side")] = 0.006
    chromatic_shift: Annotated[float, msgspec.Meta(ge=-1.0, le=1.0, description="RGB PSF fringe shift, toward blue above 0")] = 0.0

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        """Convolves the stage input with `Aperture.psf_kernel` via `CompositorNodeConvolve` (`Float Kernel` achromatic, `Color Kernel` chromatic)."""

        def built(raster: Raster) -> Expr:
            radius_px = self.radius / float(raster.step[1])
            match self.aperture.obstruction >= 1.0 or radius_px <= 0.0:
                case True:
                    return shell.color
                case False:
                    content = content_hash(Aperture, self.aperture, radius_px, self.chromatic_shift, providers=(numpy,))
                    kernel = Generated(
                        ownership=PSF_KERNELS,
                        content=content,
                        name="Aperture PSF",
                        plane=lambda: Ok(self.aperture.psf_kernel(radius_px, chromatic_shift=self.chromatic_shift)),
                        tag=Tag(space=Some(PyOpenColorIO.ROLE_DATA)),
                    )
                    image = Expr(kind=bpy.types.CompositorNodeImage, content=Some(kernel), socket="Image", socket_type=bpy.types.NodeSocketColor).keyed(PSF_KERNELS.key)
                    chromatic = self.chromatic_shift != 0.0
                    convolved = convolve_psf(shell.color, image if chromatic else image["Red"], color=chromatic, normalize=False).keyed("aperture_psf")
                    return mixed(shell.input(PSF_MIX), shell.color, convolved)

        return shell.rasters.map(lambda pair: Ok(pair[0])).default_with(shell.camera).map(built)


class Distortion(CompositorRecord, frozen=True, kw_only=True):
    """Barrel or pincushion lens distortion with edge or corner framing."""

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        """Samples the stage input through the fitted lens map or its covered inverse."""
        frame, coefficient = shell.space, shell.input(DISTORTION)
        lens = Radial.fitted(coefficient, shell.input(FIT), shorter(frame.extent), EXPRESSIONS, aspect=1.0)
        positions = shell.menu(DIRECTION, cases={MenuItem.of(Direction.DISTORT): radial(frame, lens.to_rectilinear), MenuItem.of(Direction.UNDISTORT): radial(frame, lens.to_lens)})
        return Ok(extended(shell.color, frame.covered(positions), shell.input(EXTENSION), clipped=False))


class Aberration(CompositorRecord, frozen=True, kw_only=True):
    """Lateral spectral integration about green, then red and blue iris defocus."""

    samples: Annotated[int, msgspec.Meta(ge=2, description="Wavelengths integrated from red to blue")] = 8

    @property
    def spectrum(self) -> tuple[tuple[float, tuple[float, ...]], ...]:
        """Distortion coefficient per unit dispersion and channel-normalized midpoint wavelength weights of each sample."""
        across = 2.0 * (numpy.arange(self.samples, dtype=numpy.float64) + 0.5) / self.samples - 1.0
        weights = numpy.stack((numpy.maximum(-across, 0.0), 1.0 - numpy.abs(across), numpy.maximum(across, 0.0)), axis=-1)
        return tuple((float(coefficient), tuple(map(float, channels))) for coefficient, channels in zip(-0.25 * across, weights / weights.sum(axis=0)))

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        """Integrates the spectral lens maps, then gathers red and blue axial light through the iris."""
        frame, dispersion, border = shell.space, shell.input(DISPERSION), shell.input(SPECTRAL_EXTENSION)
        samples = tuple(
            (extended(shell.color, frame.covered(radial(frame, Radial(distortion=dispersion * factor, scale=1.0, aspect=1.0).to_rectilinear)), border, clipped=False), weight)
            for factor, weight in self.spectrum
        )
        colors = tuple(vector("MULTIPLY", sample, weight) for sample, weight in samples)
        alphas = tuple(sample["Alpha"] * (1.0 / self.samples) for sample, _ in samples)
        lateral = with_alpha(sum(colors[1:], colors[0]), sum(alphas[1:], alphas[0]))
        bokeh = iris(shell.input)

        def gathered(channel: Component, share: float) -> Expr:
            size = frame.pixels(shell.input(AXIAL) * share)
            return Expr(kind=bpy.types.CompositorNodeBokehBlur, inputs=(("Image", lateral[channel]), ("Bokeh", bokeh), ("Size", size)), socket="Image") if share > 0.0 else lateral[channel]

        return Ok(rgba(gathered("Red", 0.5), gathered("Green", 0.0), gathered("Blue", 1.0), lateral["Alpha"]))


class Vignette(CompositorRecord, frozen=True, kw_only=True):
    """Frame-edge falloff from camera chief rays or a feathered box or elliptical outline with highlight protection."""

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        """Mixes the stage input toward the pull color by the selected falloff weight, protecting bright highlights."""
        source = shell.color
        alpha = source["Alpha"]
        local = turned(shell.space, shell.input(SHAPED, SHAPE_POSITION), shell.input(SHAPED, SHAPE_ROTATION))
        size = shell.input(SHAPED, SHAPE_SIZE)
        width, height = size["X"] * 2.0, size["Y"] * 2.0
        distance = shell.menu(
            SHAPED,
            SHAPE_OUTLINE,
            cases={BOX_ITEM: box(local, width, height, shell.input(SHAPED, SHAPE_ROUNDNESS)).distance, ELLIPSE_ITEM: ellipse(local, width, height, math("ADD", 2.0, 0.0)).distance},
        )
        feather = shell.input(SHAPED, SHAPE_FEATHER)
        outline = where(shorter(size) > 0.0, edge(-distance - feather * 0.5, feather), 0.0)
        weight = shell.menu(FALLOFF, cases={NATURAL: chief_ray(source) ** 4.0, SHAPED.item: outline})
        peak = math("MAXIMUM", math("MAXIMUM", source["Red"], source["Green"]), source["Blue"])
        highlight_ramp = Expr(
            kind=bpy.types.ShaderNodeMapRange,
            inputs=(("Value", peak), ("From Min", 0.0), ("From Max", alpha), ("To Min", 0.0), ("To Max", 1.0)),
            members={"interpolation_type": "SMOOTHSTEP", "clamp": True},
            socket="Result",
        )
        highlights = shell.input(VIGNETTE_HIGHLIGHTS)
        protection = switched(highlights > 0.0, 0.0, where(alpha > 0.0, highlights * highlight_ramp, 0.0))
        keep = 1.0 - (1.0 - weight) * shell.input(VIGNETTE_AMOUNT) * (1.0 - protection)
        pull = switched(weight.at(SHAPED.title), (0.0, 0.0, 0.0, 1.0), shell.input(SHAPED, SHAPE_COLOR))
        return Ok(mixed(keep, with_alpha(pull, alpha, masked=True), source))


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [DEFOCUS]


def match_camera_iris(call: Call[Named]) -> Outcome[Answer]:
    """Set f-stop and iris from scene camera."""
    iris_key = partial(item_key, IRIS.key)

    def copied(camera: tuple[str, bpy.types.CameraDOFSettings], entry: bpy.types.SceneCompositorEffect) -> Outcome[Answer]:
        name, dof = camera
        stop, blades = dof.aperture_fstop, dof.aperture_blades
        common: dict[Key, Value] = {FOCUS.key: DEPTH_OF_FIELD.title, path_key(DEPTH_OF_FIELD, F_STOP): stop, iris_key(Aperture.rotation): dof.aperture_rotation}
        outline: dict[Key, Value] = {iris_key(Aperture.roundness): 1.0} if blades == 0 else {iris_key(Aperture.blades): blades, iris_key(Aperture.roundness): 0.0}
        written = entered(call.identity, entry, common | outline) if stop > 0.0 else Error(Fault.of(Reason.OUTSIDE, F_STOP.key, stop, member="positive f-numbers"))
        return written.map(lambda changed: Done(notes=(("INFO", f"Copied f-stop and iris from {name}"),)) if changed else Unchanged(reason=f"{entry.name} matches {name} f-stop and iris"))

    def matched(scene: bpy.types.Scene) -> Outcome[Answer]:
        camera = option.of_optional(scene.camera).bind(
            lambda held: option.of_optional(try_downcast(bpy.types.Camera, held.data)).bind(lambda data: option.of_optional(data.dof)).map(lambda dof: (held.name, dof))
        )
        return joined(copied, camera.to_result_with(partial(Fault.of, Reason.ABSENT, scene, member="camera")), defocus.named(call.identity, scene, call.properties.name))

    return rooted(bpy.types.Scene, call.context).bind(matched)


# --- [DISTORTION]


def export_st_map(call: Call[Named]) -> Outcome[Done]:
    """Write lens map as float OpenEXR data."""

    def baked(read: tuple[float, bool, Direction, Border], camera: Raster) -> Outcome[Done]:
        coefficient, fit, direction, border = read
        bounds, size = camera.bounds, (camera.shape[1], camera.shape[0])
        aspect = (bounds.right - bounds.left) / (bounds.top - bounds.bottom)
        smaller = min(aspect, 1.0) / max(aspect, 1.0)
        held = numpy.asarray(coefficient)
        lens = Radial.fitted(held, float(fit), smaller, numpy, aspect=aspect)
        forward = lens.to_rectilinear if direction is Direction.DISTORT else lens.to_lens

        def mapping(points: NDArray[numpy.float64]) -> NDArray[numpy.float64]:
            return numpy.stack(forward((points[..., 0], points[..., 1], points[..., 2]), numpy), axis=-1)

        plane = StMap.bake(*size, mapping, (border.wrap, border.wrap), source_size=size).plane
        return ImageFile(pixels=plane, colorspace=PyOpenColorIO.ROLE_DATA).written(call.paths[0], Storage(), {}, PyOpenColorIO.GetCurrentConfig()).map(lambda path: Done.wrote((path,)))

    def read(values: Mapping[Key, Value]) -> Outcome[tuple[float, bool, Direction, Border]]:
        return paired(value(values, Coefficient, DISTORTION), value(values, bool, FIT), chosen(values, Direction, DIRECTION), chosen(values, Border, EXTENSION))

    def ready(scene: bpy.types.Scene) -> Outcome[Done]:
        held = distortion.named(call.identity, scene, call.properties.name).bind(lambda entry: captured(call.identity, entry)).map(valued).bind(read)
        framing = FrameSize().bound(call.identity).map(lambda framed: framed.read(scene, Some(Whole()))).bind(lambda found: found.rendered()).map(lambda found: found[0].rasters(found[0])[1])
        return joined(baked, held, framing)

    return rooted(bpy.types.Scene, call.context).bind(ready)


# --- [COMPOSITION] ----------------------------------------------------------------------

defocus: Final = CompositorEffect(
    Defocus,
    interface=Interface(inputs=(FOCUS, MAX_BLUR, FRINGE), panels=(*FOCI.panels, IRIS)),
    mix=Mix.RESULT,
    scale=EffectScale.BROAD,
    synonyms=("blur", "depth of field", "dof", "bokeh", "tilt shift", "lens blur"),
    main=path_key(MAX_BLUR),
    usual=(0.005, 0.05),
    holds=Holds(cameras=Snapshot.of(bpy.types.Camera, {("dof", "use_dof"): False})),
    registers=(Operator(form=Named, run=match_camera_iris, icon=Some("CAMERA_DATA")),),
)
aperture_psf: Final = CompositorEffect(
    AperturePsf,
    interface=Interface(inputs=(PSF_MIX,)),
    mix=Mix.RESULT,
    scale=EffectScale.BROAD,
    synonyms=("psf", "aperture", "bokeh", "point spread", "convolve", "lens blur"),
    main=path_key(PSF_MIX),
    usual=(0.0, 1.0),
    registers=(PSF_KERNELS,),
)
distortion: Final = CompositorEffect(
    Distortion,
    interface=Interface(inputs=(DISTORTION, FIT, DIRECTION, EXTENSION)),
    mix=Mix.RESULT,
    scale=EffectScale.BROAD,
    synonyms=("barrel", "pincushion", "lens distortion", "undistort", "st map"),
    main=path_key(DISTORTION),
    usual=(-0.15, 0.15),
    registers=(Operator(form=Named, run=export_st_map, invoke=Some(Save[Named](extensions=lambda _: (".exr",))), options=frozenset()),),
)
aberration: Final = CompositorEffect(
    Aberration,
    interface=Interface(inputs=(DISPERSION, AXIAL, SPECTRAL_EXTENSION), panels=(IRIS,)),
    mix=Mix.RESULT,
    scale=EffectScale.BROAD,
    synonyms=("chromatic aberration", "color fringe", "purple fringe", "dispersion", "ca"),
    main=path_key(DISPERSION),
    usual=(0.0, 0.15),
)
vignette: Final = CompositorEffect(
    Vignette,
    interface=Interface(inputs=(FALLOFF, VIGNETTE_AMOUNT, VIGNETTE_HIGHLIGHTS), panels=(SHAPED,)),
    scale=EffectScale.BROAD,
    synonyms=("dark corners", "edge falloff", "frame", "vignetting"),
    main=path_key(VIGNETTE_AMOUNT),
    usual=(0.0, 1.0),
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "FALLOFF",
    "SHAPED",
    "SHAPE_FEATHER",
    "SHAPE_OUTLINE",
    "SHAPE_SIZE",
    "VIGNETTE_AMOUNT",
    "VIGNETTE_HIGHLIGHTS",
    "Aberration",
    "AperturePsf",
    "Defocus",
    "Distortion",
    "Vignette",
    "aberration",
    "aperture_psf",
    "defocus",
    "distortion",
    "vignette",
]

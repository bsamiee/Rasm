"""What a lens does to a picture: blur away from focus, distortion and color fringes with ST map export, and darkening toward the corners."""

from enum import auto
from functools import partial
from math import pi
import sys
from typing import Annotated, Final, override

import bpy
from expression import Error, Ok, option, try_downcast
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.addons.operators.files import SaveFile
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Cancelled, Finished, OperatorResult
from rasm.compositing.color.working_space import SceneColor
from rasm.compositing.effects.declaration import CompositorEffect, CompositorRecord, Mix, Start, stated
from rasm.compositing.effects.entries import PlacedEffect
from rasm.compositing.effects.graphs import GraphInputs
from rasm.compositing.effects.scene_settings import Holds
from rasm.compositing.operations.coordinates import Border, shorter, WarpSampling
from rasm.compositing.operations.filters import blurred, bokeh_blurred, iris_convolved
from rasm.compositing.operations.masks import edge, MaskOutline
from rasm.compositing.operations.optics import chief_ray, confusion, dispersed, Iris, lens_mapped
from rasm.compositing.operations.shapes import box, ellipse, turned
from rasm.compositing.panels.effect_commands import EffectForm
from rasm.datablocks.rna.enums import DescribedEnum
from rasm.datablocks.rna.structs import context_member
from rasm.datablocks.snapshots.records import Snapshot
from rasm.nodes.expressions import array_api
from rasm.nodes.expressions.conditions import menu_switch, switch, where
from rasm.nodes.expressions.textures import MapRange
from rasm.nodes.expressions.values import combine_color, Component, Expr, Input, math, mix, set_alpha, vector_math
from rasm.nodes.interfaces.controls import item_key
from rasm.nodes.interfaces.menus import MenuItem
from rasm.rasters.arithmetic import ARRAYS
from rasm.rasters.camera.lenses import Radial
from rasm.rasters.files.formats import Storage
from rasm.rasters.files.images import ImageFile
from rasm.rasters.frames import Raster, StMap
from rasm.records.faults import combined, Fault, Outcome, Reason
from rasm.records.fields import NonNegative, Unit
from rasm.render.resolution.regions import Framing, Whole
from rasm.render.view_layers.passes import PassRequest

# --- [TYPES] ----------------------------------------------------------------------------

# --- [DEFOCUS]


class FocusMode(DescribedEnum):
    """What decides how far each pixel is from focus."""

    DEPTH_OF_FIELD = auto(), "Distance from the focus of the scene camera, read from the depth pass"
    RADIAL = auto(), "Distance outside a sharp ellipse, growing slowly at first"
    TILT_SHIFT = auto(), "Distance from a sharp band across the frame"
    UNIFORM = auto(), "The same blur everywhere"


class DepthOfField(msgspec.Struct, frozen=True, kw_only=True):
    """Thin-lens circle of confusion through the scene camera."""

    f_stop: Annotated[Input[NonNegative], msgspec.Meta(description="Focal length over aperture diameter", extra={"usual": (1.2, 16.0)})] = 2.8


class RadialFocus(msgspec.Struct, frozen=True, kw_only=True):
    """Sharp ellipse with blur outside it."""

    center: Annotated[Input[tuple[float, float]], msgspec.Meta(description="Ellipse center in frame fractions")] = (0.5, 0.5)
    angle: Annotated[Input[float], msgspec.Meta(ge=-pi / 2.0, le=pi / 2.0, description="Ellipse turn from horizontal", extra={"unit": "rad"})] = 0.0
    size: Annotated[Input[tuple[NonNegative, NonNegative]], msgspec.Meta(description="Half width and half height over greater frame side")] = (0.4, 0.4)
    feather: Annotated[Input[NonNegative], msgspec.Meta(description="Distance outside the ellipse to full blur")] = 0.2


class TiltShift(msgspec.Struct, frozen=True, kw_only=True):
    """Sharp band with blur on both sides, as from a tilted lens."""

    center: Annotated[Input[tuple[float, float]], msgspec.Meta(description="Point the band passes through in frame fractions")] = (0.5, 0.5)
    angle: Annotated[Input[float], msgspec.Meta(ge=-pi / 2.0, le=pi / 2.0, description="Band turn from horizontal", extra={"unit": "rad"})] = 0.0
    width: Annotated[Input[NonNegative], msgspec.Meta(description="Band width over greater frame side")] = 0.16875
    feather: Annotated[Input[NonNegative], msgspec.Meta(description="Distance outside the band to full blur")] = 0.140625


class Defocus(CompositorRecord, frozen=True, kw_only=True):
    """Lens blur shaped by the iris, by depth, away from a sharp area, or the same everywhere."""

    max_blur: Annotated[Input[NonNegative], msgspec.Meta(description="Largest blur radius over greater frame side", extra={"usual": (0.005, 0.05)})] = 0.02
    focus: Input[FocusMode] = FocusMode.DEPTH_OF_FIELD
    fringe: Annotated[Input[float], msgspec.Meta(ge=-1.0, le=1.0, description="Color at the rim of each blurred point, toward blue above zero")] = 0.0
    depth_of_field: DepthOfField = DepthOfField()
    radial: RadialFocus = RadialFocus()
    tilt_shift: TiltShift = TiltShift()
    iris: Iris = Iris()

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Gathers the picture through the iris at each pixel's radius, or convolves it whole at one radius.

        Returns:
            The blurred picture. Depth radii spread outward from blurred surfaces and then take the smaller of both, so a sharp edge in front keeps its outline.
        """
        frame, cap, ellipse_area, band = inputs.space, self.max_blur, self.radial, self.tilt_shift
        projected = confusion(inputs.layer("Depth"), self.depth_of_field.f_stop, inputs.frame.meters, cap)
        spread = blurred(projected, frame.pixel_size(cap), socket_type=bpy.types.NodeSocketFloat)

        beyond = math("MAXIMUM", vector_math("LENGTH", vector_math("DIVIDE", turned(frame, ellipse_area.center, ellipse_area.angle), ellipse_area.size)) - 1.0, 0.0)
        rising = math("DIVIDE", beyond * shorter(vector_math("ADD", ellipse_area.size, (0.0, 0.0, 0.0))), ellipse_area.feather, clamp=True)
        across = abs(turned(frame, band.center, band.angle)["Y"])
        leaving = math("DIVIDE", math("MULTIPLY_ADD", band.width, -0.5, across), band.feather, clamp=True)

        radius = menu_switch(
            self.focus,
            {FocusMode.DEPTH_OF_FIELD: math("MINIMUM", spread, projected), FocusMode.RADIAL: rising * rising * cap, FocusMode.TILT_SHIFT: leaving * cap, FocusMode.UNIFORM: math("MULTIPLY", cap, 1.0)},
        )
        bokeh = self.iris.image(self.fringe)
        varying, even = bokeh_blurred(inputs.color, bokeh, frame.pixels(radius)), iris_convolved(inputs.color, bokeh, frame.pixels(cap))
        return Ok(switch(radius.at(MenuItem.of(FocusMode.UNIFORM).name), varying, even))

    requested = PassRequest(passes=frozenset({"use_pass_z"}), precise=True)

    def through(self, camera: bpy.types.CameraDOFSettings) -> Outcome["Defocus"]:
        """Returns the blur by depth through a camera's own f-stop and iris."""
        if camera.aperture_fstop <= 0.0:
            return Error(Fault.of(Reason.OUTSIDE, "f_stop", camera.aperture_fstop, member="positive f-numbers"))
        blades = camera.aperture_blades
        iris = msgspec.structs.replace(self.iris, blades=blades or self.iris.blades, roundness=0.0 if blades else 1.0, rotation=camera.aperture_rotation)
        return Ok(msgspec.structs.replace(self, focus=FocusMode.DEPTH_OF_FIELD, depth_of_field=DepthOfField(f_stop=camera.aperture_fstop), iris=iris))


# --- [DISTORTION]

type Coefficient = Annotated[float, msgspec.Meta(gt=-1.0, le=sys.float_info.max)]


class DistortionDirection(DescribedEnum):
    """Whether to add a lens's distortion or take it out."""

    DISTORT = auto(), "Bend a straight picture as the lens would"
    UNDISTORT = auto(), "Straighten a picture the lens has bent"


class LensDistortion(CompositorRecord, frozen=True, kw_only=True):
    """What a lens does to straight lines and to colors, exact in both directions."""

    distortion: Annotated[Input[Coefficient], msgspec.Meta(description="Barrel above zero, pincushion below", extra={"usual": (-0.15, 0.15)})] = 0.05
    dispersion: Annotated[Input[NonNegative], msgspec.Meta(description="Lateral fringe, the spread in image height from red to blue", extra={"usual": (0.0, 0.15)})] = 0.0
    axial: Annotated[Input[NonNegative], msgspec.Meta(description="Axial fringe, the blur radius of blue over greater frame side. Red blurs by half and green stays sharp")] = 0.0
    fit: Annotated[Input[bool], msgspec.Meta(description="Scale a barrel so the frame's corners stay filled")] = False
    direction: Input[DistortionDirection] = DistortionDirection.DISTORT
    sampling: WarpSampling = WarpSampling(extension_x=Border.BLACK, extension_y=Border.BLACK, interpolation="Bilinear")
    iris: Annotated[Iris, msgspec.Meta(description="Iris whose outline the axial fringe takes")] = Iris()

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Samples the picture through the lens map or its inverse, once or for each color, then blurs red and blue through the iris."""
        frame = inputs.space
        distortion, fit = (inputs.input(item_key(field)) for field in (LensDistortion.distortion, LensDistortion.fit))
        lens = Radial.fitted(distortion, fit, shorter(frame.extent), array_api, aspect=1.0)

        def seen(color: Input[float]) -> Expr:
            bent = msgspec.structs.replace(lens, distortion=distortion - math("MULTIPLY", self.dispersion, color) * 0.25)
            return menu_switch(self.direction, {DistortionDirection.DISTORT: lens_mapped(frame, bent.to_rectilinear), DistortionDirection.UNDISTORT: lens_mapped(frame, bent.to_lens)})

        whole = self.sampling.read(inputs.color, frame.covered(seen(0.0)))
        lateral = switch(math("GREATER_THAN", self.dispersion, 0.0), whole, dispersed(inputs.color, seen, frame, self.sampling))
        bokeh = self.iris.image()

        def unfocused(channel: Component, share: float) -> Expr:
            return iris_convolved(lateral[channel], bokeh, frame.pixels(math("MULTIPLY", self.axial, share)))[channel]

        fringed = combine_color(unfocused("Red", 0.5), lateral["Green"], unfocused("Blue", 1.0), lateral["Alpha"])
        return Ok(switch(math("GREATER_THAN", self.axial, 0.0), lateral, fringed))

    def st_map(self, camera: Raster) -> Outcome[StMap]:
        """Source position of every pixel of a camera frame, for a compositor that warps by ST map. It holds the distortion alone, as each color would need a map of its own."""
        distortion, borders = stated(self.distortion), (stated(self.sampling.extension_x).wrap, stated(self.sampling.extension_y).wrap)
        bounds, size = camera.bounds, (camera.shape[1], camera.shape[0])
        aspect = (bounds.right - bounds.left) / (bounds.top - bounds.bottom)
        lens = Radial.fitted(numpy.asarray(distortion), float(stated(self.fit)), min(aspect, 1.0) / max(aspect, 1.0), ARRAYS, aspect=aspect)
        forward = lens.to_rectilinear if self.direction is DistortionDirection.DISTORT else lens.to_lens

        def mapping(points: NDArray[numpy.float64]) -> NDArray[numpy.float64]:
            return numpy.stack(forward((points[..., 0], points[..., 1], points[..., 2]), ARRAYS), axis=-1)

        return Ok(StMap.bake(*size, mapping, borders, source_size=size))


# --- [VIGNETTE]


class VignetteFalloff(DescribedEnum):
    """What darkens toward the corners."""

    NATURAL = auto(), "The lens itself, by the fourth power of the cosine of each ray's angle"
    SHAPED = auto(), "A drawn box or ellipse"


class Shaped(msgspec.Struct, frozen=True, kw_only=True):
    """Box or ellipse that keeps its light, fading to a color outside."""

    outline: Input[MaskOutline] = MaskOutline.ELLIPSE
    position: Annotated[Input[tuple[float, float]], msgspec.Meta(description="Center in frame fractions")] = (0.5, 0.5)
    size: Annotated[Input[tuple[NonNegative, NonNegative]], msgspec.Meta(description="Half width and half height over greater frame side")] = (0.8, 0.45)
    rotation: Annotated[Input[float], msgspec.Meta(description="Turn about the center", extra={"unit": "rad"})] = 0.0
    roundness: Annotated[Input[Unit], msgspec.Meta(description="Corner radius of a box over its shorter half side")] = 0.0
    feather: Annotated[Input[NonNegative], msgspec.Meta(description="Width of the fade over greater frame side")] = 0.2
    color: Annotated[Input[SceneColor], msgspec.Meta(description="Scene-linear color outside")] = (0.0, 0.0, 0.0, 1.0)


class Vignette(CompositorRecord, frozen=True, kw_only=True):
    """Darkening toward the edges of the frame, from the lens or drawn by hand."""

    amount: Annotated[Input[Unit], msgspec.Meta(description="Strength of the darkening")] = 1.0
    falloff: Input[VignetteFalloff] = VignetteFalloff.NATURAL
    highlights: Annotated[Input[Unit], msgspec.Meta(description="Share of the darkening bright parts escape")] = 0.0
    shaped: Shaped = Shaped()

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Mixes the picture toward the outer color by the light each pixel keeps."""
        source, shaped = inputs.color, self.shaped
        alpha, local = source["Alpha"], turned(inputs.space, shaped.position, shaped.rotation)
        sides = vector_math("SCALE", shaped.size, 2.0)
        distance = menu_switch(
            shaped.outline, {MaskOutline.BOX: box(local, sides["X"], sides["Y"], shaped.roundness).distance, MaskOutline.ELLIPSE: ellipse(local, sides["X"], sides["Y"], 2.0).distance}
        )
        drawn = where(shorter(sides) > 0.0, edge(-distance - math("MULTIPLY", shaped.feather, 0.5), shaped.feather), 0.0)
        kept = menu_switch(self.falloff, {VignetteFalloff.NATURAL: chief_ray(source) ** 4.0, VignetteFalloff.SHAPED: drawn})

        peak = math("MAXIMUM", math("MAXIMUM", source["Red"], source["Green"]), source["Blue"])
        spared = where(alpha > 0.0, MapRange(interpolation_type="SMOOTHSTEP", from_max=alpha).node(peak) * self.highlights, 0.0)
        light = 1.0 - (1.0 - kept) * self.amount * (1.0 - spared)
        outside = switch(kept.at(MenuItem.of(VignetteFalloff.SHAPED).name), (0.0, 0.0, 0.0, 1.0), shaped.color)
        return Ok(mix(light, set_alpha(outside, alpha, mask=True), source))


# --- [OPERATIONS] -----------------------------------------------------------------------


def match_camera_iris(call: Call[EffectForm]) -> Outcome[OperatorResult]:
    """Set f-stop and iris from scene camera."""

    def copied(camera: tuple[str, bpy.types.CameraDOFSettings], placed: PlacedEffect[Defocus]) -> Outcome[OperatorResult]:
        name, dof = camera
        return placed.change(lambda held: held.through(dof)).map(
            lambda changed: Finished(reports=(("INFO", f"Copied f-stop and iris from {name}"),)) if changed else Cancelled(reason=f"{call.properties.name} matches {name} f-stop and iris")
        )

    def matching(scene: bpy.types.Scene) -> Outcome[OperatorResult]:
        camera = option.of_optional(scene.camera).bind(
            lambda held: option.of_optional(try_downcast(bpy.types.Camera, held.data)).bind(lambda data: option.of_optional(data.dof)).map(lambda dof: (held.name, dof))
        )
        return combined(camera.to_result_with(partial(Fault.of, Reason.ABSENT, scene, member="camera")), EffectForm.placed(call, defocus)).bind(copied)

    return context_member(call.context, bpy.types.Scene).bind(matching)


def export_st_map(call: Call[EffectForm]) -> Outcome[Finished]:
    """Write the distortion, without its color fringes, as a float OpenEXR image for other compositors."""

    def written(lens: LensDistortion, camera: Raster) -> Outcome[Finished]:
        def saved(found: StMap) -> Outcome[Finished]:
            image = ImageFile(pixels=found.plane, colorspace=PyOpenColorIO.ROLE_DATA)
            return image.written(call.paths[0], Storage(), {}, PyOpenColorIO.GetCurrentConfig()).map(lambda path: Finished.wrote((path,)))

        return lens.st_map(camera).bind(saved)

    def exported(scene: bpy.types.Scene) -> Outcome[Finished]:
        lens = EffectForm.placed(call, lens_distortion).bind(lambda placed: placed.read()).map(lambda held: held.record)
        whole = msgspec.structs.replace(Framing.of(scene.render), extent=Whole()).rendered()
        return combined(lens, whole.map(lambda framing: framing.rasters(framing)[1])).bind(written)

    return context_member(call.context, bpy.types.Scene).bind(exported)


# --- [COMPOSITION] ----------------------------------------------------------------------

defocus: Final = CompositorEffect(
    Defocus,
    category="Camera & Lens",
    mix=Mix.RESULT,
    synonyms=("blur", "depth of field", "dof", "bokeh", "tilt shift", "lens blur", "aperture", "point spread", "iris"),
    holds=Holds(cameras=Snapshot.of(bpy.types.Camera, {"dof.use_dof": False})),
    registers=(Operator(form=EffectForm, run=match_camera_iris, icon="CAMERA_DATA"),),
)
lens_distortion: Final = CompositorEffect(
    LensDistortion,
    category="Camera & Lens",
    mix=Mix.RESULT,
    synonyms=("barrel", "pincushion", "undistort", "st map", "fisheye"),
    starts=(
        Start(
            name="Chromatic Aberration",
            record=LensDistortion(distortion=0.0, dispersion=0.05, sampling=WarpSampling(interpolation="Bilinear")),
            synonyms=("color fringe", "purple fringe", "dispersion", "ca", "rgb split"),
        ),
    ),
    registers=(Operator(form=EffectForm, run=export_st_map, invoke=SaveFile[EffectForm](extensions=lambda _: (".exr",)), options=frozenset()),),
)
vignette: Final = CompositorEffect(Vignette, category="Camera & Lens", synonyms=("dark corners", "edge falloff", "vignetting", "light falloff"))

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Defocus", "DistortionDirection", "FocusMode", "LensDistortion", "Vignette", "VignetteFalloff", "defocus", "lens_distortion", "vignette"]

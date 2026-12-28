"""Frame moved by hand or by the camera: placement, perspective, pinned corners and shake, blurred over the shutter."""

from collections.abc import Mapping
from functools import reduce
from math import log2, pi, radians
from operator import mul
from typing import Annotated, Final, override, TypeIs

import bpy
from expression import Error, NOTHING, Ok, Option, Some
import msgspec

from rasm.addons.addon import Addon
from rasm.compositing.effects.camera_inputs import FRAME_SCALE
from rasm.compositing.effects.graph_inputs import GraphInputs
from rasm.compositing.effects.inputs import captured, CompositorOwner, DerivedInputs, valued
from rasm.compositing.effects.installation import CompositorEffect, precise
from rasm.compositing.effects.records import CompositorRecord, Mix
from rasm.compositing.operations.coordinates import Border, dimensions, extended, FrameSpace, PIN_ROWS, pin_rows, pinned
from rasm.compositing.operations.motion import Clock, LENGTH, OPENING, origin, RATE, shutter, ShutterPoses, timing, trailed
from rasm.compositing.operations.optics import camera_info, turned_camera
from rasm.datablocks.rna.values import Value
from rasm.nodes.expressions.conditions import switch
from rasm.nodes.expressions.matrices import invert_matrix, multiply_matrices, transform_point
from rasm.nodes.expressions.textures import Noise
from rasm.nodes.expressions.values import combine_xyz, Expr, Input, math, vector_math
from rasm.nodes.interfaces.controls import decode_controls, item_key, replace_controls
from rasm.nodes.interfaces.panels import Interface
from rasm.nodes.interfaces.sockets import PanelToggle
from rasm.rasters.frames import Homography, Quad
from rasm.rasters.sampling.noise import Seed, stream
from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.fields import Identifier, NonNegative
from rasm.render.cameras.settings import camera_type

# --- [TYPES] ----------------------------------------------------------------------------


class Placement(msgspec.Struct, frozen=True, kw_only=True):
    """Position, turn and size of the picture in the frame."""

    position: Annotated[Input[tuple[float, float]], msgspec.Meta(description="Shift in frame fractions")] = (0.0, 0.0)
    rotation: Annotated[Input[float], msgspec.Meta(description="Counterclockwise turn about the pivot", extra={"unit": "rad", "usual": (-0.175, 0.175)})] = 0.0
    scale: Annotated[Input[tuple[float, float]], msgspec.Meta(description="Size sideways and upward, below zero mirroring the picture")] = (1.0, 1.0)
    skew: Annotated[Input[tuple[float, float]], msgspec.Meta(description="Slant sideways and upward", extra={"unit": "rad"})] = (0.0, 0.0)
    pivot: Annotated[Input[tuple[float, float]], msgspec.Meta(description="Point that stays in place, in frame fractions")] = (0.5, 0.5)


class Perspective(msgspec.Struct, frozen=True, kw_only=True):
    """Turn of the view as if the scene camera had pointed elsewhere, which straightens leaning walls."""

    heading: Annotated[Input[float], msgspec.Meta(ge=-pi, le=pi, description="Turn to the right", extra={"unit": "rad"})] = 0.0
    elevation: Annotated[Input[float], msgspec.Meta(ge=-pi / 2.0, le=pi / 2.0, description="Turn upward", extra={"unit": "rad"})] = 0.0


class CornerPin(msgspec.Struct, frozen=True, kw_only=True):
    """Corners of the picture pinned to four points, as onto a screen or a sign in another shot."""

    use: PanelToggle = False
    top_left: Annotated[Input[tuple[float, float]], msgspec.Meta(description="Place of the top left corner in frame fractions")] = (0.0, 1.0)
    top_right: Annotated[Input[tuple[float, float]], msgspec.Meta(description="Place of the top right corner in frame fractions")] = (1.0, 1.0)
    bottom_right: Annotated[Input[tuple[float, float]], msgspec.Meta(description="Place of the bottom right corner in frame fractions")] = (1.0, 0.0)
    bottom_left: Annotated[Input[tuple[float, float]], msgspec.Meta(description="Place of the bottom left corner in frame fractions")] = (0.0, 0.0)

    @property
    def quad(self) -> Option[Quad]:
        """The four stated points while the pin is on."""
        match tuple(filter(stated_point, (self.top_left, self.top_right, self.bottom_right, self.bottom_left))):
            case (top_left, top_right, bottom_right, bottom_left) if self.use is True:
                return Some(Quad(corners=(top_left, top_right, bottom_right, bottom_left)))
            case _:
                return NOTHING


class CameraShake(msgspec.Struct, frozen=True, kw_only=True):
    """Unsteady hand or a rough ride, the same on every render of a seed."""

    use: PanelToggle = False
    position: Annotated[Input[tuple[NonNegative, NonNegative]], msgspec.Meta(description="Farthest shift sideways and upward over greater frame side")] = (0.01, 0.01)
    rotation: Annotated[Input[NonNegative], msgspec.Meta(description="Farthest turn about the frame center", extra={"unit": "rad"})] = radians(1.0)
    scale: Annotated[Input[NonNegative], msgspec.Meta(description="Farthest zoom in stops")] = log2(1.02)
    seed: Input[Seed] = 0
    noise: Annotated[Noise, msgspec.Meta(description="Rhythm of the movement")] = Noise(noise_dimensions="1D", scale=1.0, detail=4.0)
    clock: Clock = Clock()


class MotionBlur(msgspec.Struct, frozen=True, kw_only=True):
    """Blur of everything here that moves while the scene's shutter is open, and of a movement stated for the exposure."""

    use: PanelToggle = False
    travel: Annotated[Input[tuple[float, float]], msgspec.Meta(description="Shift during the exposure in frame fractions")] = (0.0, 0.0)
    turn: Annotated[Input[float], msgspec.Meta(description="Turn during the exposure", extra={"unit": "rad"})] = 0.0
    zoom: Annotated[Input[float], msgspec.Meta(description="Zoom during the exposure in stops")] = 0.0


class Transform(CompositorRecord, frozen=True, kw_only=True):
    """Moves, turns, sizes, tilts, pins or shakes the picture, sampling it once."""

    placement: Placement = Placement()
    extension: Annotated[Input[Border], msgspec.Meta(description="What lies past the edges of the picture")] = Border.BLACK
    perspective: Perspective = Perspective()
    corner_pin: CornerPin = CornerPin()
    shake: CameraShake = CameraShake()
    motion_blur: MotionBlur = MotionBlur()

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Samples the picture through its pose, or trails it from the pose at the opening of the shutter to the one at its closing.

        Returns:
            The moved picture. Positions keep the coverage of the picture in Z on their way through every step.
        """
        frame, lens, share, source = inputs.space, camera_info("Projection Matrix"), inputs.input(FRAME_SCALE), inputs.color
        first, second, third = (inputs.input(socket) for socket in PIN_ROWS)
        length, opening, rate = inputs.input(LENGTH), inputs.input(OPENING), inputs.input(RATE)

        def at(side: int) -> tuple[Transform, Expr]:
            """The record with its controls at one end of the exposure, and that end in shutter lengths from the frame."""
            return replace_controls(self, {socket.key: inputs.input(ShutterPoses.key(side, socket.key)) for socket in POSES.sockets}), opening + float(side)

        def pinning(held: Expr, *, forward: bool) -> Expr:
            return switch(self.corner_pin.use, held, pinned(held, (first, second, third), forward=forward))

        def mapped(pose: Transform, offset: Input[float], fraction: Expr, *, forward: bool = False) -> Expr:
            matrix, view = pose.matrix(frame, offset, math("MULTIPLY", offset, length) / rate), pose.perspective

            def tilting(held: Expr) -> Expr:
                return turned_camera(held, lens, view.heading, view.elevation, share, forward=forward)

            start = tilting(pinning(fraction, forward=True)) if forward else fraction
            moved = transform_point(vector_math("MULTIPLY", start, frame.extent), matrix if forward else invert_matrix(matrix))
            target = vector_math("MULTIPLY_ADD", (0.0, 0.0, 1.0), start["Z"], vector_math("DIVIDE", moved, frame.extent))
            end = target if forward else pinning(tilting(target), forward=False)
            return vector_math("MULTIPLY_ADD", (0.0, 0.0, 1.0), end["Z"] * invert_matrix(matrix).at("Invertible", bpy.types.NodeSocketBool), vector_math("MULTIPLY", end, (1.0, 1.0, 0.0)))

        begin, middle, blur = vector_math("ADD", frame.fraction, (0.0, 0.0, 1.0)), (0.5, 0.5, 1.0), self.motion_blur
        opened, closed = at(0), at(1)
        uv = frame.covered(switch(blur.use, mapped(self, 0.0, begin), mapped(*opened, begin))).keyed("uv")
        image = extended(source, uv, self.extension, clipped=True)
        beside = vector_math("ADD", middle, vector_math("DIVIDE", (1.0, 0.0, 0.0), dimensions(source)))
        ends = (frame.sampled(mapped(*closed, mapped(*opened, frame.from_uv(place)), forward=True)) for place in (middle, beside))
        return Ok(switch(blur.use, image, switch(self.still, trailed(image, source, *ends), image)))

    def matrix(self, frame: FrameSpace, offset: Input[float], seconds: Expr) -> Expr:
        """Matrix placing the picture at a moment of the exposure, over greater frame sides.

        Args:
            frame: Frame the picture is placed in.
            offset: Moment in shutter lengths from the frame.
            seconds: The same moment in seconds.

        Returns:
            The placement, with the shake and then the movement of the exposure on top.
        """
        placed, shake, blur = self.placement, self.shake, self.motion_blur
        time = math("MULTIPLY_ADD", seconds, shake.clock.speed, shake.clock.time())
        x, y, angle, stops = (shake.noise.evolving(combine_xyz(time + origin(shake.seed, float(stream(CameraShake, axis)))["X"]), 0.0) * 2.0 - 1.0 for axis in range(4))
        shaken = frame.placement(
            switch(shake.use, (0.0, 0.0, 0.0), vector_math("DIVIDE", vector_math("MULTIPLY", combine_xyz(x, y), shake.position), frame.extent)),
            switch(shake.use, 0.0, angle * shake.rotation),
            switch(shake.use, 1.0, 2.0 ** (stops * shake.scale)),
            (0.0, 0.0, 0.0),
            (0.5, 0.5, 0.0),
        )
        moved = frame.placement(vector_math("SCALE", blur.travel, offset), math("MULTIPLY", blur.turn, offset), math("POWER", 2.0, math("MULTIPLY", blur.zoom, offset)), (0.0, 0.0, 0.0), placed.pivot)
        return multiply_matrices(moved, multiply_matrices(shaken, frame.placement(placed.position, placed.rotation, placed.scale, placed.skew, placed.pivot)))

    @property
    def still(self) -> Expr:
        """Whether nothing moves the picture by more than its placement, so a trail would only soften it."""
        view, blur = self.perspective, self.motion_blur
        amounts = (*(math("ABSOLUTE", amount) for amount in (view.heading, view.elevation, blur.turn, blur.zoom)), vector_math("LENGTH", blur.travel))
        return reduce(mul, (*(math("COMPARE", amount, 0.0, 0.0) for amount in amounts), *(switch(use, 1.0, 0.0) for use in (self.corner_pin.use, self.shake.use))))

    requested = staticmethod(precise)


# --- [OPERATIONS] -----------------------------------------------------------------------


def stated_point(corner: object, /) -> TypeIs[tuple[float, float]]:
    """Whether a corner holds two numbers, as an entry's own value does, and no expression of a graph."""
    return isinstance(corner, tuple)


def corner_pin_of(addon: Addon, entry: CompositorOwner, /) -> Outcome[Option[Quad]]:
    """Reads the pinned corners an entry holds, none while its pin is off."""
    return captured(addon, entry).map(valued).bind(lambda values: decode_controls(CornerPin(), values, Transform.corner_pin)).map(lambda pin: pin.quad)


def pinned_rows(addon: Addon, _scene: bpy.types.Scene, entry: CompositorOwner) -> Outcome[Mapping[Identifier, Value]]:
    """Computes the matrix rows of the corner pin, which change nothing while the pin is off or its corners cross."""
    return corner_pin_of(addon, entry).bind(lambda quad: quad.map(Homography.of).default_value(Ok(NOTHING))).map(pin_rows)


def checked(addon: Addon, scene: bpy.types.Scene, entry: Option[bpy.types.SceneCompositorEffect]) -> Outcome[None]:
    """Refuses pinned corners that cross or fold, and a tilted view through a camera without perspective."""

    def refused(held: bpy.types.SceneCompositorEffect) -> Outcome[None]:
        def convex(quad: Quad) -> Outcome[None]:
            return Ok(None) if quad.convex else Error(Fault.of(Reason.OUTSIDE, item_key(Transform.corner_pin), quad.corners, member="corners of a strictly convex quad"))

        view = captured(addon, held).map(valued).bind(lambda values: decode_controls(Perspective(), values, Transform.perspective))
        tilted = view.bind(lambda turned: Ok(None) if turned == Perspective() else camera_type("PERSP").check(bpy.context, Some(scene)))
        return accumulated((corner_pin_of(addon, held).bind(lambda quad: quad.map(convex).default_value(Ok(None))), tilted)).map(lambda _: None)

    return entry.map(refused).default_value(Ok(None))


# --- [COMPOSITION] ----------------------------------------------------------------------

POSES: Final = ShutterPoses(
    sockets=tuple(socket for socket in Interface.from_record(Transform()).socket_items("INPUT") if not socket.key.startswith((item_key(Transform.extension), item_key(Transform.corner_pin))))
)
transform: Final = CompositorEffect(
    Transform,
    category="Transform",
    mix=Mix.RESULT,
    main=(Transform.placement, Placement.rotation),
    synonyms=("move", "rotate", "scale", "zoom", "flip", "mirror", "shear", "skew", "corner pin", "keystone", "perspective", "tilt", "camera shake", "handheld", "jitter", "motion blur"),
    check=Some(checked),
    derives=(timing, DerivedInputs(of=pinned_rows, sockets=PIN_ROWS), DerivedInputs(of=POSES.posed, sockets=POSES.poses, reads=shutter.reads)),
    animates=Some(POSES.keyed),
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Transform", "transform"]

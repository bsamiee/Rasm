"""Frame moved by hand or by the camera: corner pin, perspective tilt, placement, and seeded shake trailed across the shutter."""

from collections.abc import Mapping
import functools
from math import log2, pi, radians
from operator import mul
from typing import Final, override

import bpy
from expression import Error, NOTHING, Ok, Option, Some
from rasm.nodes.expressions.conditions import switch
from rasm.nodes.expressions.matrices import invert_matrix, multiply_matrices, transform_point
from rasm.nodes.expressions.values import combine_xyz, Expr, math, vector_math
from rasm.nodes.interfaces.controls import item_key, replace_controls
from rasm.nodes.interfaces.panels import Interface, InterfacePanel

from rasm.addons.addon import Addon
from rasm.compositing.effects.camera_inputs import FRAME_SCALE
from rasm.compositing.effects.graph_inputs import GraphInputs
from rasm.compositing.effects.inputs import captured, CompositorOwner, DerivedInputs, path_key, Step, value, valued
from rasm.compositing.effects.installation import CompositorEffect, precise
from rasm.compositing.effects.records import CompositorRecord, Mix
from rasm.compositing.operations.coordinates import Border, BORDERS, dimensions, extended, PIN_ROWS, pin_rows, pinned
from rasm.compositing.operations.motion import CLOCK, Clock, clock, LENGTH, OPENING, origin, RATE, SEED, shutter, ShutterPoses, timing, trailed
from rasm.compositing.operations.optics import camera_info, reaimed
from rasm.compositing.stacks.graph import AFFINE
from rasm.datablocks.rna.values import Value
from rasm.nodes.expressions.textures import Noise
from rasm.nodes.interfaces.menus import MenuItem
from rasm.nodes.interfaces.sockets import Socket
from rasm.rasters.frames import Homography, Quad
from rasm.rasters.sampling.noise import stream
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.render.cameras.settings import camera_type

# --- [VALUES] ---------------------------------------------------------------------------

# --- [TRANSFORMS]

TRAVEL: Final = Socket(key="travel", kind=bpy.types.NodeSocketVector2D, description="Translation across exposure", default_value=(0.0, 0.0))
TURN: Final = Socket(key="turn", kind=bpy.types.NodeSocketFloatAngle, description="Turn across exposure")
ZOOM: Final = Socket(key="zoom", kind=bpy.types.NodeSocketFloat, description="Zoom in stops across exposure")
EXTENSION: Final = Socket(key="extension", kind=bpy.types.NodeSocketMenu, description="Source sampling past frame edges", default_value=MenuItem.of(Border.BLACK).name, items=BORDERS.items)
MOTION_BLUR: Final = Socket(key="motion_blur", kind=bpy.types.NodeSocketBool, description="Integrate travel and timed shake across exposure")
CORNERS: Final = tuple(
    Socket(key=corner, kind=bpy.types.NodeSocketVector2D, description="Image quad corner", default_value=point)
    for corner, point in zip(("top_left", "top_right", "bottom_right", "bottom_left"), Quad().corners)
)
CORNER_PIN: Final = InterfacePanel.of("corner_pin", Interface(inputs=CORNERS), description="Frame corners placed before tilt and placement", toggle=Some(False))
HEADING: Final = Socket(key="heading", kind=bpy.types.NodeSocketFloatAngle, description="Rightward turn of view", min_value=-pi, max_value=pi)
ELEVATION: Final = Socket(key="elevation", kind=bpy.types.NodeSocketFloatAngle, description="Upward tilt of view", min_value=-pi / 2.0, max_value=pi / 2.0)
PERSPECTIVE: Final = InterfacePanel.of("perspective", Interface(inputs=(HEADING, ELEVATION)), description="Turn of scene camera viewing frame")
PLACEMENT: Final = InterfacePanel.of("placement", AFFINE, description="Frame scale, shear, rotation, position, and pivot")
SHAKE_POSITION: Final = Socket(key="position", kind=bpy.types.NodeSocketVector2D, description="Peak offset per frame axis", min_value=0.0, default_value=(0.01, 0.01))
SHAKE_ROTATION: Final = Socket(key="rotation", kind=bpy.types.NodeSocketFloatAngle, description="Peak turn about frame center", min_value=0.0, default_value=radians(5.0))
SHAKE_SCALE: Final = Socket(key="scale", kind=bpy.types.NodeSocketFloat, description="Peak zoom in stops", min_value=0.0, default_value=log2(1.1))
SHAKE_NOISE: Final = Noise(noise_dimensions="1D", scale=1.0, detail=4.0)
NOISE: Final = InterfacePanel.of(
    "noise",
    Interface(inputs=tuple(socket for socket in SHAKE_NOISE.sockets if socket.key not in {item_key(Noise.offset), item_key(Noise.gain)})),
    description="Fractal noise each shake axis reads over the clock",
)
SHAKE: Final = InterfacePanel.of(
    "shake", Interface(inputs=(SHAKE_POSITION, SHAKE_ROTATION, SHAKE_SCALE, SEED), panels=(NOISE, CLOCK)), description="Seeded camera motion over time, continuous within exposure", toggle=Some(False)
)
POSES: Final = ShutterPoses(sockets=(TRAVEL, TURN, ZOOM, *(item[0] for panel in (PERSPECTIVE, PLACEMENT, SHAKE) for _, item, _, _ in panel.walked() if not isinstance(item, InterfacePanel))))

# --- [TYPES] ----------------------------------------------------------------------------


class Transform(CompositorRecord, frozen=True, kw_only=True):
    """Pins, tilts, places, and shakes the frame, motion blurred across the scene shutter."""

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        """Samples the stage input through the current pose, or trails it between the posed shutter endpoints.

        Each pose maps camera frame fractions holding geometric coverage in Z, inverse for sampling and forward for the trail endpoints.

        Returns:
            Warped stage input.
        """
        frame, lens, share = shell.space, camera_info("Projection Matrix"), shell.input(FRAME_SCALE)
        first, second, third = (shell.input(socket) for socket in PIN_ROWS)
        length, opening, rate = shell.input(LENGTH), shell.input(OPENING), shell.input(RATE)
        position, rotation, scale, skew, pivot = AFFINE.inputs
        gate = shell.input(SHAKE)

        def sided(side: int | None, *path: Step) -> Expr:
            return shell.input(*path) if side is None else shell.input(ShutterPoses.key(side, path_key(*path)))

        def pose(side: int | None) -> Expr:
            offset: Expr | float = 0.0 if side is None else opening + float(side)
            shaken = functools.partial(sided, side, SHAKE)
            speed, hold = (shaken(CLOCK.socket(field)) for field in (Clock.speed, Clock.hold))
            time = math("MULTIPLY_ADD", offset * length / rate, speed, clock(speed, hold, rate))

            noise = replace_controls(SHAKE_NOISE, {socket.key: shaken(socket) for socket in NOISE.inputs}, NOISE.key)
            x, y, angle, stops = (math("MULTIPLY_ADD", noise.evolving(combine_xyz(time + origin(shaken(SEED), float(stream(Transform, SHAKE.key, axis)))["X"]), 0.0), 2.0, -1.0) for axis in range(4))
            jitter = frame.placement(
                switch(gate, (0.0, 0.0, 0.0), vector_math("DIVIDE", vector_math("MULTIPLY", combine_xyz(x, y), shaken(SHAKE_POSITION)), frame.extent)),
                switch(gate, 0.0, angle * shaken(SHAKE_ROTATION)),
                switch(gate, 1.0, 2.0 ** (stops * shaken(SHAKE_SCALE))),
                (0.0, 0.0, 0.0),
                (0.5, 0.5, 0.0),
            )
            placed = functools.partial(sided, side, PLACEMENT)
            drift = frame.placement(vector_math("SCALE", sided(side, TRAVEL), offset), sided(side, TURN) * offset, 2.0 ** (sided(side, ZOOM) * offset), (0.0, 0.0, 0.0), placed(pivot))
            return multiply_matrices(drift, multiply_matrices(jitter, frame.placement(placed(position), placed(rotation), placed(scale), placed(skew), placed(pivot))))

        def mapped(side: int | None, fraction: Expr, *, forward: bool = False) -> Expr:
            matrix = pose(side)

            def pinning(held: Expr, *, ahead: bool) -> Expr:
                return switch(shell.input(CORNER_PIN), held, pinned(held, (first, second, third), forward=ahead))

            def tilting(held: Expr, *, ahead: bool) -> Expr:
                return reaimed(held, lens, sided(side, PERSPECTIVE, HEADING), sided(side, PERSPECTIVE, ELEVATION), share, forward=ahead)

            source = tilting(pinning(fraction, ahead=True), ahead=True) if forward else fraction
            moved = transform_point(vector_math("MULTIPLY", source, frame.extent), matrix if forward else invert_matrix(matrix))
            target = vector_math("MULTIPLY_ADD", (0.0, 0.0, 1.0), source["Z"], vector_math("DIVIDE", moved, frame.extent))
            projected = target if forward else pinning(tilting(target, ahead=False), ahead=False)
            return vector_math("MULTIPLY_ADD", (0.0, 0.0, 1.0), projected["Z"] * invert_matrix(matrix).at("Invertible"), vector_math("MULTIPLY", projected, (1.0, 1.0, 0.0)))

        start = vector_math("ADD", frame.fraction, (0.0, 0.0, 1.0))
        blurred = shell.input(MOTION_BLUR)
        uv = frame.covered(switch(blurred, mapped(None, start), mapped(0, start))).keyed("uv")
        image = extended(shell.color, uv, shell.input(EXTENSION), clipped=True)
        center = (0.5, 0.5, 1.0)
        opened, stepped = (
            frame.sampled(mapped(1, mapped(0, frame.from_uv(at)), forward=True)) for at in (center, vector_math("ADD", center, vector_math("DIVIDE", (1.0, 0.0, 0.0), dimensions(shell.color))))
        )
        still = functools.reduce(
            mul,
            (
                switch(shell.input(CORNER_PIN), 1.0, 0.0),
                math("COMPARE", abs(sided(None, PERSPECTIVE, HEADING)) + abs(sided(None, PERSPECTIVE, ELEVATION)), 0.0, 0.0),
                switch(gate, 1.0, 0.0),
                *(math("COMPARE", abs(sided(None, member)), 0.0, 0.0) for member in (TURN, ZOOM)),
                math("COMPARE", vector_math("LENGTH", sided(None, TRAVEL)), 0.0, 0.0),
            ),
        )
        return Ok(switch(blurred, image, switch(still, trailed(image, shell.color, opened, stepped), image)))

    requested = staticmethod(precise)


# --- [OPERATIONS] -----------------------------------------------------------------------


def pin_quad(values: Mapping[Identifier, Value]) -> Outcome[Option[Quad]]:
    """Corner pin quad of entry input values while the pin is on."""
    top_left, top_right, bottom_right, bottom_left = (value(values, tuple[float, float], CORNER_PIN, corner) for corner in CORNERS)
    corners = combined(top_left, top_right, bottom_right, bottom_left).outcome
    return combined(value(values, bool, CORNER_PIN), corners).map(lambda corner_pin, corners: Some(Quad(corners=corners)) if corner_pin else NOTHING)


def pinned_rows(addon: Addon, _scene: bpy.types.Scene, entry: CompositorOwner) -> Outcome[Mapping[Identifier, Value]]:
    """Derives the corner pin homography rows, the addon while the pin is off or its corners form no strictly convex map."""
    return captured(addon, entry).map(valued).bind(pin_quad).bind(lambda quad: quad.map(Homography.of).default_value(Ok(NOTHING))).map(pin_rows)


def checked(addon: Addon, scene: bpy.types.Scene, entry: Option[bpy.types.SceneCompositorEffect]) -> Outcome[None]:
    """Refuses enabled corner pins whose corners turn both ways, and a tilted view through a camera other than perspective."""

    def refused(values: Mapping[Identifier, Value]) -> Outcome[None]:
        concave = pin_quad(values).bind(
            lambda quad: (
                quad
                .filter(lambda held: not held.convex)
                .map(lambda held: Error(Fault.of(Reason.OUTSIDE, CORNER_PIN.key, held.corners, member="corners of a strictly convex quad")))
                .default_value(Ok(None))
            )
        )
        turned = combined(value(values, float, PERSPECTIVE, HEADING), value(values, float, PERSPECTIVE, ELEVATION)).bind(
            lambda heading, elevation: camera_type("PERSP").check(bpy.context, Some(scene)) if (heading, elevation) != (0.0, 0.0) else Ok(None)
        )
        return accumulated((concave, turned)).map(lambda _: None)

    return entry.map(lambda held: captured(addon, held).map(valued).bind(refused)).default_value(Ok(None))


# --- [COMPOSITION] ----------------------------------------------------------------------

transform: Final = CompositorEffect(
    Transform,
    interface=Interface(inputs=(TRAVEL, TURN, ZOOM, EXTENSION, MOTION_BLUR), panels=(CORNER_PIN, PERSPECTIVE, PLACEMENT, SHAKE)),
    mix=Mix.RESULT,
    synonyms=("transform", "move", "rotate", "scale", "zoom", "shear", "skew", "corner pin", "keystone", "perspective", "tilt", "camera shake", "handheld", "jitter", "motion blur"),
    main=path_key(PLACEMENT, AFFINE.inputs[1]),
    usual=(-radians(10.0), radians(10.0)),
    check=Some(checked),
    derives=(timing, DerivedInputs(of=pinned_rows, sockets=PIN_ROWS), DerivedInputs(of=POSES.posed, sockets=POSES.poses, reads=shutter.reads)),
    animates=Some(POSES.keyed),
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["transform"]

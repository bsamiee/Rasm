"""Frame warps: corner pin, perspective tilt, affine placement, and seeded camera shake trailed across the scene shutter, and mirror folds, tiling, polar conversions, and the perspective frame placed into a panorama."""

from collections.abc import Mapping
import functools
from math import log2, pi, radians
from operator import mul
from types import MemberDescriptorType
from typing import Annotated, Final, override

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
import msgspec

from rasm.addons.lifecycle.identity import Identity
from rasm.compositing.effects.camera_inputs import FRAME_SCALE
from rasm.compositing.effects.graph_inputs import GraphInputs
from rasm.compositing.effects.inputs import captured, CompositorOwner, DerivedInputs, path_key, Step, value, valued
from rasm.compositing.effects.installation import CompositorEffect, precise
from rasm.compositing.effects.records import CompositorRecord, Mix
from rasm.compositing.operations.coordinates import Border, BORDERS, dimensions, extended, PIN_ROWS, pin_rows, pinned, shorter
from rasm.compositing.operations.motion import CLOCK, Clock, clock, LENGTH, OPENING, origin, RATE, SEED, shutter, ShutterPoses, timing, trailed
from rasm.compositing.operations.optics import camera_info, reaimed, seen, to_camera_space
from rasm.compositing.stacks.graph import AFFINE
from rasm.datablocks.ids.marks import Key
from rasm.datablocks.rna.values import Value
from rasm.nodes.expressions.array_api import EXPRESSIONS
from rasm.nodes.expressions.choices import switched
from rasm.nodes.expressions.terms import Expr, math, Term, vector, xyz
from rasm.nodes.expressions.textures import evolving, Noise
from rasm.nodes.geometry.matrices import composed, inverted, transformed
from rasm.nodes.interfaces.declarations import Interface, InterfacePanel
from rasm.nodes.interfaces.menus import MenuItem
from rasm.nodes.interfaces.ports import Socket
from rasm.nodes.interfaces.records import item_key
from rasm.rasters.geometry.frames import Homography, Quad
from rasm.rasters.geometry.panoramas import Equirectangular, folded, from_polar, Panoramas, to_polar
from rasm.rasters.sampling.tiles import stream
from rasm.records.faults import accumulated, combined, Fault, Outcome, paired, Reason
from rasm.scene_editing.cameras.settings import camera_type

# --- [CONSTANTS] ------------------------------------------------------------------------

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

# --- [PROJECTION]

MIRRORED: Final = msgspec.structs.replace(EXTENSION, default_value=MenuItem.of(Border.MIRROR).name)
CENTER: Final = Socket(key="center", kind=bpy.types.NodeSocketVector2D, description="Point mirror lines pass through", default_value=(0.5, 0.5))
ANGLE: Final = Socket(key="angle", kind=bpy.types.NodeSocketFloatAngle, description="First mirror line turn from horizontal", min_value=-pi, max_value=pi, default_value=pi / 2.0)
MAGNIFICATION: Final = Socket(key="zoom", kind=bpy.types.NodeSocketFloat, description="Magnification about fold center", min_value=2.0**-15, max_value=2.0**15, default_value=1.0)
TILE_CENTER: Final = Socket(key="center", kind=bpy.types.NodeSocketVector2D, description="Point copies scale about", default_value=(0.5, 0.5))
COUNT: Final = Socket(key="count", kind=bpy.types.NodeSocketFloat, description="Frame copies across each side", min_value=1.0, default_value=3.0)
TO_POLAR: Final = MenuItem(name="Rectangular to Polar")
TO_RECTANGULAR: Final = MenuItem(name="Polar to Rectangular")
CONVERSION: Final = Socket(key="conversion", kind=bpy.types.NodeSocketMenu, description="Conversion direction", default_value=TO_POLAR.name, items=(TO_POLAR, TO_RECTANGULAR))
KALEIDOSCOPE: Final = InterfacePanel.of("kaleidoscope", Interface(inputs=(MIRRORED, CENTER, ANGLE, MAGNIFICATION)), description="Mirror lines and zoom about one center")
TILING: Final = InterfacePanel.of("tiling", Interface(inputs=(MIRRORED, TILE_CENTER, COUNT)), description="Frame copies scaled about a center")
POLAR: Final = InterfacePanel.of("polar", Interface(inputs=(EXTENSION, CONVERSION)), description="Full rectangular turn wrapped into the frame's inscribed disc or unwrapped from it")
PANORAMIC: Final = InterfacePanel.of("panoramic", Interface(inputs=(MIRRORED,)), description="Perspective frame sampled into a panorama projection")
MODES: Final = Interface(panels=(KALEIDOSCOPE, TILING, POLAR, PANORAMIC))
MODE: Final = Socket(key="mode", kind=bpy.types.NodeSocketMenu, description="Frame mapping", default_value=KALEIDOSCOPE.title, items=MODES.menu.items)

# --- [MODELS] ---------------------------------------------------------------------------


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
        noises = {socket.key: socket for socket in NOISE.inputs}
        gate = shell.input(SHAKE)

        def sided(side: int | None, *path: Step) -> Expr:
            return shell.input(*path) if side is None else shell.input(ShutterPoses.key(side, path_key(*path)))

        def pose(side: int | None) -> Expr:
            offset: Expr | float = 0.0 if side is None else opening + float(side)
            shaken = functools.partial(sided, side, SHAKE)
            speed, hold = (shaken(CLOCK.socket(field)) for field in (Clock.speed, Clock.hold))
            time = math("MULTIPLY_ADD", offset * length / rate, speed, clock(speed, hold, rate))

            def linked(member: MemberDescriptorType, default: Value) -> Term:
                return option.of_optional(noises.get(item_key(NOISE.key, member))).map(shaken).default_value(default)

            x, y, angle, stops = (
                math("MULTIPLY_ADD", evolving(SHAKE_NOISE, xyz(time + origin(shaken(SEED), float(stream(Transform, SHAKE.key, axis)))["X"]), 0.0, linked=linked), 2.0, -1.0) for axis in range(4)
            )
            jitter = frame.placement(
                switched(gate, (0.0, 0.0, 0.0), vector("DIVIDE", vector("MULTIPLY", xyz(x, y), shaken(SHAKE_POSITION)), frame.extent)),
                switched(gate, 0.0, angle * shaken(SHAKE_ROTATION)),
                switched(gate, 1.0, 2.0 ** (stops * shaken(SHAKE_SCALE))),
                (0.0, 0.0, 0.0),
                (0.5, 0.5, 0.0),
            )
            placed = functools.partial(sided, side, PLACEMENT)
            drift = frame.placement(vector("SCALE", sided(side, TRAVEL), offset), sided(side, TURN) * offset, 2.0 ** (sided(side, ZOOM) * offset), (0.0, 0.0, 0.0), placed(pivot))
            return composed(drift, composed(jitter, frame.placement(placed(position), placed(rotation), placed(scale), placed(skew), placed(pivot))))

        def mapped(side: int | None, fraction: Expr, *, forward: bool = False) -> Expr:
            matrix = pose(side)

            def pinning(held: Expr, *, ahead: bool) -> Expr:
                return switched(shell.input(CORNER_PIN), held, pinned(held, (first, second, third), forward=ahead))

            def tilting(held: Expr, *, ahead: bool) -> Expr:
                return reaimed(held, lens, sided(side, PERSPECTIVE, HEADING), sided(side, PERSPECTIVE, ELEVATION), share, forward=ahead)

            source = tilting(pinning(fraction, ahead=True), ahead=True) if forward else fraction
            moved = transformed(vector("MULTIPLY", source, frame.extent), matrix if forward else inverted(matrix))
            target = vector("MULTIPLY_ADD", (0.0, 0.0, 1.0), source["Z"], vector("DIVIDE", moved, frame.extent))
            projected = target if forward else pinning(tilting(target, ahead=False), ahead=False)
            return vector("MULTIPLY_ADD", (0.0, 0.0, 1.0), projected["Z"] * inverted(matrix).at("Invertible"), vector("MULTIPLY", projected, (1.0, 1.0, 0.0)))

        start = vector("ADD", frame.fraction, (0.0, 0.0, 1.0))
        blurred = shell.input(MOTION_BLUR)
        uv = frame.covered(switched(blurred, mapped(None, start), mapped(0, start))).keyed("uv")
        image = extended(shell.color, uv, shell.input(EXTENSION), clipped=True)
        center = (0.5, 0.5, 1.0)
        opened, stepped = (frame.sampled(mapped(1, mapped(0, frame.from_uv(at)), forward=True)) for at in (center, vector("ADD", center, vector("DIVIDE", (1.0, 0.0, 0.0), dimensions(shell.color)))))
        still = functools.reduce(
            mul,
            (
                switched(shell.input(CORNER_PIN), 1.0, 0.0),
                math("COMPARE", abs(sided(None, PERSPECTIVE, HEADING)) + abs(sided(None, PERSPECTIVE, ELEVATION)), 0.0, 0.0),
                switched(gate, 1.0, 0.0),
                *(math("COMPARE", abs(sided(None, member)), 0.0, 0.0) for member in (TURN, ZOOM)),
                math("COMPARE", vector("LENGTH", sided(None, TRAVEL)), 0.0, 0.0),
            ),
        )
        return Ok(switched(blurred, image, switched(still, trailed(image, shell.color, opened, stepped), image)))

    requested = staticmethod(precise)


class Projection(CompositorRecord, frozen=True, kw_only=True):
    """Mirror folds, tiling, polar conversions, or the rendered frame placed into a panorama."""

    mirrors: Annotated[int, msgspec.Meta(ge=1, description="Kaleidoscope mirror lines through center")] = 3
    panorama: Annotated[Panoramas, msgspec.Meta(description="Panorama receiving perspective frame")] = Equirectangular()

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        """Builds every mode's covered sample and keeps the selected mode's."""
        frame, read = shell.space, shell.input
        offset = vector("MULTIPLY_ADD", frame.extent, (-0.5, -0.5, 0.0), frame.point)
        short = shorter(frame.extent)
        unit = vector("ADD", frame.fraction, (0.0, 0.0, 1.0))["Z"]
        center = vector("MULTIPLY", read(KALEIDOSCOPE, CENTER), frame.extent)
        local = frame.point - center
        x, y = folded(local["X"], local["Y"], mirrors=self.mirrors, angle=read(KALEIDOSCOPE, ANGLE), zoom=read(KALEIDOSCOPE, MAGNIFICATION), ns=EXPRESSIONS)
        s, t, _ = to_polar((offset["X"] / short + 0.5, offset["Y"] / short + 0.5, unit), EXPRESSIONS)
        u, v, _ = from_polar((frame.fraction["X"], frame.fraction["Y"], unit), EXPRESSIONS)
        unwrapped = vector("MULTIPLY_ADD", vector("DIVIDE", xyz(u - 0.5, v - 0.5), frame.extent), xyz(short, short, 0.0), (0.5, 0.5, 0.0))
        across, along = (offset["X"], offset["Y"]) if self.panorama.centered else (frame.fraction["X"], frame.fraction["Y"])
        rx, ry, rz, coverage = self.panorama.to_ray((across, along, unit), EXPRESSIONS)
        up = to_camera_space((0.0, 0.0, 1.0))
        angles = xyz(-math("ARCTAN2", -up["Z"], vector("LENGTH", xyz(up["X"], up["Y"]))), 0.0, -math("ARCTAN2", up["X"], up["Y"]))
        level = Expr.of(bpy.types.FunctionNodeEulerToRotation, angles, socket_type=bpy.types.NodeSocketRotation)
        ray = xyz(rx, ry, rz)
        turned = Expr.of(bpy.types.FunctionNodeRotateVector, ray, level, socket_type=bpy.types.NodeSocketVector) if self.panorama.upright else ray
        tiling, tiled = read(TILING, TILE_CENTER), read(TILING, COUNT)
        sampled = {
            KALEIDOSCOPE: frame.sampled(vector("DIVIDE", xyz(x, y) + center, frame.extent)),
            TILING: frame.sampled(vector("SCALE", frame.fraction - tiling, tiled) + tiling),
            POLAR: shell.menu(POLAR, CONVERSION, cases={TO_POLAR: frame.sampled(xyz(s, t)), TO_RECTANGULAR: frame.sampled(unwrapped)}),
            PANORAMIC: seen(turned, camera_info("Projection Matrix"), coverage),
        }
        return Ok(shell.menu(MODE, cases={panel.item: extended(shell.color, uv, read(panel, EXTENSION), clipped=True) for panel, uv in sampled.items()}))

    requested = staticmethod(precise)


# --- [OPERATIONS] -----------------------------------------------------------------------


def pin_quad(values: Mapping[Key, Value]) -> Outcome[Option[Quad]]:
    """Corner pin quad of entry input values while the pin is on."""
    top_left, top_right, bottom_right, bottom_left = (value(values, tuple[float, float], CORNER_PIN, corner) for corner in CORNERS)
    corners = paired(top_left, top_right, bottom_right, bottom_left)
    return combined(lambda corner_pin, corners: Some(Quad(corners=corners)) if corner_pin else NOTHING, value(values, bool, CORNER_PIN), corners)


def pinned_rows(identity: Identity, _scene: bpy.types.Scene, entry: CompositorOwner) -> Outcome[Mapping[Key, Value]]:
    """Derives the corner pin homography rows, the identity while the pin is off or its corners form no strictly convex map."""
    return captured(identity, entry).map(valued).bind(pin_quad).bind(lambda quad: quad.map(Homography.of).default_value(Ok(NOTHING))).map(pin_rows)


def checked(identity: Identity, scene: bpy.types.Scene, entry: Option[bpy.types.SceneCompositorEffect]) -> Outcome[None]:
    """Refuses enabled corner pins whose corners turn both ways, and a tilted view through a camera other than perspective."""

    def refused(values: Mapping[Key, Value]) -> Outcome[None]:
        concave = pin_quad(values).bind(
            lambda quad: (
                quad
                .filter(lambda held: not held.convex)
                .map(lambda held: Error(Fault.of(Reason.OUTSIDE, CORNER_PIN.key, held.corners, member="corners of a strictly convex quad")))
                .default_value(Ok(None))
            )
        )
        turned = paired(value(values, float, PERSPECTIVE, HEADING), value(values, float, PERSPECTIVE, ELEVATION)).bind(
            lambda turn: camera_type("PERSP").check(bpy.context, Some(scene)) if turn != (0.0, 0.0) else Ok(None)
        )
        return accumulated((concave, turned)).map(lambda _: None)

    return entry.map(lambda held: captured(identity, held).map(valued).bind(refused)).default_value(Ok(None))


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
projection: Final = CompositorEffect(
    Projection,
    interface=Interface(inputs=(MODE,), panels=MODES.panels),
    mix=Mix.RESULT,
    synonyms=("kaleidoscope", "mirror", "symmetry", "tile", "tiling", "repeat", "polar", "polar coordinates", "little planet", "panorama", "equirectangular", "fisheye", "projection"),
    main=path_key(KALEIDOSCOPE, MAGNIFICATION),
    usual=(0.5, 4.0),
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["projection", "transform"]

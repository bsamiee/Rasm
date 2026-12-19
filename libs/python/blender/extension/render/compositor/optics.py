"""Compositor optics and motion: camera projections, lens tilts, re-aiming, chief ray, circle of confusion, bokeh iris, clocks with frame holds, seeded noise streams, shutter poses, and motion trails."""

from collections.abc import Callable, Mapping
from types import MappingProxyType
from typing import Annotated, Final, Self

import bpy
from expression import Ok, Some
import msgspec
import numpy

from rasm.imaging.geometry.arithmetic import Namespace
from rasm.imaging.geometry.lenses import Aperture
from rasm.imaging.geometry.panoramas import ImagePoint
from rasm.imaging.sampling.tiles import SEED_BOUND
from rasm.records import accumulated, Count, Fault, joined, NonNegative, Outcome, Reason

from ...data.lifecycle.identity import Identity, Key
from ...data.rna import animation
from ...data.rna.animation import Animation, Keys
from ...data.rna.descriptors import Descriptor, Value
from ...data.rna.paths import id_path, RnaPath, Struct
from ...nodes.expressions import EXPRESSIONS, grouped, invert_rotation, project_point, rotate_vector
from ...nodes.graph import equal, Expr, inverted, math, Scalar, switched, Term, vector, xyz
from ...nodes.interface import fielded, Interface, InterfacePanel, item_key, Socket, StockInput
from .color_ops import with_alpha
from .effects import addressed, DerivedInputs, entry_values, keyed
from .geometry import dimensions, FrameSpace, rotated

# --- [TYPES] ----------------------------------------------------------------------------

type PointMap = Callable[[ImagePoint[Expr], Namespace[Expr, Expr]], ImagePoint[Expr]]

# --- [CONSTANTS] ------------------------------------------------------------------------

IRIS: Final = InterfacePanel.of(
    "iris",
    Interface(
        inputs=tuple(
            msgspec.structs.replace(
                socket,
                kind=StockInput(
                    node=bpy.types.CompositorNodeBokehImage,
                    input={Aperture.blades: "Flaps", Aperture.rotation: "Angle", Aperture.roundness: "Roundness", Aperture.obstruction: "Catadioptric Size"}[getattr(Aperture, socket.key)],
                ),
            )
            for socket in fielded(Aperture()).inputs
        )
    ),
    description="Bokeh iris outline",
)
FPS_PROP: Final = Descriptor.of(bpy.types.RenderSettings, ("fps",), bpy.types.IntProperty).prop
FPS_BASE_PROP: Final = Descriptor.of(bpy.types.RenderSettings, ("fps_base",), bpy.types.FloatProperty).prop
RATE: Final = Socket(key="frame_rate", kind=bpy.types.NodeSocketFloat, description="Scene frames per second", hide_in_modifier=True, default_value=FPS_PROP.default / FPS_BASE_PROP.default)
SEED: Final = Socket(key="seed", kind=bpy.types.NodeSocketInt, description="Number selecting the pattern", min_value=0, max_value=SEED_BOUND)
LENGTH: Final = Socket(key="length", kind=bpy.types.NodeSocketFloat, description="Shutter length in frames", hide_in_modifier=True)
OPENING: Final = Socket(key="opening", kind=bpy.types.NodeSocketFloat, description="Shutter opening relative to frame in shutter lengths", hide_in_modifier=True)
SHUTTER: Final = (LENGTH, OPENING)
OPENINGS: Final = MappingProxyType({"START": 0.0, "CENTER": -0.5, "END": -1.0})

# --- [MODELS] ---------------------------------------------------------------------------


class Sighted(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Frame fractions of a point or direction seen through the scene camera, whether it lies ahead of the camera, and its camera-space depth."""

    position: Expr
    ahead: Expr
    depth: Expr

    @classmethod
    def of(cls, target: Term, direction: Scalar) -> Self:
        """Projects an object's location, or its local Z axis as a direction at the clip end where `direction` holds, through the scene camera."""
        located = Expr(kind=bpy.types.GeometryNodeObjectInfo, inputs=(("Object", target),), socket="Location", socket_type=bpy.types.NodeSocketVector)
        axis = rotate_vector((0.0, 0.0, 1.0), located.at("Rotation", bpy.types.NodeSocketRotation))
        local = to_camera_space(switched(direction, located - camera_object("Location", bpy.types.NodeSocketVector), axis))
        position = seen(local, camera_info("Projection Matrix"))
        return cls(position=position, ahead=position["Z"], depth=switched(direction, -local["Z"], camera_info("Clip End")))


class Clock(msgspec.Struct, frozen=True, kw_only=True):
    """Clock speed and frame hold of animated parameters."""

    speed: Annotated[NonNegative, msgspec.Meta(description="Clock units per second, still at 0")] = 1.0
    hold: Annotated[Count, msgspec.Meta(description="Scene frames each clock value holds")] = 1

    def held(self, frame: float) -> float:
        """Returns scene `frame` held to the first frame of its hold."""
        return self.hold * float(numpy.floor(frame / self.hold))

    def clock(self, frame: float, rate_fps: float) -> float:
        """Returns clock units at held scene `frame` under `rate_fps` scene frames per second."""
        return self.speed * self.held(frame) / rate_fps

    def timed(self, scene: bpy.types.Scene) -> float:
        """Returns clock units at the scene's current frame, subframe included, under its frame rate."""
        return self.clock(scene.frame_current_final, rate(scene))


class Shutter(msgspec.Struct, frozen=True, kw_only=True):
    """Shutter length in frames and opening offset relative to frame."""

    length: float = 0.5
    opening: float = -0.5

    @classmethod
    def of(cls, scene: bpy.types.Scene) -> Self:
        """Reads shutter length and the opening offset `motion_blur_position` places in shutter lengths."""
        return cls(length=scene.render.motion_blur_shutter, opening=OPENINGS[scene.render.motion_blur_position])

    @property
    def values(self) -> dict[Key, Value]:
        """Shutter input values by socket key."""
        return {LENGTH.key: self.length, OPENING.key: self.opening}


class ShutterPoses(msgspec.Struct, frozen=True, kw_only=True):
    """Numeric sockets sampled at both shutter endpoints into hidden pose sockets keyed `pose_<side>_<key>`, the shutter beside them."""

    sockets: tuple[Socket, ...]

    @property
    def poses(self) -> tuple[Socket, ...]:
        """Hidden shutter sockets, then one hidden pose socket per posed socket and shutter endpoint."""
        return (*SHUTTER, *(msgspec.structs.replace(socket, key=self.key(side, socket.key), hide_in_modifier=True) for side in range(2) for socket in self.sockets))

    @staticmethod
    def key(side: int, key: Key) -> Key:
        """Pose input key of a socket at one shutter endpoint."""
        return item_key("pose", side, key)

    def posed(self, identity: Identity, scene: bpy.types.Scene, entry: bpy.types.SceneCompositorEffect) -> Outcome[dict[Key, Value]]:
        """Returns the scene shutter with both endpoint poses held at the entry's input values."""
        return entry_values(identity, entry, (socket.key for socket in self.sockets), lambda _key, val: Ok(val)).map(
            lambda values: {**Shutter.of(scene).values, **{self.key(side, key): val for side in range(2) for key, val in values.items()}}
        )

    def keyed(self, identity: Identity, scene: bpy.types.Scene, entry: bpy.types.SceneCompositorEffect) -> Outcome[tuple[Animation, ...]]:
        """Keys every pose component at its socket channel sampled at both fractional shutter endpoints of every rendered frame."""
        frames = tuple(map(float, range(scene.frame_start, scene.frame_end + 1)))
        lengths = animation.sampled(scene.render, ("motion_blur_shutter",), frames)
        opening = Shutter.of(scene).opening

        def baked(sampled_lengths: tuple[float, ...], identifiers: Mapping[Key, str]) -> Outcome[tuple[Animation, ...]]:
            moments = tuple(tuple(frame + (opening + side) * length for frame, length in zip(frames, sampled_lengths)) for side in range(2))
            sources = {socket.key: addressed(entry, identifiers, socket.key) for socket in self.sockets}

            def sampled(source: Struct, target: RnaPath, side: int) -> Outcome[tuple[Animation, ...]]:
                sizes = Descriptor.dimensions(source.bl_rna.properties["value"])
                members: tuple[RnaPath, ...] = tuple(("value", index) for index in range(sizes[0])) if sizes else (("value",),)
                return accumulated(
                    animation.sampled(source, member, moments[side]).map(lambda values: Animation(path=(*target, *member), source=Keys(points=tuple(zip(frames, values))))) for member in members
                )

            return accumulated(
                joined(
                    lambda source, path: sampled(source, path, side),
                    sources[socket.key],
                    addressed(entry, identifiers, self.key(side, socket.key)).bind(lambda target: id_path(target).to_result_with(lambda: Fault.of(Reason.ABSENT, target, member="value"))),
                )
                for socket in self.sockets
                for side in range(2)
            ).map(lambda channels: tuple(channel for held in channels for channel in held))

        return joined(baked, lengths, keyed(identity, entry).map(lambda held: held[1])) if self.sockets else lengths.map(lambda _: ())


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [CAMERA]


def active_camera() -> Expr:
    """Active Camera output keyed `camera`."""
    return Expr(kind=bpy.types.GeometryNodeInputActiveCamera, socket="Active Camera").keyed("camera")


def camera_info(socket: str) -> Expr:
    """Reads one Camera Info output of the scene camera, nodes keyed `camera` and `lens`."""
    return Expr(kind=bpy.types.GeometryNodeCameraInfo, inputs=(("Camera", active_camera()),), socket=socket).keyed("lens")


def camera_object(socket: str, socket_type: type[bpy.types.NodeSocket] = bpy.types.NodeSocketFloat, /) -> Expr:
    """Reads one Object Info output of the scene camera (world `Location`, `Rotation`) in a socket class's shape."""
    return Expr(kind=bpy.types.GeometryNodeObjectInfo, inputs=(("Object", active_camera()),), socket=socket, socket_type=socket_type)


def to_camera_space(direction: Term) -> Expr:
    """Turns a world vector into the scene camera's space by the inverse of its world rotation."""
    inverse = invert_rotation(camera_object("Rotation", bpy.types.NodeSocketRotation))
    return rotate_vector(direction, inverse)


def seen(local: Expr, lens: Expr, coverage: Scalar = 1.0) -> Expr:
    """Projects a camera-space point or direction through a projection matrix to frame fractions, its coverage in Z where it lies ahead of the camera and 0 behind."""
    position = vector("MULTIPLY_ADD", project_point(local, lens), (0.5, 0.5, 0.0), (0.5, 0.5, 0.0))
    return vector("MULTIPLY_ADD", (0.0, 0.0, 1.0), (local["Z"] < 0.0) * coverage, position)


def tilted(uv: Expr, lens: Expr, heading: Scalar, elevation: Scalar, *, forward: bool = False) -> Expr:
    """Maps positions through camera lens and YXZ tilt."""
    ray = project_point(vector("MULTIPLY_ADD", uv, (2.0, 2.0, 0.0), (-1.0, -1.0, 1.0)), inverted(lens))
    turned = (
        rotated(rotated(ray, elevation, axis="X_AXIS"), math("MULTIPLY", heading, -1.0), axis="Y_AXIS")
        if forward
        else rotated(rotated(ray, heading, axis="Y_AXIS"), math("MULTIPLY", elevation, -1.0), axis="X_AXIS")
    )
    return seen(turned, lens, uv["Z"])


def reaimed(fraction: Expr, lens: Expr, heading: Expr, elevation: Expr, share: Scalar, *, forward: bool) -> Expr:
    """Re-aims the camera of an overscanned frame, camera frame fractions in and out, identity at zero turn."""
    margin = math("MULTIPLY_ADD", share, -0.5, 0.5)
    device = vector("ADD", vector("MULTIPLY", vector("MULTIPLY_ADD", fraction, share, margin), (1.0, 1.0, 0.0)), (0.0, 0.0, 1.0))
    turned = tilted(device, lens, heading, elevation, forward=forward)
    position = vector("MULTIPLY", vector("DIVIDE", vector("SUBTRACT", turned, margin), share), (1.0, 1.0, 0.0))
    return switched((abs(heading) + abs(elevation)) > 0.0, fraction, vector("MULTIPLY_ADD", (0.0, 0.0, 1.0), fraction["Z"] * turned["Z"], position))


def confusion(depth: Expr, f_number: Expr, meters: Expr, limit: Scalar) -> Expr:
    """Thin-lens circle of confusion radius over the sensor's greater side at scene depths through the scene camera."""
    focal_length, sensor, distance = (camera_info(socket) for socket in ("Focal Length", "Sensor", "Focus Distance"))
    focal = focal_length * (0.001 / meters)
    gap = abs(distance - focal)
    radius = focal_length / math("MAXIMUM", sensor["X"], sensor["Y"]) * (focal * 0.5 / (f_number * gap)) * abs(math("DIVIDE", distance, depth) - 1.0)
    return switched(camera_info("Is Orthographic"), switched(equal(gap, 0.0), math("MINIMUM", radius, limit), limit), 0.0)


@grouped(kind=bpy.types.CompositorNodeTree, key=Some("chief_ray"))
def chief_ray(image: Annotated[Expr, bpy.types.NodeSocketColor]) -> Mapping[Key, Expr]:
    """Cosine between the scene camera's axis and the ray through each pixel of an image of its frame, sensor fit and shift included."""
    pixel = FrameSpace.of(image, 1.0).fraction
    inverse = inverted(camera_info("Projection Matrix"))
    near, middle = (project_point(vector("MULTIPLY_ADD", pixel, (2.0, 2.0, 0.0), (-1.0, -1.0, plane)), inverse) for plane in (-1.0, 0.0))
    return {"cosine": abs(vector("NORMALIZE", middle - near)["Z"])}


# --- [MAPS]


def mapped(position: Expr, transform: PointMap) -> Expr:
    """Evaluates an imaging point map over the components of a position vector, coverage in Z."""
    s, t, coverage = transform((position["X"], position["Y"], position["Z"]), EXPRESSIONS)
    return xyz(s, t, coverage)


def radial(frame: FrameSpace, transform: PointMap) -> Expr:
    """Maps displayed frame positions through a radial lens map of unit aspect, displayed offsets from the frame center entering as fractions about 0.5."""
    held = mapped(vector("ADD", frame.point - frame.extent * 0.5, (0.5, 0.5, 1.0)), transform)
    fraction = vector("DIVIDE", xyz(held["X"] - 0.5, held["Y"] - 0.5) + frame.extent * 0.5, frame.extent)
    return xyz(fraction["X"], fraction["Y"], held["Z"])


# --- [IRIS]


def iris(read: Callable[[Socket], Scalar], shift: Scalar = 0.0) -> Expr:
    """Builds the Bokeh Image node of the `IRIS` aperture with a bokeh color shift."""
    inputs = tuple((stock.input, read(socket)) for socket in IRIS.inputs for stock in socket.stock.to_list())
    return Expr(kind=bpy.types.CompositorNodeBokehImage, inputs=(*inputs, ("Color Shift", shift)), socket="Image", socket_type=bpy.types.NodeSocketColor)


# --- [MOTION]


def rate(scene: bpy.types.Scene) -> float:
    """Returns the scene's frames per second, `fps` over `fps_base`."""
    return scene.render.fps / scene.render.fps_base


def clocked(read: Callable[[Socket], Scalar], panel: InterfacePanel) -> Expr:
    """Clock units of a clock panel's speed at the scene frame held `hold` frames at a time, timed through the derived `RATE` input."""
    speed, hold = (read(panel.socket(field)) for field in (Clock.speed, Clock.hold))
    return clock(speed, hold, read(RATE))


def clock(speed: Scalar, hold: Scalar, rate_fps: Scalar) -> Expr:
    """Clock units of a speed at the scene frame held `hold` frames at a time."""
    frame = Expr(kind=bpy.types.CompositorNodeSceneTime, socket="Frame")
    held = math("MULTIPLY", math("FLOOR", math("DIVIDE", frame, hold)), hold)
    return math("MULTIPLY", math("DIVIDE", held, rate_fps), speed)


def hashed(seed: Scalar, noise: Scalar, pattern: Scalar = 0, instance: Scalar = 0) -> Expr:
    """Builds the seeded uniform of one noise, each component in [0, 1]."""
    return Expr(
        kind=bpy.types.ShaderNodeTexWhiteNoise,
        inputs=(("Vector", xyz(seed, noise, pattern)), ("W", instance)),
        members={"noise_dimensions": "4D"},
        socket="Color",
        socket_type=bpy.types.NodeSocketColor,
    )


def origin(seed: Scalar, noise: Scalar, pattern: Scalar = 0, instance: Scalar = 0) -> Expr:
    """Builds the decorrelation origin of one noise, its `hashed` uniform spread over 256 units per axis."""
    return vector("SCALE", hashed(seed, noise, pattern, instance), 256.0)


def trailed(image: Expr, source: Scalar, opened: Expr, stepped: Expr) -> Expr:
    """Smears an associated image along the motion between shutter endpoints through Directional Blur, normalized by the trail's own coverage."""
    sides = dimensions(source)
    translation = vector("MULTIPLY", vector("SUBTRACT", opened, (0.5, 0.5, 1.0)), sides)
    factor = vector("MULTIPLY", vector("SUBTRACT", stepped, opened), sides)
    scale, rotation, length, diagonal = vector("LENGTH", factor), math("ARCTAN2", factor["Y"], factor["X"]), vector("LENGTH", translation), vector("LENGTH", sides)
    settings = (
        ("Scale", scale),
        ("Rotation", rotation),
        ("Translation Amount", length / (scale * diagonal)),
        ("Translation Direction", math("ARCTAN2", translation["Y"], -translation["X"])),
        ("Samples", math("CEIL", math("LOGARITHM", length + (abs(scale - 1.0) + abs(rotation)) * diagonal, 2.0))),
    )

    def blurred(held: Expr) -> Expr:
        return Expr(kind=bpy.types.CompositorNodeDBlur, inputs=(("Image", held), ("Center", (0.5, 0.5)), *settings), socket="Image", socket_type=bpy.types.NodeSocketColor)

    unit = vector(
        "ADD", vector("SCALE", Expr(kind=bpy.types.CompositorNodeImageCoordinates, inputs=(("Image", source),), socket="Pixel", socket_type=bpy.types.NodeSocketVector), 0.0), (1.0, 1.0, 1.0)
    )
    trail, coverage = blurred(image), blurred(with_alpha(unit, 1.0))
    return with_alpha(vector("DIVIDE", trail, coverage), trail["Alpha"] / coverage["Alpha"])


# --- [COMPOSITION] ----------------------------------------------------------------------

CLOCK: Final = InterfacePanel.of("clock", Clock())
timing: Final = DerivedInputs(of=lambda _identity, scene, _entry: Ok({RATE.key: rate(scene)}), sockets=(RATE,), reads=((bpy.types.RenderSettings, FPS_PROP), (bpy.types.RenderSettings, FPS_BASE_PROP)))
shutter: Final = DerivedInputs(
    of=lambda _identity, scene, _entry: Ok(Shutter.of(scene).values),
    sockets=SHUTTER,
    reads=tuple((bpy.types.RenderSettings, bpy.types.RenderSettings.bl_rna.properties[name]) for name in ("motion_blur_shutter", "motion_blur_position")),
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "CLOCK",
    "IRIS",
    "LENGTH",
    "OPENING",
    "RATE",
    "SEED",
    "SHUTTER",
    "Clock",
    "PointMap",
    "Shutter",
    "ShutterPoses",
    "Sighted",
    "camera_info",
    "camera_object",
    "chief_ray",
    "clock",
    "clocked",
    "confusion",
    "hashed",
    "iris",
    "mapped",
    "origin",
    "radial",
    "rate",
    "reaimed",
    "seen",
    "shutter",
    "tilted",
    "timing",
    "to_camera_space",
    "trailed",
]

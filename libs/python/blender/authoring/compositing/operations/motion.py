"""Compositor clocks, noise streams, shutter poses, and motion trails."""

from collections.abc import Callable
from math import floor
from types import MappingProxyType
from typing import Annotated, Final, Self

import bpy
from expression import Ok
import msgspec

from rasm.addons.addon import Addon
from rasm.compositing.color.transforms import with_alpha
from rasm.compositing.effects.inputs import CompositorOwner, DerivedInputs, entry_values
from rasm.compositing.operations.coordinates import dimensions
from rasm.datablocks.animation import curves
from rasm.datablocks.animation.curves import Animation, Keyframes
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.paths import RnaPath
from rasm.datablocks.rna.structs import BpyStruct, path_from_id
from rasm.datablocks.rna.values import Value
from rasm.nodes.expressions.terms import Expr, Input, math, Scalar, vector, xyz
from rasm.nodes.interfaces.declarations import InterfacePanel
from rasm.nodes.interfaces.keys import InterfaceKeys
from rasm.nodes.interfaces.ports import Socket
from rasm.nodes.interfaces.records import item_key
from rasm.rasters.sampling.noise import SEED_BOUND
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.fields import Count, Identifier, NonNegative

# --- [VALUES] ---------------------------------------------------------------------------

FPS_PROP: Final = Descriptor.of(bpy.types.RenderSettings, ("fps",), bpy.types.IntProperty).prop
FPS_BASE_PROP: Final = Descriptor.of(bpy.types.RenderSettings, ("fps_base",), bpy.types.FloatProperty).prop
RATE: Final = Socket(key="frame_rate", kind=bpy.types.NodeSocketFloat, description="Scene frames per second", hide_in_modifier=True, default_value=FPS_PROP.default / FPS_BASE_PROP.default)
SEED: Final = Socket(key="seed", kind=bpy.types.NodeSocketInt, description="Number selecting the pattern", min_value=0, max_value=SEED_BOUND)
LENGTH: Final = Socket(key="length", kind=bpy.types.NodeSocketFloat, description="Shutter length in frames", hide_in_modifier=True)
OPENING: Final = Socket(key="opening", kind=bpy.types.NodeSocketFloat, description="Shutter opening relative to frame in shutter lengths", hide_in_modifier=True)
SHUTTER: Final = (LENGTH, OPENING)
OPENINGS: Final = MappingProxyType({"START": 0.0, "CENTER": -0.5, "END": -1.0})

# --- [TYPES] ----------------------------------------------------------------------------


class Clock(msgspec.Struct, frozen=True, kw_only=True):
    """Speed of a moving pattern, and how many frames it holds still between changes."""

    speed: Annotated[Input[NonNegative], msgspec.Meta(description="Clock units per second, still at 0")] = 1.0
    hold: Annotated[Input[Count], msgspec.Meta(description="Scene frames each clock value holds")] = 1

    def time(self) -> Expr:
        """Clock units at the frame being composited, read inside a graph."""
        frame = Expr(kind=bpy.types.CompositorNodeSceneTime, socket="Frame")
        return frame.at("Seconds") * (held_frame(frame, self.hold) / frame) * self.speed

    def held(self, frame: float) -> float:
        """Returns scene `frame` held to the first frame of its hold, from a clock holding values."""
        match self.hold:
            case int(hold):
                return float(hold * floor(frame / hold))
            case bound:
                raise TypeError(f"hold reads {bound.kind.__name__}, not a value")

    def clock(self, frame: float, rate_fps: float) -> float:
        """Returns clock units at held scene `frame` under `rate_fps` scene frames per second, from a clock holding values."""
        match self.speed:
            case float() | int() as speed:
                return speed * self.held(frame) / rate_fps
            case bound:
                raise TypeError(f"speed reads {bound.kind.__name__}, not a value")

    def timed(self, scene: bpy.types.Scene) -> float:
        """Returns clock units at the scene's current frame, subframe included, under its frame rate."""
        return self.clock(scene.frame_current_final, rate(scene))


CLOCK: Final = InterfacePanel.of("clock", Clock())


class Shutter(msgspec.Struct, frozen=True, kw_only=True):
    """Shutter length in frames and opening offset relative to frame."""

    length: float = 0.5
    opening: float = -0.5

    @classmethod
    def of(cls, scene: bpy.types.Scene) -> Self:
        """Reads shutter length and the opening offset `motion_blur_position` places in shutter lengths."""
        return cls(length=scene.render.motion_blur_shutter, opening=OPENINGS[scene.render.motion_blur_position])

    @property
    def values(self) -> dict[Identifier, Value]:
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
    def key(side: int, key: Identifier) -> Identifier:
        """Pose input key of a socket at one shutter endpoint."""
        return item_key("pose", side, key)

    def posed(self, addon: Addon, scene: bpy.types.Scene, entry: CompositorOwner) -> Outcome[dict[Identifier, Value]]:
        """Returns the scene shutter with both endpoint poses held at the entry's input values."""
        return entry_values(addon, entry, (socket.key for socket in self.sockets), lambda _key, val: Ok(val)).map(
            lambda values: {**Shutter.of(scene).values, **{self.key(side, key): val for side in range(2) for key, val in values.items()}}
        )

    def keyed(self, addon: Addon, scene: bpy.types.Scene, entry: bpy.types.SceneCompositorEffect) -> Outcome[tuple[Animation[Keyframes], ...]]:
        """Keys every pose component at its socket channel sampled at both fractional shutter endpoints of every rendered frame."""
        frames = tuple(map(float, range(scene.frame_start, scene.frame_end + 1)))
        lengths = curves.sample(scene.render, ("motion_blur_shutter",), frames)
        opening = Shutter.of(scene).opening

        def baked(sampled_lengths: tuple[float, ...], keys: InterfaceKeys) -> Outcome[tuple[Animation[Keyframes], ...]]:
            moments = tuple(tuple(frame + (opening + side) * length for frame, length in zip(frames, sampled_lengths)) for side in range(2))
            sources = {socket.key: keys.bound(entry, socket.key) for socket in self.sockets}

            def sampled(source: BpyStruct, target: RnaPath, side: int) -> Outcome[tuple[Animation[Keyframes], ...]]:
                sizes = Descriptor.dimensions(source.bl_rna.properties["value"])
                members: tuple[RnaPath, ...] = tuple(("value", index) for index in range(sizes[0])) if sizes else (("value",),)
                return accumulated(
                    curves.sample(source, member, moments[side]).map(lambda values: Animation(path=(*target, *member), source=Keyframes(points=tuple(zip(frames, values, strict=True)))))
                    for member in members
                )

            return accumulated(
                combined(
                    sources[socket.key], keys.bound(entry, self.key(side, socket.key)).bind(lambda target: path_from_id(target).to_result_with(lambda: Fault.of(Reason.ABSENT, target, member="value")))
                ).bind(lambda source, path: sampled(source, path, side))
                for socket in self.sockets
                for side in range(2)
            ).map(lambda channels: tuple(channel for held in channels for channel in held))

        return combined(lengths, InterfaceKeys.of_owner(entry, addon.manifest.id)).bind(baked) if self.sockets else lengths.map(lambda _: ())


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [CLOCKS]


def rate(scene: bpy.types.Scene) -> float:
    """Returns the scene's frames per second, `fps` over `fps_base`."""
    return scene.render.fps / scene.render.fps_base


def clocked(read: Callable[[Socket], Scalar], panel: InterfacePanel) -> Expr:
    """Uses the compositor's own frame and elapsed seconds to hold a clock panel's time."""
    speed, hold = (read(panel.socket(field)) for field in (Clock.speed, Clock.hold))
    frame = Expr(kind=bpy.types.CompositorNodeSceneTime, socket="Frame")
    return frame.at("Seconds") * (held_frame(frame, hold) / frame) * speed


def clock(speed: Scalar, hold: Scalar, rate_fps: Scalar) -> Expr:
    """Clock units of a speed at the scene frame held `hold` frames at a time."""
    frame = Expr(kind=bpy.types.CompositorNodeSceneTime, socket="Frame")
    return held_frame(frame, hold) / rate_fps * speed


def held_frame(frame: Scalar, hold: Scalar, /) -> Expr:
    return math("MULTIPLY", math("FLOOR", math("DIVIDE", frame, hold)), hold)


timing: Final = DerivedInputs(of=lambda _addon, scene, _entry: Ok({RATE.key: rate(scene)}), sockets=(RATE,), reads=((bpy.types.RenderSettings, FPS_PROP), (bpy.types.RenderSettings, FPS_BASE_PROP)))

# --- [NOISE]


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


# --- [SHUTTERS]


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


shutter: Final = DerivedInputs(
    of=lambda _addon, scene, _entry: Ok(Shutter.of(scene).values),
    sockets=SHUTTER,
    reads=tuple((bpy.types.RenderSettings, bpy.types.RenderSettings.bl_rna.properties[name]) for name in ("motion_blur_shutter", "motion_blur_position")),
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["CLOCK", "LENGTH", "OPENING", "RATE", "SEED", "Clock", "Shutter", "ShutterPoses", "clock", "clocked", "hashed", "origin", "rate", "shutter", "timing", "trailed"]

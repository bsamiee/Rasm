"""Clocks, shutters and waves an effect moves by, noise that changes with them, and the trail motion leaves."""

from enum import auto, Enum
from math import floor, tau
from types import MappingProxyType
from typing import Annotated, Final, Self

import bpy
from expression import Ok
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.addons.addon import Addon
from rasm.compositing.effects.inputs import CompositorOwner, DerivedInputs, entry_values
from rasm.compositing.operations.coordinates import dimensions
from rasm.datablocks.animation import curves
from rasm.datablocks.animation.curves import Animation, Keyframes
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.structs import BpyStruct, path_from_id
from rasm.datablocks.rna.values import Value
from rasm.nodes.expressions import array_api
from rasm.nodes.expressions.conditions import menu_switches, switch
from rasm.nodes.expressions.values import combine_xyz, Expr, Input, math, set_alpha, vector_math
from rasm.nodes.interfaces.controls import item_key
from rasm.nodes.interfaces.sockets import Socket
from rasm.nodes.trees.keys import KeyedTree
from rasm.rasters.arithmetic import periodic
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.fields import Count, Identifier, NonNegative

# --- [VALUES] ---------------------------------------------------------------------------

FPS_PROP: Final = Descriptor.of(bpy.types.RenderSettings, "fps", bpy.types.IntProperty).prop
FPS_BASE_PROP: Final = Descriptor.of(bpy.types.RenderSettings, "fps_base", bpy.types.FloatProperty).prop
RATE: Final = Socket(key="frame_rate", kind=bpy.types.NodeSocketFloat, description="Scene frames per second", hide_in_modifier=True, default_value=FPS_PROP.default / FPS_BASE_PROP.default)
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
        return self.elapsed(self.held(frame), rate_fps)

    def elapsed(self, frames: float, rate_fps: float) -> float:
        """Returns clock units that pass in `frames` under `rate_fps` scene frames per second, from a clock holding values."""
        match self.speed:
            case float() | int() as speed:
                return speed * frames / rate_fps
            case bound:
                raise TypeError(f"speed reads {bound.kind.__name__}, not a value")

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

    def keyed(self, addon: Addon, scene: bpy.types.Scene, entry: bpy.types.SceneCompositorEffect) -> Outcome[tuple[Animation, ...]]:
        """Keys every pose component at its socket channel sampled at both fractional shutter endpoints of every rendered frame."""
        frames = tuple(map(float, range(scene.frame_start, scene.frame_end + 1)))
        lengths = curves.sample(scene.render, "motion_blur_shutter", frames)
        opening = Shutter.of(scene).opening

        def baked(sampled_lengths: NDArray[numpy.float64], keys: KeyedTree) -> Outcome[tuple[Animation, ...]]:
            moments = tuple((numpy.asarray(frames) + (opening + side) * sampled_lengths).tolist() for side in range(2))
            sources = {socket.key: keys.bound(entry, socket.key) for socket in self.sockets}

            def sampled(source: BpyStruct, target: str, side: int) -> Outcome[Animation]:
                return curves.sample(source, "value", moments[side]).map(lambda values: Animation(path=f"{target}.value", source=Keyframes(frames=frames, values=values)))

            return accumulated(
                combined(
                    sources[socket.key], keys.bound(entry, self.key(side, socket.key)).bind(lambda target: path_from_id(target).to_result_with(lambda: Fault.of(Reason.ABSENT, target, member="value")))
                ).bind(lambda source, path: sampled(source, path, side))
                for socket in self.sockets
                for side in range(2)
            )

        return combined(lengths, KeyedTree.used_by(entry, addon.manifest.id)).bind(baked) if self.sockets else lengths.map(lambda _: ())


class WaveForm(Enum):
    """Rise and fall within one wave."""

    SINE = auto()
    SAW = auto()
    TRIANGLE = auto()


class Oscillation(msgspec.Struct, frozen=True, kw_only=True):
    """Shape of each wave, and its travel while the clock runs."""

    form: Annotated[Input[WaveForm], msgspec.Meta(description="Rise and fall within one wave")] = WaveForm.SINE
    steps: Annotated[Input[int], msgspec.Meta(ge=0, description="Hard steps each wave is cut into, smooth at 0")] = 0
    phase: Annotated[Input[float], msgspec.Meta(description="Shift along the wave, one wave per turn", extra={"unit": "rad"})] = 0.0
    clock: Clock = Clock(speed=0.0)

    def levels(self, *places: Expr) -> tuple[Expr, ...]:
        """Height from 0 to 1 at places counted in waves."""
        moved = tuple(place + (math("DIVIDE", self.phase, tau) - self.clock.time()) for place in places)
        cases = {form: tuple(periodic(kind, place, array_api) for place in moved) for form, kind in ((WaveForm.SINE, "SIN"), (WaveForm.SAW, "SAW"), (WaveForm.TRIANGLE, "TRI"))}
        smooth = menu_switches(self.form, cases)
        return tuple(switch(self.steps, level, math("MINIMUM", math("FLOOR", level * math("ADD", self.steps, 1.0)) / self.steps, 1.0)) for level in smooth)


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [CLOCKS]


def rate(scene: bpy.types.Scene) -> float:
    """Returns the scene's frames per second, `fps` over `fps_base`."""
    return scene.render.fps / scene.render.fps_base


def held_frame(frame: Input[float], hold: Input[float], /) -> Expr:
    return math("MULTIPLY", math("FLOOR", math("DIVIDE", frame, hold)), hold)


timing: Final = DerivedInputs(of=lambda _addon, scene, _entry: Ok({RATE.key: rate(scene)}), sockets=(RATE,), reads=((bpy.types.RenderSettings, FPS_PROP), (bpy.types.RenderSettings, FPS_BASE_PROP)))


# --- [NOISE]


def hashed(seed: Input[float], noise: Input[float], pattern: Input[float] = 0, instance: Input[float] = 0) -> Expr:
    """Builds the seeded uniform of one noise, each component in [0, 1]."""
    return Expr(
        kind=bpy.types.ShaderNodeTexWhiteNoise,
        inputs=(("Vector", combine_xyz(seed, noise, pattern)), ("W", instance)),
        members={"noise_dimensions": "4D"},
        socket="Color",
        socket_type=bpy.types.NodeSocketColor,
    )


def origin(seed: Input[float], noise: Input[float], pattern: Input[float] = 0, instance: Input[float] = 0) -> Expr:
    """Builds the decorrelation origin of one noise, its `hashed` uniform spread over 256 units per axis."""
    return vector_math("SCALE", hashed(seed, noise, pattern, instance), 256.0)


# --- [SHUTTERS]


def trailed(image: Expr, source: Input[float], opened: Expr, stepped: Expr) -> Expr:
    """Smears an associated image along the motion between shutter endpoints through Directional Blur, normalized by the trail's own coverage."""
    sides = dimensions(source)
    translation = vector_math("MULTIPLY", vector_math("SUBTRACT", opened, (0.5, 0.5, 1.0)), sides)
    factor = vector_math("MULTIPLY", vector_math("SUBTRACT", stepped, opened), sides)
    scale, rotation, length, diagonal = vector_math("LENGTH", factor), math("ARCTAN2", factor["Y"], factor["X"]), vector_math("LENGTH", translation), vector_math("LENGTH", sides)
    settings = (
        ("Scale", scale),
        ("Rotation", rotation),
        ("Translation Amount", length / (scale * diagonal)),
        ("Translation Direction", math("ARCTAN2", translation["Y"], -translation["X"])),
        ("Samples", math("CEIL", math("LOGARITHM", length + (abs(scale - 1.0) + abs(rotation)) * diagonal, 2.0))),
    )

    def blurred(held: Expr) -> Expr:
        return Expr(kind=bpy.types.CompositorNodeDBlur, inputs=(("Image", held), ("Center", (0.5, 0.5)), *settings), socket="Image", socket_type=bpy.types.NodeSocketColor)

    unit = vector_math(
        "ADD", vector_math("SCALE", Expr(kind=bpy.types.CompositorNodeImageCoordinates, inputs=(("Image", source),), socket="Pixel", socket_type=bpy.types.NodeSocketVector), 0.0), (1.0, 1.0, 1.0)
    )
    trail, coverage = blurred(image), blurred(set_alpha(unit, 1.0))
    return set_alpha(vector_math("DIVIDE", trail, coverage), trail["Alpha"] / coverage["Alpha"])


shutter: Final = DerivedInputs(
    of=lambda _addon, scene, _entry: Ok(Shutter.of(scene).values),
    sockets=SHUTTER,
    reads=tuple((bpy.types.RenderSettings, bpy.types.RenderSettings.bl_rna.properties[name]) for name in ("motion_blur_shutter", "motion_blur_position")),
)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["LENGTH", "OPENING", "RATE", "Clock", "Oscillation", "Shutter", "ShutterPoses", "WaveForm", "hashed", "origin", "rate", "shutter", "timing", "trailed"]

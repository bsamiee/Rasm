"""Clocks, shutters and waves an effect moves by, random patterns that change with the frame, and the trail motion leaves."""

from enum import auto, Enum
from math import floor, tau
from types import MappingProxyType
from typing import Annotated, Final, Self, TYPE_CHECKING

import bpy
from expression import Ok
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.compositing.effects.declaration import DerivedInputs
from rasm.compositing.operations.coordinates import dimensions
from rasm.datablocks.animation import curves
from rasm.datablocks.animation.curves import Keyframes
from rasm.datablocks.rna.values import Value
from rasm.nodes.expressions import array_api
from rasm.nodes.expressions.conditions import menu_switches, switch
from rasm.nodes.expressions.values import combine_xyz, Expr, Input, math, set_alpha, vector_math
from rasm.nodes.interfaces.controls import controls, item_key
from rasm.nodes.interfaces.sockets import Socket
from rasm.nodes.settings.contents import EditorSettings
from rasm.rasters.arithmetic import periodic
from rasm.rasters.sampling.noise import Seed
from rasm.records.faults import accumulated, Outcome
from rasm.records.fields import Count, Identifier, NonNegative

if TYPE_CHECKING:
    from rasm.compositing.effects.entries import PlacedEffect

# --- [VALUES] ---------------------------------------------------------------------------

OPENINGS: Final = MappingProxyType({"START": 0.0, "CENTER": -0.5, "END": -1.0})

# --- [TYPES] ----------------------------------------------------------------------------


class RandomPattern(msgspec.Struct, frozen=True, kw_only=True):
    """Random draws, and how many frames each pattern of them stays. It counts frames of the scene, so none repeats or skips at another frame rate."""

    seed: Input[Seed] = 0
    hold: Annotated[Input[int], msgspec.Meta(ge=0, description="Frames each pattern stays, the whole shot at 0", extra={"usual": (0, 4)})] = 1

    @property
    def index(self) -> Expr:
        """Number of the pattern at the frame being composited, as a hold of 0 divides to 0 in a node."""
        return math("FLOOR", frame_number() / self.hold)

    def offset(self, noise: int, instance: Input[float] = 0) -> Expr:
        """Place where one noise starts, read inside a graph."""
        return random_offset(self.seed, float(noise), self.index, instance)

    def at(self, scene: bpy.types.Scene, /) -> tuple[int, int]:
        """Returns the seed, and the number of the pattern at the current frame of a scene, from a record holding values."""
        match self.seed, self.hold:
            case int(seed), int(hold):
                return seed, scene.frame_current // hold if hold else 0
            case bound:
                raise TypeError(f"seed and hold read {bound}, not values")


class Clock(msgspec.Struct, frozen=True, kw_only=True):
    """Speed of a moving pattern, and how many frames it holds still between changes."""

    speed: Annotated[Input[NonNegative], msgspec.Meta(description="Clock units per second, still at 0")] = 1.0
    hold: Annotated[Input[Count], msgspec.Meta(description="Scene frames each clock value holds")] = 1

    def time(self) -> Expr:
        """Clock units at the frame being composited, read inside a graph."""
        frame = frame_number()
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
    """The scene's shutter, and the rate its frames run at."""

    length: Annotated[float, msgspec.Meta(description="Shutter length in frames")] = 0.5
    opening: Annotated[float, msgspec.Meta(description="Shutter opening relative to frame in shutter lengths")] = -0.5
    rate: Annotated[float, msgspec.Meta(description="Scene frames per second")] = 24.0

    @classmethod
    def of(cls, scene: bpy.types.Scene) -> Self:
        """Reads the frame rate, the shutter length and the opening offset `motion_blur_position` places in shutter lengths."""
        return cls(length=scene.render.motion_blur_shutter, opening=OPENINGS[scene.render.motion_blur_position], rate=rate(scene))


SHUTTER: Final = tuple(msgspec.structs.replace(socket, key=key) for key, part in controls(Shutter(), Shutter) for socket in part.socket.to_list())


class ShutterPoses(msgspec.Struct, frozen=True, kw_only=True):
    """Numeric sockets sampled at both shutter endpoints into hidden pose sockets keyed `pose_<side>_<key>`, those of `SHUTTER` beside them."""

    sockets: tuple[Socket, ...]

    @property
    def derived(self) -> DerivedInputs:
        """Hidden inputs of the shutter and of both poses, written again when the scene's shutter or frame rate changes."""
        poses = (msgspec.structs.replace(socket, key=self.key(side, socket.key)) for side in range(2) for socket in self.sockets)
        settings = ("motion_blur_shutter", "motion_blur_position", "fps", "fps_base")
        return DerivedInputs(of=self.posed, sockets=(*SHUTTER, *poses), reads=tuple((bpy.types.RenderSettings, bpy.types.RenderSettings.bl_rna.properties[name]) for name in settings))

    @staticmethod
    def key(side: int, key: Identifier) -> Identifier:
        """Pose input key of a socket at one shutter endpoint."""
        return item_key("pose", side, key)

    def posed(self, placed: "PlacedEffect", /) -> Outcome[dict[Identifier, Value]]:
        """Returns the scene shutter with both endpoint poses held at the values the effect has now."""
        shown = frozenset(socket.key for socket in self.sockets)
        return placed.values().map(
            lambda values: {
                **{item_key(Shutter, name): value for name, value in msgspec.structs.asdict(Shutter.of(placed.scene)).items()},
                **{self.key(side, key): value for side in range(2) for key, value in values.items() if key in shown and not isinstance(value, EditorSettings)},
            }
        )

    def keyed(self, placed: "PlacedEffect", /) -> Outcome[dict[Identifier, Keyframes]]:
        """Keys every pose at what its input holds when the shutter opens and closes, on each frame of the scene."""
        scene = placed.scene
        frames = tuple(map(float, range(scene.frame_start, scene.frame_end + 1)))
        opening = Shutter.of(scene).opening

        def baked(lengths: NDArray[numpy.float64]) -> Outcome[dict[Identifier, Keyframes]]:
            moments = tuple((numpy.asarray(frames) + (opening + side) * lengths).tolist() for side in range(2))

            def sampled(socket: Socket, side: int) -> Outcome[tuple[Identifier, Keyframes]]:
                values = placed.input(socket.key).bind(lambda source: curves.sample(source, "value", moments[side]))
                return values.map(lambda held: (self.key(side, socket.key), Keyframes(frames=frames, values=held)))

            return accumulated(sampled(socket, side) for socket in self.sockets for side in range(2)).map(dict[Identifier, Keyframes])

        return curves.sample(scene.render, "motion_blur_shutter", frames).bind(baked) if self.sockets else Ok({})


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


def frame_number() -> Expr:
    """Reads the frame being composited, a whole number."""
    return Expr(kind=bpy.types.CompositorNodeSceneTime, socket="Frame")


def held_frame(frame: Input[float], hold: Input[float], /) -> Expr:
    return math("MULTIPLY", math("FLOOR", math("DIVIDE", frame, hold)), hold)


# --- [NOISE]


def random_values(seed: Input[float], noise: Input[float], pattern: Input[float] = 0, instance: Input[float] = 0) -> Expr:
    """Builds three uniform values from 0 to 1 of one noise, the same for the same seed, pattern and instance."""
    return Expr(
        kind=bpy.types.ShaderNodeTexWhiteNoise,
        inputs=(("Vector", combine_xyz(seed, noise, pattern)), ("W", instance)),
        members={"noise_dimensions": "4D"},
        socket="Color",
        socket_type=bpy.types.NodeSocketColor,
    )


def random_offset(seed: Input[float], noise: Input[float], pattern: Input[float] = 0, instance: Input[float] = 0) -> Expr:
    """Builds the place where a noise starts, up to 256 units along each axis, so that two noises share no shape."""
    return vector_math("SCALE", random_values(seed, noise, pattern, instance), 256.0)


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


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["SHUTTER", "Clock", "Oscillation", "RandomPattern", "Shutter", "ShutterPoses", "WaveForm", "frame_number", "random_offset", "random_values", "rate", "trailed"]

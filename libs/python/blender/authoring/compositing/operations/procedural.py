"""Procedural texture bases, their controls, and their graph expressions."""

from collections.abc import Mapping
from enum import auto
from math import pi, tau
from typing import Annotated, Final, get_args

import bpy
import msgspec

from rasm.compositing.effects.inputs import chosen, path_key, Step
from rasm.compositing.operations.motion import origin
from rasm.datablocks.rna.enums import DescribedEnum
from rasm.datablocks.rna.values import Value
from rasm.nodes.expressions import textures
from rasm.nodes.expressions.conditions import menu_switches, switch
from rasm.nodes.expressions.values import combine_xyz, Expr, Input, math, vector_math
from rasm.nodes.interfaces.controls import decode_controls, item_key
from rasm.nodes.interfaces.menus import MenuItem, MenuItems
from rasm.nodes.interfaces.panels import Interface, InterfacePanel
from rasm.nodes.interfaces.sockets import Socket
from rasm.rasters.sampling.noise import Seed
from rasm.records.faults import combined, Outcome
from rasm.records.fields import Identifier, Positive
from rasm.records.structs import Case

# --- [TYPES] ----------------------------------------------------------------------------

type Basis = Perlin | Voronoi | Wave | Gabor | Magic | White


class Perlin(Case, frozen=True, kw_only=True):
    """Fractal Perlin noise over greater frame sides cut to a density."""

    texture: textures.Noise = textures.Noise(noise_dimensions="4D", scale=1.0)
    stretch: Annotated[Positive, msgspec.Meta(description="Feature height over width")] = 1.0
    cut: textures.MapRange = textures.MapRange()


class Voronoi(Case, frozen=True, kw_only=True):
    """Cellular distances over greater frame sides cut to a density."""

    texture: textures.Voronoi = textures.Voronoi(voronoi_dimensions="4D", normalize=True, scale=10.0)
    cell_color: Annotated[bool, msgspec.Meta(description="Cell red sets tone, green scales density")] = False
    cut: textures.MapRange = textures.MapRange(interpolation_type="SMOOTHSTEP")

    @property
    def feature_cells(self) -> textures.Voronoi:
        """Cells whose `Color` belongs to the nearest feature, F1 Euclidean cells where the feature holds no `Color` output."""
        return msgspec.structs.replace(self.texture, feature="F1", distance="EUCLIDEAN") if self.texture.feature in {"DISTANCE_TO_EDGE", "N_SPHERE_RADIUS"} else self.texture


class Wave(Case, frozen=True, kw_only=True):
    """Bands or rings of a periodic profile over greater frame sides cut to a density."""

    texture: textures.Wave = textures.Wave(rings_direction="Z", scale=pi)
    cut: textures.MapRange = textures.MapRange(interpolation_type="SMOOTHSTEP")


class Gabor(Case, frozen=True, kw_only=True):
    """Sparse windowed oscillations over greater frame sides cut to a density."""

    texture: textures.Gabor = textures.Gabor(gabor_type="3D", scale=10.0)
    cut: textures.MapRange = textures.MapRange(interpolation_type="SMOOTHSTEP")


class Magic(Case, frozen=True, kw_only=True):
    """Nested trigonometric turbulence over greater frame sides cut to a density."""

    texture: textures.Magic = textures.Magic(scale=10.0)
    cut: textures.MapRange = textures.MapRange(interpolation_type="SMOOTHSTEP")


class White(Case, frozen=True, kw_only=True):
    """Constant random values on lattice cells cut to a density."""

    texture: textures.WhiteNoise = textures.WhiteNoise(noise_dimensions="4D")
    spacing: Annotated[Positive, msgspec.Meta(description="Cell width over greater frame side")] = 0.1
    cut: textures.MapRange = textures.MapRange(interpolation_type="SMOOTHSTEP")


class TextureKind(DescribedEnum):
    """Texture a pattern is drawn from."""

    PERLIN = auto(), "Soft shapes at several sizes, for smoke, clouds and fire"
    VORONOI = auto(), "Cells around scattered points"
    WAVE = auto(), "Bands or rings"
    GABOR = auto(), "Streaks lying along one direction"
    MAGIC = auto(), "Interlaced bright curves"
    WHITE = auto(), "Unrelated values on a grid of cells"


class TextureBasis(msgspec.Struct, frozen=True, kw_only=True):
    """Texture and the range of it that becomes density."""

    kind: Annotated[Input[TextureKind], msgspec.Meta(description="Texture the pattern is drawn from")] = TextureKind.PERLIN
    perlin: Perlin = Perlin()
    voronoi: Voronoi = Voronoi()
    wave: Wave = Wave()
    gabor: Gabor = Gabor()
    magic: Magic = Magic()
    white: White = White()

    def sampled(self, point: Expr, time: Input[float], seed: Input[Seed], /, *, stream: int, loss: Input[float] = 0.0) -> tuple[Expr, Expr]:
        """Reads one pattern of the texture, as density from 0 to 1 and the tone that colors it."""
        ((density, tone),) = self.patterns(point, time, seed, streams=(stream,), loss=loss)
        return density, tone

    def patterns(self, point: Expr, time: Input[float], seed: Input[Seed], /, *, streams: tuple[int, *tuple[int, ...]], loss: Input[float] = 0.0) -> tuple[tuple[Expr, Expr], ...]:
        """Reads several unrelated patterns of the texture at one point.

        Args:
            point: Position in the texture, over greater frame sides.
            time: How far the shapes have changed.
            seed: Number selecting the patterns.
            streams: One number for each pattern, apart from every other effect's under the same seed.
            loss: Amount taken from the texture before it becomes density.

        Returns:
            Density from 0 to 1 and tone of each pattern.
        """
        textures = dict(zip(TextureKind, (self.perlin, self.voronoi, self.wave, self.gabor, self.magic, self.white), strict=True))
        cases = {MenuItem.of(kind): tuple(part for stream in streams for part in drawn(texture, point, time, origin(seed, float(stream)), loss)) for kind, texture in textures.items()}
        columns = menu_switches(MenuItem.of(self.kind) if isinstance(self.kind, TextureKind) else self.kind, cases)
        return tuple(zip(columns[::2], columns[1::2], strict=True))


BASIS_KINDS: Final = get_args(Basis.__value__)
TEXTURE_SOCKET: Final = Socket(key="texture", kind=bpy.types.NodeSocketMenu, description="Texture case", items=MenuItems.of(Basis).items)

# --- [OPERATIONS] -----------------------------------------------------------------------


def cased[T: msgspec.Struct](kinds: tuple[type[T], ...], current: T) -> tuple[T, ...]:
    """Every case of a union in union order, the current case in its own place and every other at its defaults."""
    return tuple(current if isinstance(current, kind) else kind() for kind in kinds)


def bases(key: Identifier, selected_basis: Basis, description: str) -> InterfacePanel:
    """Basis panel at `key`: texture menu defaulting to `selected_basis`, then one panel per case holding its texture inputs, own fields, and density cut."""

    def panel(case: Basis) -> InterfacePanel:
        own = InterfacePanel.of(item_key(type(case)), case, name=MenuItem.of(type(case)).name)
        texture = InterfacePanel.of(item_key(type(case), type(case).texture), Interface(inputs=case.texture.sockets)).inputs
        cut = InterfacePanel.of(item_key(type(case), type(case).cut), Interface(inputs=case.cut.sockets), name="Density", description="Density the texture value maps to")
        return msgspec.structs.replace(own, inputs=(*texture, *own.inputs), panels=(cut,))

    menu_socket = msgspec.structs.replace(TEXTURE_SOCKET, default_value=MenuItem.of(type(selected_basis)).name)
    return InterfacePanel.of(key, Interface(inputs=(menu_socket,), panels=tuple(map(panel, cased(BASIS_KINDS, selected_basis)))), description=description)


def based(values: Mapping[Identifier, Value], current: Basis, /, *path: Step) -> Outcome[Basis]:
    """Decodes the selected basis and its texture and density controls."""
    prefix = path_key(*path)

    def read(case: Basis) -> Outcome[Basis]:
        kind = type(case)
        case_key = item_key(prefix, kind)
        return combined(decode_controls(case.texture, values, item_key(case_key, kind.texture)), decode_controls(case.cut, values, item_key(case_key, kind.cut))).bind(
            lambda texture, cut: decode_controls(msgspec.structs.replace(case, texture=texture, cut=cut), values, case_key)
        )

    return chosen(values, BASIS_KINDS, *path, TEXTURE_SOCKET).map(lambda kind: current if isinstance(current, kind) else kind()).bind(read)


def drawn(case: Basis, point: Expr, time: Input[float], offset: Expr, loss: Input[float] = 0.0) -> tuple[Expr, Expr]:
    """Density and tone of one procedural texture basis case at a decorrelation offset."""

    def sampled() -> Expr:
        match case:
            case Perlin(texture=noise, stretch=stretch):
                return textures.evolving(noise, (point + offset) / combine_xyz(1.0, stretch, 1.0), time)
            case Voronoi(texture=texture) | Gabor(texture=texture) | Magic(texture=texture):
                return textures.evolving(texture, point + offset, time)
            case Wave(texture=wave):
                travel = math("MULTIPLY_ADD", time, -tau, 0.0 if wave.phase_offset is None else wave.phase_offset)
                return msgspec.structs.replace(wave, phase_offset=travel).node(point + vector_math("MULTIPLY", offset, (0.0, 0.0, 1.0)))
            case White(texture=noise, spacing=spacing):
                return textures.evolving(noise, vector_math("FLOOR", (point + offset) / combine_xyz(spacing, spacing, 1.0)), math("FLOOR", time))

    density = case.cut.node(sampled() - loss)
    match case:
        case Voronoi(cell_color=cell_color):
            color = textures.evolving(case.feature_cells, point + offset, time, socket="Color")
            return switch(cell_color, density, density * color["Green"]), switch(cell_color, density, color["Red"])
        case _:
            return density, density


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Basis", "Gabor", "Magic", "Perlin", "TextureBasis", "TextureKind", "Voronoi", "Wave", "White", "based", "bases", "drawn"]

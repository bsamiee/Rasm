"""Procedural texture bases, their controls, and their graph expressions."""

from collections.abc import Callable, Mapping
from math import pi, tau
from types import MemberDescriptorType
from typing import Annotated, Final, get_args

import bpy
from expression import Option, Some
import msgspec

from rasm.compositing.effects.graph_inputs import GraphInputs
from rasm.compositing.effects.inputs import chosen, path_key, Step
from rasm.compositing.operations.motion import origin
from rasm.datablocks.ids.marks import Key
from rasm.datablocks.rna.values import Value
from rasm.nodes.expressions import textures
from rasm.nodes.expressions.choices import menus, switched
from rasm.nodes.expressions.terms import Expr, math, Scalar, Term, vector, xyz
from rasm.nodes.interfaces.declarations import Interface, InterfacePanel
from rasm.nodes.interfaces.menus import MenuItem, MenuItems
from rasm.nodes.interfaces.ports import Socket
from rasm.nodes.interfaces.records import decoded, item_key
from rasm.records.faults import joined, Outcome
from rasm.records.fields import Case, Positive

# --- [TYPES] ----------------------------------------------------------------------------

type Basis = Perlin | Voronoi | Wave | Gabor | Magic | White


# --- [MODELS] ---------------------------------------------------------------------------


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


# --- [CONSTANTS] ------------------------------------------------------------------------

BASIS_KINDS: Final = get_args(Basis.__value__)
TEXTURE_SOCKET: Final = Socket(key="texture", kind=bpy.types.NodeSocketMenu, description="Texture case", items=MenuItems.of(Basis).items)


# --- [OPERATIONS] -----------------------------------------------------------------------


def cased[T: msgspec.Struct](kinds: tuple[type[T], ...], current: T) -> tuple[T, ...]:
    """Every case of a union in union order, the current case in its own place and every other at its defaults."""
    return tuple(current if isinstance(current, kind) else kind() for kind in kinds)


def bases(key: Key, selected_basis: Basis, description: str) -> InterfacePanel:
    """Basis panel at `key`: texture menu defaulting to `selected_basis`, then one panel per case holding its texture inputs, own fields, and density cut."""

    def panel(case: Basis) -> InterfacePanel:
        own = InterfacePanel.of(item_key(type(case)), case, name=MenuItem.of(type(case)).name)
        texture = InterfacePanel.of(item_key(type(case), type(case).texture), Interface(inputs=case.texture.sockets)).inputs
        cut = InterfacePanel.of(item_key(type(case), type(case).cut), Interface(inputs=case.cut.sockets), name="Density", description="Density the texture value maps to")
        return msgspec.structs.replace(own, inputs=(*texture, *own.inputs), panels=(cut,))

    menu_socket = msgspec.structs.replace(TEXTURE_SOCKET, default_value=MenuItem.of(type(selected_basis)).name)
    return InterfacePanel.of(key, Interface(inputs=(menu_socket,), panels=tuple(map(panel, cased(BASIS_KINDS, selected_basis)))), description=description)


def based(values: Mapping[Key, Value], current: Basis, /, *path: Step) -> Outcome[Basis]:
    """Decodes the selected basis and its texture and density controls."""
    prefix = path_key(*path)

    def read(case: Basis) -> Outcome[Basis]:
        kind = type(case)
        case_key = item_key(prefix, kind)
        return joined(
            lambda texture, cut: decoded(msgspec.structs.replace(case, texture=texture, cut=cut), values, case_key),
            decoded(case.texture, values, item_key(case_key, kind.texture)),
            decoded(case.cut, values, item_key(case_key, kind.cut)),
        )

    return chosen(values, BASIS_KINDS, *path, TEXTURE_SOCKET).map(lambda kind: current if isinstance(current, kind) else kind()).bind(read)


def textured(
    shell: GraphInputs, panel: InterfacePanel, selected_basis: Basis, point: Expr, time: Scalar, seed: Scalar, *, loss: Scalar = 0.0, streams: tuple[int, *tuple[int, ...]]
) -> tuple[tuple[Expr, Expr], ...]:
    """Returns `(density, tone)` per stream of the basis panel's texture menu, every stream switched by one Menu Switch."""

    def streamed(case: Basis) -> tuple[Expr, ...]:
        read = Some(lambda *path: shell.input(panel.socket(type(case), *path)))
        return tuple(part for stream in streams for part in drawn(case, point, time, origin(seed, float(stream)), read, loss))

    columns: tuple[Expr, ...] = menus(shell.input(panel, TEXTURE_SOCKET), {MenuItem.of(type(case)): streamed(case) for case in cased(BASIS_KINDS, selected_basis)})
    return tuple(zip(columns[::2], columns[1::2]))


def drawn(case: Basis, point: Expr, time: Scalar, offset: Expr, read: Option[Callable[[*tuple[object, ...]], Expr]], loss: Scalar = 0.0) -> tuple[Expr, Expr]:
    """Density and tone of one procedural texture basis case at a decorrelation offset."""

    def operand(held: Scalar, *path: object) -> Scalar:
        return read.map(lambda reader: reader(*path)).default_value(held)

    def linked(field: object) -> Callable[[MemberDescriptorType, Value], Term]:
        return lambda member, default: read.map(lambda reader: reader(field, member)).default_value(default)

    def sampled() -> Expr:
        match case:
            case Perlin(texture=noise, stretch=stretch):
                return textures.evolving(noise, (point + offset) / xyz(1.0, operand(stretch, Perlin.stretch), 1.0), time, linked=linked(Perlin.texture))
            case Voronoi(texture=texture) | Gabor(texture=texture) | Magic(texture=texture):
                return textures.evolving(texture, point + offset, time, linked=linked(type(case).texture))
            case Wave(texture=wave):
                phase: object = textures.Wave.phase_offset
                travel = math("MULTIPLY_ADD", time, -tau, operand(wave.phase_offset, Wave.texture, phase))
                lookup = linked(Wave.texture)
                return wave.node(point + vector("MULTIPLY", offset, (0.0, 0.0, 1.0)), linked=lambda field, default: travel if field == phase else lookup(field, default))
            case White(texture=noise, spacing=spacing):
                cell_size = operand(spacing, White.spacing)
                return textures.evolving(noise, vector("FLOOR", (point + offset) / xyz(cell_size, cell_size, 1.0)), math("FLOOR", time), linked=linked(White.texture))

    density = case.cut.node(sampled() - loss, linked=linked(type(case).cut))
    match case:
        case Voronoi(cell_color=cell_color):
            color = textures.evolving(case.feature_cells, point + offset, time, socket="Color", socket_type=bpy.types.NodeSocketColor, linked=linked(Voronoi.texture))
            gate = operand(cell_color, Voronoi.cell_color)
            return switched(gate, density, density * color["Green"]), switched(gate, density, color["Red"])
        case _:
            return density, density


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Basis", "Gabor", "Magic", "Perlin", "Voronoi", "Wave", "White", "based", "bases", "cased", "drawn", "textured"]

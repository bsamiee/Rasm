"""Stone as it formed: beds laid on beds, rock folded and veined, and crystals grown into each other."""

from functools import reduce
from math import pi, tau
from typing import Annotated, override

import bpy
import msgspec

from rasm.materials.forming.fields import allotted, bodies, Body, Courses, deviate, patches, profile, ruggedness, tone
from rasm.materials.forming.processes import Amount, Angle, Length, number, Offset, Process, Share, Substance, SurfaceState
from rasm.materials.surfaces.inputs import Color, Ior
from rasm.nodes.expressions.textures import Voronoi, WhiteNoise
from rasm.nodes.expressions.values import clamp, combine_xyz, Expr, Input, math, mix, positive, vector_math, vector_rotate
from rasm.nodes.interfaces.sockets import Fixed

# --- [TYPES] ----------------------------------------------------------------------------

type Throw = Annotated[Input[float], msgspec.Meta(ge=-1.0, le=1.0, extra={"unit": "m"})]

# --- [ATTITUDE]


class Attitude(msgspec.Struct, frozen=True, kw_only=True):
    """How planes lie in the block."""

    rise: Annotated[Angle, msgspec.Meta(description="Angle their trace on the face makes with its width")] = 0.0
    lean: Annotated[Angle, msgspec.Meta(description="Angle they lean from standing square to the face")] = 0.0

    @property
    def normal(self) -> Expr:
        """Direction across the planes, in X along the face, Y up it and Z out of it."""
        level = math("COSINE", self.lean)
        return combine_xyz(math("SINE", self.rise) * level * -1.0, math("COSINE", self.rise) * level, math("SINE", self.lean))

    @property
    def trace(self) -> Expr:
        """Direction the planes run in on the face."""
        return combine_xyz(math("COSINE", self.rise), math("SINE", self.rise))


class Folds(msgspec.Struct, frozen=True, kw_only=True):
    """How far pressure folded the layers."""

    amplitude: Annotated[Length, msgspec.Meta(description="Standard deviation of a layer from its plane", extra={"usual": (0.0, 0.2)})] = 0.004
    wavelength: Annotated[Length, msgspec.Meta(description="Distance between the largest folds", extra={"usual": (0.05, 3.0)})] = 0.5
    raggedness: Annotated[Share, msgspec.Meta(description="Departure each smaller fold keeps", extra={"usual": (0.2, 0.6)})] = 0.35

    def depth(self, stock: Expr, attitude: Attitude, seed: Expr, /) -> Expr:
        """Distance across the layers, as they lay before they were folded."""
        return vector_math("DOT_PRODUCT", stock, attitude.normal) + ruggedness(stock, self.wavelength, self.raggedness, seed=seed, octaves=4.0) * self.amplitude


# --- [BEDS]


class Beds(msgspec.Struct, frozen=True, kw_only=True):
    """Layers laid one on another, each of its own tone."""

    thickness: Annotated[Length, msgspec.Meta(description="Mean thickness", extra={"usual": (0.005, 0.5)})] = 0.05
    variation: Annotated[Share, msgspec.Meta(description="Difference in thickness between them")] = 0.6
    contrast: Annotated[Share, msgspec.Meta(description="Difference in tone between them")] = 0.35
    lamina: Annotated[Length, msgspec.Meta(description="Mean thickness of the finer layers inside a bed", extra={"usual": (0.0005, 0.02)})] = 0.004
    striping: Annotated[Share, msgspec.Meta(description="Difference in tone between those")] = 0.3
    slant: Annotated[Angle, msgspec.Meta(description="Steepest angle they lie at in a bed, as current or wind left them", extra={"usual": (0.0, 0.6)})] = 0.25


class Partings(msgspec.Struct, frozen=True, kw_only=True):
    """Films of clay or iron on the contacts between beds."""

    color: Annotated[Color, msgspec.Meta(description="Color of the film")] = (0.16, 0.115, 0.07, 1.0)
    thickness: Annotated[Length, msgspec.Meta(description="Thickness of the film", extra={"usual": (0.0, 0.01)})] = 0.0006
    share: Annotated[Share, msgspec.Meta(description="Share of the contacts that hold one")] = 0.4
    suture: Annotated[Length, msgspec.Meta(description="Height of the teeth pressure dissolved into a contact", extra={"usual": (0.0, 0.02)})] = 0.002
    tooth: Annotated[Length, msgspec.Meta(description="Width of a tooth", extra={"usual": (0.002, 0.05)})] = 0.008


class Banded(Process, frozen=True, kw_only=True):
    """Lays stone down in beds, each with finer layers inside: limestone, sandstone, travertine or slate."""

    pale: Annotated[Color, msgspec.Meta(description="Color of the palest layer")] = (0.66, 0.57, 0.43, 1.0)
    dark: Annotated[Color, msgspec.Meta(description="Color of the darkest layer")] = (0.40, 0.31, 0.21, 1.0)
    roughness: Annotated[Share, msgspec.Meta(description="Roughness of a sawn face")] = 0.72
    ior: Ior = 1.55
    porosity: Annotated[Share, msgspec.Meta(description="Open share, which water darkens", extra={"usual": (0.0, 0.3)})] = 0.14
    hardness: Annotated[Share, msgspec.Meta(description="Resistance to wear, Mohs over 10")] = 0.35
    softening: Annotated[Share, msgspec.Meta(description="Difference in hardness between beds, which weather then hollows")] = 0.2
    mottle: Annotated[Share, msgspec.Meta(description="Change of tone from place to place in a bed")] = 0.14
    patch: Annotated[Length, msgspec.Meta(description="Size of those places", extra={"usual": (0.005, 0.2)})] = 0.03
    recession: Annotated[Length, msgspec.Meta(description="Depth the softest bed stands back on a split or worn face", extra={"usual": (0.0, 0.03)})] = 0.0
    attitude: Attitude = Attitude()
    folds: Folds = Folds()
    beds: Beds = Beds()
    partings: Partings = Partings()

    @override
    def formed(self, held: SurfaceState, /) -> SurfaceState:
        """Finds the bed and the layer each place lies in, and the contact nearest to it."""
        seed, beds, partings = held.object + self.seed, self.beds, self.partings
        depth = self.folds.depth(held.stock, self.attitude, seed)
        laid = Courses(pitch=number(beds.thickness), departure=math("MULTIPLY", math("MULTIPLY", beds.thickness, beds.variation), 0.48), seed=seed)
        bed = laid.at(depth)
        low, high = laid.edge(bed), laid.edge(bed + 1.0)
        marks = WhiteNoise(noise_dimensions="4D").node(combine_xyz(bed, 3.0), seed, socket="Color", socket_type=bpy.types.NodeSocketColor)

        slant = (marks["Blue"] * 2.0 - 1.0) * beds.slant
        inner = (depth - low) * math("COSINE", slant) + vector_math("DOT_PRODUCT", held.stock, self.attitude.trace) * math("SINE", slant)
        laminae = Courses(pitch=number(beds.lamina), departure=math("MULTIPLY", beds.lamina, 0.4), seed=seed + 1.0, course=bed)
        stripe = WhiteNoise(noise_dimensions="4D").node(combine_xyz(laminae.at(inner), bed), seed + 2.0)
        mottled = ruggedness(held.stock / combine_xyz(3.0, 1.0, 3.0), self.patch, 0.6, seed=seed + 3.0) * self.mottle
        shade = clamp(0.5 + (marks["Red"] - 0.5) * 2.0 * beds.contrast + (stripe - 0.5) * beds.striping + mottled)

        teeth = ruggedness(held.stock * combine_xyz(1.0, 0.2, 1.0), partings.tooth, 0.7, seed=seed + 4.0, octaves=3.0) * partings.suture
        contact = bed + ((high - depth) < (depth - low))
        filmed = WhiteNoise(noise_dimensions="4D").node(combine_xyz(contact, 5.0), seed) < partings.share
        separation = abs(math("MINIMUM", depth - low, high - depth) + teeth * (filmed > 0.0))
        film = math("EXPONENT", (separation / partings.thickness) ** 2.0 * -1.0) * filmed

        rock = Substance.of(mix(shade, self.dark, self.pale), self.roughness, ior=self.ior)
        body = Substance.of(partings.color, 0.85, ior=self.ior).over(rock, film)
        soft = marks["Green"] + film * (1.0 - marks["Green"])
        stone = held.replaced(body, hardness=clamp(self.hardness - (soft - 0.5) * self.softening, 0.02, 1.0), pores=clamp(self.porosity * (0.6 + marks["Green"] * 0.8)))
        shelf = profile(math("MINIMUM", depth - low, high - depth), (0.0, math("MULTIPLY", beds.thickness, 0.15)))
        return stone.raised(soft * (0.4 + shelf * 0.6) * self.recession * -1.0, math("MULTIPLY", beds.thickness, 0.3), deviation=math("MULTIPLY", self.recession, 0.1))


class Shells(Process, frozen=True, kw_only=True):
    """Buries shells, grains or pebbles in stone, lying along its layers, whole, broken open or dissolved to the hollows they left."""

    color: Annotated[Color, msgspec.Meta(description="Color of a shell")] = (0.78, 0.71, 0.58, 1.0)
    shade: Annotated[Share, msgspec.Meta(description="Standard deviation of tone between them")] = 0.12
    size: Annotated[Length, msgspec.Meta(description="Length of the largest", extra={"usual": (0.001, 0.1)})] = 0.009
    share: Annotated[Share, msgspec.Meta(description="Share of the face they take, up to about a quarter", extra={"usual": (0.0, 0.25)})] = 0.12
    flatness: Annotated[Share, msgspec.Meta(description="Height of one over its length, 1 for a ball")] = 0.42
    tilt: Annotated[Angle, msgspec.Meta(ge=0.0, description="Farthest one leans out of the layers")] = 0.5
    wall: Annotated[Share, msgspec.Meta(description="Thickness of its wall over its half height, 1 for a solid one")] = 0.3
    broken: Annotated[Share, msgspec.Meta(description="Share of them broken in half")] = 0.45
    rings: Annotated[Share, msgspec.Meta(description="Difference in tone between the layers it grew in")] = 0.25
    emptied: Annotated[Share, msgspec.Meta(description="Share that dissolved and left a hollow")] = 0.15
    hollow: Annotated[Share, msgspec.Meta(description="Depth of a hollow over half the length of its shell")] = 0.35
    gathering: Annotated[Amount, msgspec.Meta(description="How far they crowd in some places and leave others clear", extra={"usual": (0.0, 2.0)})] = 0.8
    cluster: Annotated[Length, msgspec.Meta(description="Distance between crowded places", extra={"usual": (0.02, 1.0)})] = 0.12
    halvings: Annotated[int, Fixed] = 2

    @override
    def formed(self, held: SurfaceState, /) -> SurfaceState:
        """Turns each body its own way, and reads its wall, its break and its growth from its middle out."""
        strewn = bodies(held.stock, self.size, self.share, raggedness=0.0, halvings=self.halvings, gathering=self.gathering, cluster=self.cluster, seed=held.object + self.seed)

        def buried(state: SurfaceState, body: Body, /) -> SurfaceState:
            own, other = body.draw(1.0), body.draw(2.0)
            local = vector_rotate(body.offset, combine_xyz((other["Red"] - 0.5) * 2.0 * self.tilt, own["Blue"] * tau, (own["Green"] - 0.5) * 2.0 * self.tilt), None)
            place = local / (combine_xyz(1.0, self.flatness, 0.8) * body.radius)
            out = vector_math("LENGTH", place)
            half = 1.0 - profile((place["X"] + (other["Green"] - 0.5) * 0.6) * (other["Blue"] < self.broken), (0.0, 0.08))
            inside = (1.0 - profile(out, (0.92, 1.0))) * half * (body.inside > body.radius * -0.5)
            walled = inside * profile(out - math("SUBTRACT", 1.0, self.wall), (-0.06, 0.02))
            grown = math("EXPONENT", math("SINE", out * 34.0 + other["Red"] * tau) * self.rings * 0.5 + deviate(body.shade) * self.shade)
            left = other["Red"] < self.emptied
            shell = Substance.of(self.color, state.body.roughness * 0.75, ior=state.body.ior).toned(grown)
            whole = msgspec.structs.replace(state, body=shell.over(state.body, walled * (1.0 - left)))
            return whole.carved(walled * left * (1.0 - out * out * 0.6) * body.radius * self.hollow, self.size)

        return reduce(buried, strewn, held)


# --- [VEINS]


class Ground(msgspec.Struct, frozen=True, kw_only=True):
    """Rock a vein cut through, one mineral clouded by another along its folded layers."""

    color: Annotated[Color, msgspec.Meta(description="Color of the rock")] = (0.80, 0.79, 0.765, 1.0)
    impurity: Annotated[Color, msgspec.Meta(description="Color of the mineral that clouds it")] = (0.30, 0.33, 0.35, 1.0)
    share: Annotated[Share, msgspec.Meta(description="Mean share of that mineral", extra={"usual": (0.0, 0.5)})] = 0.12
    clouding: Annotated[Amount, msgspec.Meta(description="Standard deviation of its logarithm between clouds", extra={"usual": (0.0, 2.0)})] = 0.9
    cloud: Annotated[Length, msgspec.Meta(description="Thickness of the largest cloud", extra={"usual": (0.02, 1.0)})] = 0.12
    stretch: Annotated[Input[float], msgspec.Meta(ge=1.0, le=40.0, description="Length of a cloud along the layers over its thickness", extra={"usual": (1.0, 12.0)})] = 4.0
    veiling: Annotated[Amount, msgspec.Meta(description="The same between fine veils along the layers", extra={"usual": (0.0, 2.0)})] = 0.6
    veil: Annotated[Length, msgspec.Meta(description="Thickness of a veil", extra={"usual": (0.001, 0.05)})] = 0.008
    attitude: Attitude = Attitude(rise=0.7)
    folds: Folds = Folds(amplitude=0.03, wavelength=0.45)

    def clouded(self, stock: Expr, seed: Expr, /) -> Expr:
        """Share of the clouding mineral at a place of the block."""
        depth, along = self.folds.depth(stock, self.attitude, seed), vector_math("DOT_PRODUCT", stock, self.attitude.trace)
        layered = combine_xyz(along / self.stretch, depth, stock["Z"] / self.stretch)
        clouds = ruggedness(layered, self.cloud, 0.55, seed=seed + 1.0, octaves=6.0) * self.clouding
        veils = ruggedness(combine_xyz(layered["X"] * 0.3, depth, layered["Z"] * 0.3), self.veil, 0.55, seed=seed + 2.0, octaves=3.0) * self.veiling
        return 1.0 - math("EXPONENT", math("EXPONENT", clouds + veils) * self.share * -1.0)


class Vein(msgspec.Struct, frozen=True, kw_only=True):
    """Cracks of one time, filled with mineral. Each moved what was there before it."""

    color: Annotated[Color, msgspec.Meta(description="Color of the filling")] = (0.42, 0.40, 0.37, 1.0)
    opacity: Annotated[Share, msgspec.Meta(description="Share of the rock it hides")] = 0.8
    spacing: Annotated[Length, msgspec.Meta(description="Distance between them", extra={"usual": (0.02, 1.0)})] = 0.18
    length: Annotated[Length, msgspec.Meta(description="Distance over which one opens and closes", extra={"usual": (0.05, 3.0)})] = 0.5
    width: Annotated[Length, msgspec.Meta(description="Width of the widest", extra={"usual": (0.0003, 0.05)})] = 0.005
    share: Annotated[Share, msgspec.Meta(description="Share of their length that opened")] = 0.45
    bend: Annotated[Length, msgspec.Meta(description="Departure from a plane", extra={"usual": (0.0, 0.2)})] = 0.03
    raggedness: Annotated[Share, msgspec.Meta(description="Departure each halving of that keeps", extra={"usual": (0.3, 0.7)})] = 0.5
    banding: Annotated[Share, msgspec.Meta(description="Difference in tone between layers that grew from its walls inward")] = 0.3
    bleach: Annotated[Color, msgspec.Meta(description="Tint of the rock beside it, where fluid soaked in")] = (0.72, 0.70, 0.66, 1.0)
    reach: Annotated[Length, msgspec.Meta(description="Distance that soaked", extra={"usual": (0.0, 0.05)})] = 0.006
    slip: Annotated[Throw, msgspec.Meta(description="Distance one side moved along it", extra={"usual": (-0.05, 0.05)})] = 0.006
    relief: Annotated[Offset, msgspec.Meta(description="Height the filling stands proud", extra={"usual": (-0.001, 0.001)})] = 0.0
    attitude: Attitude = Attitude(rise=-0.8)

    def section(self, stock: Expr, seed: Expr, /) -> "Section":
        """Cuts the block with the nearest of these veins, and finds where its rock lay before."""
        normal, trace = self.attitude.normal, self.attitude.trace
        strayed = ruggedness(stock, self.length, self.raggedness, seed=seed, octaves=6.0) * self.bend
        across = vector_math("DOT_PRODUCT", stock, normal) + strayed
        lines = Courses(pitch=number(self.spacing), departure=math("MULTIPLY", self.spacing, 0.42), seed=seed + 1.0)
        nearest = math("FLOOR", across / self.spacing + 0.5)
        gap = across - lines.edge(nearest)
        marks = WhiteNoise(noise_dimensions="4D").node(combine_xyz(nearest, 7.0), seed, socket="Color", socket_type=bpy.types.NodeSocketColor)
        plane = combine_xyz(vector_math("DOT_PRODUCT", stock, trace), nearest * 3.7, stock["Z"])
        opened = patches(ruggedness(plane, self.length, 0.6, seed=seed + 2.0), self.share, 1.2)
        half = opened * mix(marks["Green"], 0.2, 1.0) * (1.0 + clamp(ruggedness(stock, math("MULTIPLY", self.width, 4.0), 0.6, seed=seed + 3.0), -1.0, 1.0) * 0.5) * self.width * 0.5
        distance = abs(gap)
        edge = half * 0.15 + 0.00005
        fill = 1.0 - profile(distance, (half - edge, half + edge))
        grown = ruggedness(combine_xyz(distance / half * 2.0, marks["Blue"] * 9.0, plane["X"] * 0.3), 1.0, seed=seed + 4.0, octaves=2.0)
        support = math("MULTIPLY", self.spacing, 0.4)
        moved = ((gap > 0.0) - 0.5) * opened * (1.0 - profile(distance, (0.0, support))) * self.slip
        return Section(
            stock=stock + trace * moved,
            fill=fill * (half > 0.00002),
            beside=math("EXPONENT", positive(distance - half) / math("ADD", self.reach, 0.00001) * -1.0) * opened,
            tone=math("EXPONENT", grown * self.banding),
            vein=self,
        )


class Section(msgspec.Struct, frozen=True, kw_only=True):
    """One generation of veins as the face cuts it: its filling, the rock it soaked, and the place its rock came from."""

    stock: Expr
    fill: Expr
    beside: Expr
    tone: Expr
    vein: Vein

    def through(self, rock: Substance, /) -> Substance:
        """The rock soaked beside the vein, and the filling over it."""
        soaked = msgspec.structs.replace(rock, color=rock.color * mix(self.beside, (1.0, 1.0, 1.0, 1.0), self.vein.bleach))
        return Substance.of(self.vein.color, rock.roughness, ior=rock.ior).toned(self.tone).over(soaked, self.fill * self.vein.opacity)


class Veined(Process, frozen=True, kw_only=True):
    """Folds a clouded rock, then opens and fills veins in it, from the oldest set to the youngest: marble, onyx or quartzite."""

    ground: Ground = Ground()
    veins: tuple[Vein, ...] = (Vein(), Vein(color=(0.66, 0.61, 0.52, 1.0), spacing=0.3, width=0.0022, share=0.35, slip=0.003, attitude=Attitude(rise=0.35, lean=0.3)))
    roughness: Annotated[Share, msgspec.Meta(description="Roughness of a honed face")] = 0.32
    ior: Ior = 1.58
    porosity: Annotated[Share, msgspec.Meta(description="Open share, which water darkens", extra={"usual": (0.0, 0.05)})] = 0.01
    hardness: Annotated[Share, msgspec.Meta(description="Resistance to wear, Mohs over 10")] = 0.32
    scattering: Annotated[Share, msgspec.Meta(description="Share of light that scatters inside the clear rock")] = 0.3
    free_path: Annotated[Length, msgspec.Meta(description="Distance it travels there", extra={"usual": (0.0001, 0.005)})] = 0.0005

    @override
    def formed(self, held: SurfaceState, /) -> SurfaceState:
        """Undoes the veins from the youngest back, each moving the rock before it, then fills them in the order they opened."""
        seed = held.object + self.seed

        def undone(state: tuple[Expr, tuple[Section, ...]], entry: tuple[int, Vein], /) -> tuple[Expr, tuple[Section, ...]]:
            (stock, younger), (order, vein) = state, entry
            section = vein.section(stock, seed + 17.0 * (order + 1))
            return section.stock, (section, *younger)

        start: tuple[Expr, tuple[Section, ...]] = (held.stock, ())
        resting, sections = reduce(undone, reversed(tuple(enumerate(self.veins))), start)
        clouded = self.ground.clouded(resting, seed)
        rock = Substance.of(mix(clouded, self.ground.color, self.ground.impurity), self.roughness, ior=self.ior)
        body = reduce(lambda below, section: section.through(below), sections, rock)
        filled = reduce(lambda total, section: math("MAXIMUM", total, section.fill * section.vein.opacity), sections, number(0.0))
        rise = reduce(lambda total, section: total + section.fill * section.vein.relief, sections, number(0.0))
        stone = held.replaced(body, hardness=self.hardness, pores=self.porosity).raised(rise, 0.002)
        return msgspec.structs.replace(stone, scattering=(1.0 - clouded) * (1.0 - filled * 0.5) * self.scattering, free_path=combine_xyz(1.0, 0.84, 0.73) * self.free_path)


# --- [CRYSTALS]


class Crystals(Process, frozen=True, kw_only=True):
    """Grows whatever body it is given into interlocking crystals, each in its own tone: marble sugar, or the spangle of dipped zinc."""

    size: Annotated[Length, msgspec.Meta(description="Breadth of a crystal", extra={"usual": (0.0002, 0.03)})] = 0.0008
    spread: Annotated[Share, msgspec.Meta(description="How far they are from an even row")] = 0.95
    raggedness: Annotated[Share, msgspec.Meta(description="Departure of a border from a straight one, over the size", extra={"usual": (0.0, 0.5)})] = 0.12
    shade: Annotated[Share, msgspec.Meta(description="Standard deviation of tone between them")] = 0.07
    glint: Annotated[Share, msgspec.Meta(description="Change of roughness between them, which makes some of them flash")] = 0.15
    border: Annotated[Share, msgspec.Meta(description="How far the border between two darkens", extra={"usual": (0.0, 0.6)})] = 0.12
    step: Annotated[Length, msgspec.Meta(description="Standard deviation of height between them", extra={"usual": (0.0, 0.0002)})] = 0.000002

    @override
    def formed(self, held: SurfaceState, /) -> SurfaceState:
        """Finds the crystal each place lies in, and its distance from the next."""
        marks, border = _grown(held.stock, self.size, self.spread, self.raggedness, held.object + self.seed)
        kept = 1.0 - profile(held.footprint, (math("MULTIPLY", self.size, 0.5), math("MULTIPLY", self.size, 2.0)))
        seam = (1.0 - profile(border, (0.0, 0.09))) * self.border * kept
        toned = held.body.toned(math("EXPONENT", deviate(marks["Red"]) * self.shade * kept) * (1.0 - seam))
        body = msgspec.structs.replace(toned, roughness=clamp(toned.roughness * tone(marks["Green"], math("MULTIPLY", self.glint, 2.0)), 0.01, 1.0))
        return msgspec.structs.replace(held, body=body).raised(deviate(marks["Blue"]) * self.step, self.size, deviation=self.step)


class Mineral(msgspec.Struct, frozen=True, kw_only=True):
    """One of the minerals a rock is grown from."""

    weight: Annotated[Amount, msgspec.Meta(description="Share of the crystals, against the weights of the others")] = 1.0
    color: Color = (0.5, 0.48, 0.45, 1.0)
    shade: Annotated[Share, msgspec.Meta(description="Standard deviation of tone between its crystals")] = 0.12
    roughness: Annotated[Share, msgspec.Meta(description="Roughness of a polished one")] = 0.12
    hardness: Annotated[Share, msgspec.Meta(description="Resistance to wear, Mohs over 10")] = 0.6
    scattering: Annotated[Share, msgspec.Meta(description="Share of light that scatters inside")] = 0.1


class Granite(Process, frozen=True, kw_only=True):
    """Cools a rock from melt into crystals of several minerals grown into each other."""

    size: Annotated[Length, msgspec.Meta(description="Breadth of a crystal", extra={"usual": (0.0005, 0.04)})] = 0.005
    spread: Annotated[Share, msgspec.Meta(description="How far crystals are from an even row")] = 1.0
    raggedness: Annotated[Share, msgspec.Meta(description="Departure of a border from a straight one, over the size", extra={"usual": (0.0, 0.6)})] = 0.3
    gathering: Annotated[Share, msgspec.Meta(description="How far crystals of one mineral come in groups")] = 0.35
    cluster: Annotated[Length, msgspec.Meta(description="Distance between those groups", extra={"usual": (0.005, 0.2)})] = 0.02
    figure: Annotated[Share, msgspec.Meta(description="Change of tone within a crystal")] = 0.08
    ior: Ior = 1.54
    porosity: Annotated[Share, msgspec.Meta(description="Open share, which water darkens", extra={"usual": (0.0, 0.03)})] = 0.008
    free_path: Annotated[Length, msgspec.Meta(description="Distance light travels inside a clear crystal", extra={"usual": (0.0001, 0.005)})] = 0.0008
    minerals: tuple[Mineral, ...] = (
        Mineral(weight=0.09, color=(0.014, 0.013, 0.013, 1.0), shade=0.3, roughness=0.2, hardness=0.28, scattering=0.0),
        Mineral(weight=0.33, color=(0.55, 0.535, 0.54, 1.0), hardness=0.62),
        Mineral(weight=0.23, color=(0.56, 0.49, 0.42, 1.0), hardness=0.6),
        Mineral(weight=0.35, color=(0.24, 0.23, 0.225, 1.0), shade=0.22, roughness=0.06, hardness=0.7, scattering=0.3),
    )

    @override
    def formed(self, held: SurfaceState, /) -> SurfaceState:
        """Gives each crystal a mineral, drawn toward those of the crystals around it."""
        seed = held.object + self.seed
        marks, _ = _grown(held.stock, self.size, self.spread, self.raggedness, seed)
        place = ruggedness(held.stock, self.cluster, 0.5, seed=seed + 5.0, octaves=2.0)
        apart = math("SQRT", math("SUBTRACT", 1.0, math("POWER", self.gathering, 2.0)))
        rank = 1.0 / (1.0 + math("EXPONENT", (place * self.gathering + deviate(marks["Red"]) * apart) * -1.702))
        read = allotted(rank, (mineral.weight for mineral in self.minerals))
        inside = ruggedness(held.stock, math("MULTIPLY", self.size, 0.3), 0.6, seed=seed + 6.0) * self.figure
        shade = math("EXPONENT", deviate(marks["Green"]) * read(mineral.shade for mineral in self.minerals) + inside)
        body = Substance.of(read(mineral.color for mineral in self.minerals), read(mineral.roughness for mineral in self.minerals), ior=self.ior).toned(shade)
        rock = held.replaced(body, hardness=read(mineral.hardness for mineral in self.minerals), pores=self.porosity)
        return msgspec.structs.replace(rock, scattering=read(mineral.scattering for mineral in self.minerals), free_path=combine_xyz(1.0, 0.9, 0.8) * self.free_path)


# --- [OPERATIONS] -----------------------------------------------------------------------


def _grown(stock: Expr, size: Input[float], spread: Input[float], raggedness: Input[float], seed: Expr, /) -> tuple[Expr, Expr]:
    """Draws of the crystal at a place, and the distance to its border over its size."""
    stray = combine_xyz(*(ruggedness(stock, size, 0.5, seed=seed + stream, octaves=2.0) for stream in (1.0, 2.0, 3.0))) * raggedness * 0.5
    sample = stock / size + stray + combine_xyz(seed * pi, seed)
    cells = Voronoi(scale=1.0, randomness=spread)
    border = msgspec.structs.replace(cells, feature="DISTANCE_TO_EDGE").node(sample, socket="Distance")
    return cells.node(sample, socket="Color", socket_type=bpy.types.NodeSocketColor), border


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Banded", "Crystals", "Granite", "Shells", "Veined"]

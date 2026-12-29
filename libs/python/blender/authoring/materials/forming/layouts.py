"""Units laid in a bond, the breaks they take, and the mortar struck between them."""

from enum import Enum
from functools import reduce
from math import pi, sqrt
from typing import Annotated, override

import msgspec

from rasm.materials.forming.fields import (
    Amount,
    Angle,
    Body,
    Courses,
    Coverage,
    deviate,
    draws,
    Length,
    Offset,
    Place,
    Population,
    profile,
    Relief,
    ruggedness,
    Share,
    Strokes,
    usual,
    Variation,
    Years,
)
from rasm.materials.forming.processes import Layer, number, picked, Process, Solid, Substance, SurfaceState
from rasm.materials.surfaces.inputs import Color
from rasm.nodes.expressions.values import combine_xyz, Expr, math, mix, positive, vector_math, vector_rotate

# --- [TYPES] ----------------------------------------------------------------------------

# --- [UNITS]


class Order(msgspec.Struct, frozen=True, kw_only=True):
    """Order units are laid in."""

    stretchers: Annotated[Amount, msgspec.Meta(description="Stretchers laid before each header of a course, 0 for headers alone")] = 1.0
    headed: Annotated[Share, msgspec.Meta(description="1 closes each run of stretchers with a header")] = 0.0
    advance: Annotated[Share, msgspec.Meta(description="Lengths each course starts beyond the one below it")] = 0.5
    header_courses: Annotated[Amount, msgspec.Meta(description="Courses from one full course of headers to the next, 0 for none")] = 0.0
    herringbone: Annotated[Share, msgspec.Meta(description="1 lays units across each other, on a square as wide as one course")] = 0.0


class Bond(Enum):
    """Bond units are laid in, `CUSTOM` taking the order stated beside it."""

    RUNNING = Order()
    THIRD = Order(advance=1.0 / 3.0)
    STACK = Order(advance=0.0)
    HEADER = Order(stretchers=0.0, headed=1.0, advance=0.25)
    FLEMISH = Order(headed=1.0, advance=0.75)
    MONK = Order(stretchers=2.0, headed=1.0, advance=0.25)
    SUSSEX = Order(stretchers=3.0, headed=1.0, advance=0.75)
    ENGLISH = Order(advance=0.0, header_courses=2.0)
    ENGLISH_CROSS = Order(header_courses=2.0)
    COMMON = Order(header_courses=6.0)
    HERRINGBONE = Order(herringbone=1.0)
    CUSTOM = None


class Tolerance(msgspec.Struct, frozen=True, kw_only=True):
    """Joint scatter and bounded departures of each piece from its course and face plane, in meters."""

    shift: Annotated[Length, msgspec.Meta(description="Departure of a bed or a head joint from its line"), usual(0.0, 0.003)] = 0.0012
    drift: Annotated[Length, msgspec.Meta(description="Maximum departure across a bed joint"), usual(0.0, 0.0016)] = 0.0007
    span: Annotated[Length, msgspec.Meta(description="Distance between departures along each course"), usual(0.5, 4.0)] = 3.048
    end_rise: Annotated[Length, msgspec.Meta(description="Maximum in-plane rise from center to end"), usual(0.0, 0.0016)] = 0.00055
    lippage: Annotated[Length, msgspec.Meta(description="Maximum end departure from the face plane"), usual(0.0, 0.0016)] = 0.0005
    thickness: Annotated[Length, msgspec.Meta(description="How far a unit stands proud"), usual(0.0, 0.005)] = 0.0008
    bow: Annotated[Length, msgspec.Meta(description="Maximum bow across a unit at midspan"), usual(0.0, 0.0016)] = 0.00045


class EdgeSection(msgspec.Struct, frozen=True, kw_only=True):
    """Shape a face takes toward its edge."""

    width: Annotated[Length, msgspec.Meta(description="Distance from the edge at which the face starts to fall"), usual(0.0, 0.01)] = 0.003
    depth: Annotated[Length, msgspec.Meta(description="Fall of the face at the edge"), usual(0.0, 0.01)] = 0.0022
    fullness: Annotated[Amount, msgspec.Meta(description="Exponent of the section: 1 chamfered, 2 eased, more squarer")] = 2.0
    corner: Annotated[Length, msgspec.Meta(description="Radius of a corner seen from the front"), usual(0.0, 0.02)] = 0.003


class Units(Process, frozen=True, kw_only=True):
    """Lays the surface as units in courses, each cut from its own part of the stock."""

    length: Annotated[Length, msgspec.Meta(description="Length of a unit")] = 0.215
    height: Annotated[Length, msgspec.Meta(description="Height of a unit")] = 0.065
    bed_joint: Annotated[Length, msgspec.Meta(description="Gap between courses"), usual(0.0, 0.02)] = 0.01
    head_joint: Annotated[Length, msgspec.Meta(description="Gap between units beside each other"), usual(0.0, 0.02)] = 0.01
    depth: Annotated[Length, msgspec.Meta(description="Depth of the gap where nothing fills it"), usual(0.002, 0.05)] = 0.02
    angle: Annotated[Angle, msgspec.Meta(description="Turn of the whole layout")] = 0.0
    origin: Annotated[Place, msgspec.Meta(description="Place of the first unit")] = (0.0, 0.0, 0.0)
    cut: Annotated[Place, msgspec.Meta(description="Size of the raw block units are cut from, 0 leaves each where it lies")] = (4.0, 4.0, 4.0)
    projection: Annotated[Offset, msgspec.Meta(description="Distance headers stand proud of stretchers, set back below 0")] = 0.0
    bond: Annotated[Bond | Expr, msgspec.Meta(description="Bond units are laid in")] = Bond.RUNNING
    order: Annotated[Order, msgspec.Meta(description="Order of a bond of your own, read where Bond is Custom")] = Order()
    tolerance: Tolerance = Tolerance()
    edge: EdgeSection = EdgeSection()

    @override
    def formed(self, held: SurfaceState, seed: Expr, /) -> SurfaceState:
        """Finds the unit at each place, and gives it an identity, a frame, an edge and a seat."""
        turn = self.angle * -1.0
        flat = vector_rotate(vector_math("SUBTRACT", held.site, self.origin), turn)
        point = combine_xyz(flat["X"], flat["Y"])
        order = picked(Bond, self.bond, self.order)
        address, middle, size, header = (mix(order.herringbone, *pair) for pair in zip(self._courses(point, seed, order), self._herringbone(point), strict=True))
        crosswise, local = header * order.herringbone, point - middle
        placed = msgspec.structs.replace(held, element=address + combine_xyz(0.0, 0.0, seed))
        cut, seat = placed.draw(seed, 1.0), placed.draw(seed, 2.0)

        def framed(value: Expr, swapped: Expr, /) -> Expr:
            """Turns a value into the frame of the unit, whose X runs along its length."""
            return mix(crosswise, value, swapped)

        tolerance, edge = self.tolerance, self.edge
        half = framed(size, combine_xyz(size["Y"], size["X"])) * 0.5
        joint = math("MINIMUM", self.head_joint, self.bed_joint) * 0.5
        offset = math("MINIMUM", tolerance.bow, joint)
        skew = (placed.draw(seed, 3.0)["Red"] * 2.0 - 1.0) * math("DIVIDE", math("MINIMUM", tolerance.end_rise, joint - offset), vector_math("LENGTH", half))
        local = vector_rotate(local, skew * -1.0)
        within = framed(local, combine_xyz(local["Y"], local["X"] * -1.0))
        block = vector_rotate(held.stock, turn - skew)
        stock = framed(block, combine_xyz(block["Y"], block["X"] * -1.0, block["Z"])) + (combine_xyz(cut["Red"], cut["Green"], cut["Blue"]) - 0.5) * self.cut
        along = math("DIVIDE", within["X"], half["X"])
        bow = (cut["Blue"] * 2.0 - 1.0) * offset * positive(1.0 - along * along)
        inward = half - abs(within + combine_xyz(0.0, bow))
        corner = math("MINIMUM", edge.corner, math("MINIMUM", half["X"], half["Y"]) * 0.9)
        nook = combine_xyz(corner, corner) - inward
        inset = corner - vector_math("LENGTH", vector_math("MAXIMUM", nook, 0.0)) - math("MINIMUM", math("MAXIMUM", nook["X"], nook["Y"]), 0.0)
        shoulder = (1.0 - math("DIVIDE", positive(inset), math("MAXIMUM", edge.width, 0.000001), clamp=True)) ** edge.fullness * edge.depth
        ends = (combine_xyz(seat["Red"], seat["Green"]) * 2.0 - 1.0) * math("MINIMUM", tolerance.lippage, joint)
        slope = vector_math("DIVIDE", ends, half)
        rise = deviate(seat["Blue"]) * tolerance.thickness + vector_math("DOT_PRODUCT", slope, within) + header * self.projection
        fallen = profile(inset * -1.0, (0.0, math("MAXIMUM", held.step * 2.0, self.depth * 0.2)))
        unit = msgspec.structs.replace(
            placed,
            stock=stock,
            center=vector_rotate(middle, self.angle) + self.origin,
            within=within,
            half_extent=half + combine_xyz(z=1000.0),
            turn=crosswise * (pi / 2.0) + self.angle + skew,
            part=header,
            edge_distance=inset * -1.0,
            joint_width=mix(inward["Y"] < inward["X"], self.head_joint, self.bed_joint),
            bed=held.coat_height,
            plane=held.coat_height + rise,
        )
        return unit.raised(rise * (1.0 - fallen) - shoulder - fallen * self.depth)

    def _courses(self, point: Expr, seed: Expr, order: Order, /) -> tuple[Expr, Expr, Expr, Expr]:
        """Address, middle, size and kind of the unit at a point of a coursed order."""
        pitch, half = self.height + self.bed_joint, (self.length + self.head_joint) * 0.5
        shift = self.tolerance.shift * sqrt(3.0)
        courses = Courses(pitch=pitch, departure=math("MINIMUM", shift, pitch * 0.2), seed=seed)
        row = courses.at(point["Y"])
        heading = math("GREATER_THAN", order.header_courses, 0.0) * (row % math("MAXIMUM", order.header_courses, 1.0) < 0.5)
        stretchers = mix(heading, math("ROUND", order.stretchers), 0.0)
        headed = math("MAXIMUM", stretchers < 0.5, order.headed)
        period = stretchers * 2.0 + headed
        climbed = row - math("FLOOR", row / order.header_courses)
        start = mix(heading, climbed * order.advance * 2.0, 0.5) * half
        heads = Courses(pitch=half, departure=math("MINIMUM", shift, half * 0.2), seed=seed + 1.0, course=row)
        slot = heads.at(point["X"] - start)
        within = slot % period
        header = headed * (within > stretchers * 2.0 - 0.5)
        first = slot - mix(header, within % 2.0, 0.0)
        last = first + 2.0 - header
        left, right = heads.edge(first) + start, heads.edge(last) + start
        bottom, top = courses.edge(row), courses.edge(row + 1.0)
        center = (left + right) * 0.5
        along = math("DIVIDE", center, self.tolerance.span)
        start_mark = math("FLOOR", along)
        first_mark, last_mark = (draws(combine_xyz(mark, row), seed + 2.0)["Red"] for mark in (start_mark, start_mark + 1.0))
        drift = (2.0 * mix(along - start_mark, first_mark, last_mark) - 1.0) * math("MINIMUM", self.tolerance.drift, self.bed_joint * 0.25)
        middle = combine_xyz(center, (bottom + top) * 0.5 + drift)
        return combine_xyz(first, row), middle, combine_xyz(right - left - self.head_joint, top - bottom - self.bed_joint), header

    def _herringbone(self, point: Expr, /) -> tuple[Expr, Expr, Expr, Expr]:
        """Address, middle, size and kind of the unit at a point of a herringbone, the upright ones its headers."""
        pitch = self.height + self.bed_joint
        ratio = math("MAXIMUM", math("ROUND", (self.length + self.head_joint) / pitch), 2.0)
        cell = vector_math("FLOOR", point / pitch)
        phase = (cell["X"] + cell["Y"]) % (ratio * 2.0)
        upright = 1.0 - (phase < ratio)
        start = cell - mix(upright, combine_xyz(phase), combine_xyz(0.0, phase - ratio))
        half = mix(upright, combine_xyz(ratio, 1.0), combine_xyz(1.0, ratio)) * pitch * 0.5
        return start, start * pitch + half, half * 2.0 - combine_xyz(self.bed_joint, self.bed_joint), upright


class Breaks(Process, frozen=True, kw_only=True):
    """Knocks chips off the edges of units, through whatever skin and coats they reach."""

    chips: Annotated[Population, msgspec.Meta(description="Breaks, whose share is that of the edge they took")] = Population(size=0.022, share=0.12, raggedness=0.35)
    slope: Annotated[Amount, msgspec.Meta(description="Depth of a break over its radius"), usual(0.2, 0.6)] = 0.36
    jag: Annotated[Share, msgspec.Meta(description="Roughness of a broken face over the depth of its break"), usual(0.1, 0.4)] = 0.2
    raggedness: Annotated[Share, msgspec.Meta(description="Height each halving keeps on a broken face"), usual(0.5, 0.6)] = 0.55

    @override
    def formed(self, held: SurfaceState, seed: Expr, /) -> SurfaceState:
        """Strikes each size of chip in turn, each biting into what the last one left."""
        torn = ruggedness(held.stock, self.chips.size * 0.3, self.raggedness, seed=seed + 40.0)
        crowded = msgspec.structs.replace(self.chips, share=self.chips.share * 0.1 * (self.chips.halvings + 1))

        def struck(state: SurfaceState, chip: tuple[int, Body], /) -> SurfaceState:
            index, body = chip
            size, margin = self.chips.size * 0.5**index, held.half_extent - abs(held.within - body.offset)
            near = math("MINIMUM", margin["X"], margin["Y"]) < body.radius * 0.6
            bowl = math("DIVIDE", mix(near, body.radius * -1.0, body.inside), body.radius, clamp=True)
            return state.carved(bowl * (2.0 - bowl) * body.radius * self.slope * (1.0 + torn * self.jag), size, deviation=size * 0.05)

        return reduce(struck, enumerate(crowded.strewn(held.stock, seed)), held)


# --- [JOINTS]


class Joint(msgspec.Struct, frozen=True, kw_only=True):
    """Section the mortar is struck to."""

    recess: Annotated[Offset, msgspec.Meta(description="Depth behind the faces, overfilled below 0"), usual(0.0, 0.01)] = 0.003
    hollow: Annotated[Offset, msgspec.Meta(description="Further depth at the middle, a bead below 0"), usual(-0.005, 0.005)] = 0.0012
    fullness: Annotated[Amount, msgspec.Meta(description="Exponent of the hollow: 1 a V, 2 round, more flatter")] = 2.0
    splay: Annotated[Offset, msgspec.Meta(description="Fall from the side it sheds toward to the other, struck below 0"), usual(-0.006, 0.006)] = 0.0
    feather: Annotated[Amount, msgspec.Meta(description="Slope at which mortar thins over a unit's face, less smears it further"), usual(0.2, 4.0)] = 2.5


class Mortar(msgspec.Struct, frozen=True, kw_only=True):
    """Lime or cement paste and the sand packed in it."""

    color: Color = (0.40, 0.355, 0.285, 1.0)
    solid: Solid = Solid(roughness=0.92, hardness=0.25, pores=0.3)
    pale: Annotated[Color, msgspec.Meta(description="Color of the palest sand")] = (0.62, 0.55, 0.43, 1.0)
    dark: Annotated[Color, msgspec.Meta(description="Color of the darkest sand")] = (0.10, 0.085, 0.07, 1.0)
    sand: Population = Population(size=0.0018, share=0.24)
    relief: Annotated[Relief, msgspec.Meta(description="Unevenness of the packed face")] = Relief(height=0.0006, wavelength=0.02, raggedness=0.6)
    mottle: Annotated[Variation, msgspec.Meta(description="Tone from batch to batch and place to place")] = Variation(amount=0.12, wavelength=0.4)


class Pointing(Process, frozen=True, kw_only=True):
    """Fills the joints with mortar, strikes them, and leaves a smear beside them."""

    mortar: Mortar = Mortar()
    joint: Joint = Joint()
    missing: Annotated[Coverage, msgspec.Meta(description="Parts of the joint its mortar fell out of")] = Coverage(share=0.02, size=0.06, raggedness=0.6, border=0.2)
    cavity: Annotated[Length, msgspec.Meta(description="Depth left where it fell out"), usual(0.005, 0.03)] = 0.012
    smear: Annotated[Share, msgspec.Meta(description="Share of the arris mortar was left on"), usual(0.0, 0.2)] = 0.12
    reach: Annotated[Length, msgspec.Meta(description="Distance a smear spreads from the joint"), usual(0.004, 0.03)] = 0.012
    tooling: Annotated[Share, msgspec.Meta(description="How firmly a jointer compacts the paste and drags its sand")] = 0.4
    age: Annotated[Years, msgspec.Meta(description="Time since it was pointed, less than the wall's own after a repair")] = 100.0

    @override
    def formed(self, held: SurfaceState, seed: Expr, /) -> SurfaceState:
        """Beds the mortar behind the faces, then keeps it wherever it stands above them, as it does over a chipped arris."""
        smeared = held.laid(self._smear(held, seed), self.reach * 0.5)
        mortar = self._packed(held, seed + 20.0)
        contact = mortar.coat_height - smeared.coat_height
        width = math("MAXIMUM", held.step, self.mortar.sand.size * 0.4)
        return smeared.joined(mortar, profile(contact, (width * -0.5, width * 0.5)))

    def _smear(self, held: SurfaceState, seed: Expr, /) -> Layer:
        """Thin residue, thickest at the arris, broken up by the drag of the trowel."""
        behind = positive(held.edge_distance * -1.0) / self.reach
        load = positive(ruggedness(held.site, self.reach * 2.0, 0.6, seed=seed + 11.0) + deviate(self.smear) - behind)
        return Layer.of(self.mortar.color, self.mortar.solid.roughness, load * 0.00012, 0.00009)

    def _packed(self, held: SurfaceState, seed: Expr, /) -> SurfaceState:
        """Mortar at every place, as it lies in the joint and as it would feather over the faces beside it."""
        joint, mortar, sand = self.joint, self.mortar, self.mortar.sand
        across = math("DIVIDE", held.edge_distance * 2.0, held.joint_width, clamp=True)
        bowed = 1.0 - math("POWER", 1.0 - across, joint.fullness)
        above = mix(held.inward["Y"] < held.inward["X"], 0.0, math("SIGN", held.within["Y"]))
        level = held.bed - joint.recess - bowed * joint.hollow - above * (1.0 - across) * (joint.splay * 0.5)
        feathered = positive(held.edge_distance * -1.0) * joint.feather
        fallen = self.missing.over(held.site, seed) * profile(held.edge_distance, (0.0, self.reach * 0.2))
        flat = msgspec.structs.replace(
            held.made(mortar.color, mortar.solid),
            stock=held.site + combine_xyz(7.0, 3.0, 5.0),
            element=combine_xyz(0.0, 0.0, -1.0),
            part=number(0.0),
            height=level - feathered,
            coat_height=level - feathered,
            carried=level - feathered,
            slope_variance=number(0.0),
            plane=level,
            age=number(self.age),
        )
        strokes = Strokes(share=0.3, length=0.03, width=sand.size).drawn(held.site, seed + 7.0)
        dragged = sum((pressure for _, pressure, _ in strokes), start=number(0.0))
        loosened = 1.0 - self.tooling * 0.7
        struck = mortar.relief.at(held.site, seed + 5.0) * loosened - fallen * self.cavity - dragged * self.tooling * (sand.size * 0.25)
        cover, rise, shade = sand.cover(flat.stock, seed, sand.size * 0.15)
        bedded = msgspec.structs.replace(flat, body=Substance.of(mix(shade, mortar.dark, mortar.pale), 0.6).over(flat.body, cover))
        toned = bedded.surface_tone(mortar.mottle, held.site, seed + 3.0, math("DIVIDE", struck, mortar.relief.height))
        return toned.raised(struck, mortar.relief.wavelength, deviation=mortar.relief.height).raised(rise * loosened, sand.size, deviation=sand.size * 0.08)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Bond", "Breaks", "Pointing", "Units"]

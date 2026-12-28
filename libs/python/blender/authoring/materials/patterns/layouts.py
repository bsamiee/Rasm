"""Units laid in a bond, the breaks they take, and the mortar struck between them."""

from enum import Enum
from functools import reduce
from math import sqrt
from typing import Annotated, Self

import msgspec

from rasm.materials.patterns.fields import bodies, Courses, deviate, patches, profile, ruggedness, strands
from rasm.materials.patterns.processes import Amount, Angle, Layer, Length, number, Offset, Place, Process, Share, Substance, SurfaceState, Years
from rasm.materials.surfaces.inputs import Color
from rasm.nodes.expressions.choices import menus
from rasm.nodes.expressions.terms import Expr, math, mixed, positive, rotated, Scalar, vector, xyz
from rasm.nodes.interfaces.menus import MenuItem
from rasm.nodes.interfaces.ports import Fixed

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
    ENGLISH_CROSS = Order(advance=0.5, header_courses=2.0)
    COMMON = Order(advance=0.5, header_courses=6.0)
    HERRINGBONE = Order(herringbone=1.0)
    CUSTOM = None

    @classmethod
    def ordered(cls, chosen: Self | Expr, custom: Order, /) -> Order:
        """Order of the chosen bond, one menu selecting every number of it."""
        cases = {MenuItem.of(bond): tuple(map(number, msgspec.structs.astuple(bond.value or custom))) for bond in cls}
        return Order(**dict(zip(Order.__struct_fields__, menus(chosen if isinstance(chosen, Expr) else MenuItem.of(chosen), cases), strict=True)))


class Tolerance(msgspec.Struct, frozen=True, kw_only=True):
    """Standard deviations by which units miss their place, size and plane."""

    shift: Annotated[Length, msgspec.Meta(description="Departure of a bed or a head joint from its line", extra={"usual": (0.0, 0.003)})] = 0.0012
    tilt: Annotated[Angle, msgspec.Meta(description="Slope of a unit's face", extra={"usual": (0.0, 0.04)})] = 0.008
    thickness: Annotated[Length, msgspec.Meta(description="How far a unit stands proud", extra={"usual": (0.0, 0.005)})] = 0.0008
    wander: Annotated[Length, msgspec.Meta(description="Departure of an outline from its straight line", extra={"usual": (0.0, 0.002)})] = 0.0009
    reach: Annotated[Length, msgspec.Meta(description="Longest distance between departures of an outline", extra={"usual": (0.01, 0.1)})] = 0.06
    raggedness: Annotated[Share, msgspec.Meta(description="Departure each halving of that distance keeps", extra={"usual": (0.3, 0.7)})] = 0.55


class EdgeSection(msgspec.Struct, frozen=True, kw_only=True):
    """Shape a face takes toward its edge."""

    width: Annotated[Length, msgspec.Meta(description="Distance from the edge at which the face starts to fall", extra={"usual": (0.0, 0.01)})] = 0.003
    depth: Annotated[Length, msgspec.Meta(description="Fall of the face at the edge", extra={"usual": (0.0, 0.01)})] = 0.0022
    fullness: Annotated[Amount, msgspec.Meta(description="Exponent of the section: 1 chamfered, 2 eased, more squarer")] = 2.0
    corner: Annotated[Length, msgspec.Meta(description="Radius of a corner seen from the front", extra={"usual": (0.0, 0.02)})] = 0.003


class Units(Process, frozen=True, kw_only=True):
    """Lays the surface as units in courses, each cut from its own part of the stock."""

    length: Annotated[Length, msgspec.Meta(description="Length of a unit")] = 0.215
    height: Annotated[Length, msgspec.Meta(description="Height of a unit")] = 0.065
    bed_joint: Annotated[Length, msgspec.Meta(description="Gap between courses", extra={"usual": (0.0, 0.02)})] = 0.01
    head_joint: Annotated[Length, msgspec.Meta(description="Gap between units beside each other", extra={"usual": (0.0, 0.02)})] = 0.01
    depth: Annotated[Length, msgspec.Meta(description="Depth of the gap where nothing fills it", extra={"usual": (0.002, 0.05)})] = 0.02
    angle: Annotated[Angle, msgspec.Meta(description="Turn of the whole layout")] = 0.0
    origin: Annotated[Place, msgspec.Meta(description="Place of the first unit")] = (0.0, 0.0, 0.0)
    cut: Annotated[Place, msgspec.Meta(description="Size of the raw block units are cut from, 0 leaves each where it lies")] = (4.0, 4.0, 4.0)
    projection: Annotated[Offset, msgspec.Meta(description="Distance headers stand proud of stretchers, set back below 0")] = 0.0
    bond: Annotated[Bond | Expr, msgspec.Meta(description="Bond units are laid in")] = Bond.RUNNING
    order: Annotated[Order, msgspec.Meta(description="Order of a bond of your own, read where Bond is Custom")] = Order()
    tolerance: Tolerance = Tolerance()
    edge: EdgeSection = EdgeSection()

    def formed(self, held: SurfaceState, /) -> SurfaceState:
        """Finds the unit at each place, and gives it an identity, a frame, an edge and a seat."""
        seed, turn = held.object + self.seed, math("MULTIPLY", self.angle, -1.0)
        flat = rotated(vector("SUBTRACT", held.site, self.origin), turn)
        point = xyz(flat["X"], flat["Y"])
        order = Bond.ordered(self.bond, self.order)
        address, middle, size, header = (mixed(order.herringbone, *pair) for pair in zip(self._courses(point, seed, order), self._herringbone(point), strict=True))
        crosswise, local = header * order.herringbone, point - middle
        placed = msgspec.structs.replace(held, element=address + xyz(0.0, 0.0, seed))
        cut, seat = placed.draw(self.seed, 1.0), placed.draw(self.seed, 2.0)

        def framed(value: Expr, swapped: Expr, /) -> Expr:
            """Turns a value into the frame of the unit, whose X runs along its length."""
            return mixed(crosswise, value, swapped)

        block, within = rotated(held.stock, turn), framed(local, xyz(local["Y"], local["X"] * -1.0))
        half = framed(size, xyz(size["Y"], size["X"])) * 0.5
        stock = framed(block, xyz(block["Y"], block["X"] * -1.0, block["Z"])) + (xyz(cut["Red"], cut["Green"], cut["Blue"]) - 0.5) * self.cut

        tolerance, edge = self.tolerance, self.edge
        stray = ruggedness(stock, tolerance.reach, tolerance.raggedness, seed=seed) * tolerance.wander
        inward = half - abs(within)
        corner = math("MINIMUM", edge.corner, math("MINIMUM", half["X"], half["Y"]) * 0.9)
        nook = xyz(corner, corner) - inward
        inset = corner - vector("LENGTH", vector("MAXIMUM", nook, 0.0)) - math("MINIMUM", math("MAXIMUM", nook["X"], nook["Y"]), 0.0) + stray
        shoulder = (1.0 - math("DIVIDE", positive(inset), edge.width, clamp=True)) ** edge.fullness * edge.depth
        slope = xyz(deviate(seat["Red"]), deviate(seat["Green"])) * tolerance.tilt
        rise = deviate(seat["Blue"]) * tolerance.thickness + vector("DOT_PRODUCT", slope, within) + header * self.projection
        fallen = profile(inset * -1.0, (0.0, math("MAXIMUM", held.step * 2.0, math("MULTIPLY", self.depth, 0.2))))
        unit = msgspec.structs.replace(
            placed,
            stock=stock,
            center=rotated(middle, self.angle) + self.origin,
            within=within,
            half_extent=half + xyz(z=1000.0),
            part=header,
            edge_distance=inset * -1.0,
            gap=mixed(inward["Y"] < inward["X"], self.head_joint, self.bed_joint),
            bed=held.coat_height,
            plane=held.coat_height + rise,
        )
        return unit.raised(rise * (1.0 - fallen) - shoulder - fallen * self.depth)

    def _courses(self, point: Expr, seed: Expr, order: Order, /) -> tuple[Expr, Expr, Expr, Expr]:
        """Address, middle, size and kind of the unit at a point of a coursed order."""
        pitch, half = math("ADD", self.height, self.bed_joint), math("ADD", self.length, self.head_joint) * 0.5
        shift = math("MULTIPLY", self.tolerance.shift, sqrt(3.0))
        courses = Courses(pitch=pitch, departure=math("MINIMUM", shift, pitch * 0.2), seed=seed)
        row = courses.at(point["Y"])
        heading = math("GREATER_THAN", order.header_courses, 0.0) * (row % math("MAXIMUM", order.header_courses, 1.0) < 0.5)
        stretchers = mixed(heading, math("ROUND", order.stretchers), 0.0)
        headed = math("MAXIMUM", heading, order.headed)
        period = stretchers * 2.0 + headed
        climbed = row - math("FLOOR", math("DIVIDE", row, order.header_courses))
        start = mixed(heading, climbed * order.advance * 2.0, 0.5) * half
        heads = Courses(pitch=half, departure=math("MINIMUM", shift, half * 0.2), seed=seed + 1.0, course=row)
        slot = heads.at(point["X"] - start)
        within = slot % period
        header = headed * (within > stretchers * 2.0 - 0.5)
        first = slot - mixed(header, within % 2.0, 0.0)
        last = first + 2.0 - header
        left, right = heads.edge(first) + start, heads.edge(last) + start
        bottom, top = courses.edge(row), courses.edge(row + 1.0)
        middle = xyz((left + right) * 0.5, (bottom + top) * 0.5)
        return xyz(first, row), middle, xyz(right - left - self.head_joint, top - bottom - self.bed_joint), header

    def _herringbone(self, point: Expr, /) -> tuple[Expr, Expr, Expr, Expr]:
        """Address, middle, size and kind of the unit at a point of a herringbone, the upright ones its headers."""
        pitch = math("ADD", self.height, self.bed_joint)
        ratio = math("MAXIMUM", math("ROUND", math("ADD", self.length, self.head_joint) / pitch), 2.0)
        cell = vector("FLOOR", point / pitch)
        phase = (cell["X"] + cell["Y"]) % (ratio * 2.0)
        upright = 1.0 - (phase < ratio)
        start = cell - mixed(upright, xyz(phase), xyz(0.0, phase - ratio))
        half = mixed(upright, xyz(ratio, 1.0), xyz(1.0, ratio)) * pitch * 0.5
        return start, start * pitch + half, half * 2.0 - xyz(self.bed_joint, self.bed_joint), upright


class Breaks(Process, frozen=True, kw_only=True):
    """Knocks chips off the edges of units, through whatever skin and coats they reach."""

    share: Annotated[Share, msgspec.Meta(description="Share of an edge that broke away", extra={"usual": (0.0, 0.5)})] = 0.12
    size: Annotated[Length, msgspec.Meta(description="Diameter of the largest break", extra={"usual": (0.004, 0.04)})] = 0.022
    slope: Annotated[Amount, msgspec.Meta(description="Depth of a break over its radius", extra={"usual": (0.2, 0.6)})] = 0.36
    jag: Annotated[Share, msgspec.Meta(description="Roughness of a broken face over the depth of its break", extra={"usual": (0.1, 0.4)})] = 0.2
    raggedness: Annotated[Share, msgspec.Meta(description="Height each halving keeps on a broken face", extra={"usual": (0.5, 0.6)})] = 0.55
    halvings: Annotated[int, Fixed] = 2

    def formed(self, held: SurfaceState, /) -> SurfaceState:
        """Strikes each size of chip in turn, each biting into what the last one left."""
        torn = ruggedness(held.stock, math("MULTIPLY", self.size, 0.3), self.raggedness, seed=math("ADD", self.seed, 40.0))

        def struck(state: SurfaceState, chip: tuple[Expr, Expr, Scalar], /) -> SurfaceState:
            inside, radius, size = chip
            bowl = math("DIVIDE", inside, radius, clamp=True)
            depth = bowl * (2.0 - bowl) * radius * self.slope * (1.0 + torn * self.jag)
            return state.carved(depth, size, deviation=math("MULTIPLY", size, 0.05))

        strewn = bodies(held.stock, self.size, 0.1 * (self.halvings + 1), raggedness=0.35, halvings=self.halvings, seed=held.object + self.seed)
        chips = (
            (mixed(near * (body.marks["Green"] < self.share), body.radius * -1.0, body.inside), body.radius, math("MULTIPLY", self.size, 0.5**index))
            for index, body in enumerate(strewn)
            for margin in (held.half_extent - abs(held.within - body.offset),)
            for near in (math("MINIMUM", margin["X"], margin["Y"]) < body.radius * 0.6,)
        )
        return reduce(struck, chips, held)


# --- [JOINTS]


class Joint(msgspec.Struct, frozen=True, kw_only=True):
    """Section the mortar is struck to."""

    recess: Annotated[Offset, msgspec.Meta(description="Depth behind the faces, overfilled below 0", extra={"usual": (0.0, 0.01)})] = 0.003
    hollow: Annotated[Offset, msgspec.Meta(description="Further depth at the middle, a bead below 0", extra={"usual": (-0.005, 0.005)})] = 0.0012
    fullness: Annotated[Amount, msgspec.Meta(description="Exponent of the hollow: 1 a V, 2 round, more flatter")] = 2.0
    splay: Annotated[Offset, msgspec.Meta(description="Fall from the side it sheds toward to the other, struck below 0", extra={"usual": (-0.006, 0.006)})] = 0.0
    feather: Annotated[Amount, msgspec.Meta(description="Slope at which mortar thins over a unit's face, less smears it further", extra={"usual": (0.2, 4.0)})] = 2.5


class Mortar(msgspec.Struct, frozen=True, kw_only=True):
    """Lime or cement paste and the sand packed in it."""

    color: Color = (0.40, 0.355, 0.285, 1.0)
    roughness: Share = 0.92
    pale: Annotated[Color, msgspec.Meta(description="Color of the palest sand")] = (0.62, 0.55, 0.43, 1.0)
    dark: Annotated[Color, msgspec.Meta(description="Color of the darkest sand")] = (0.10, 0.085, 0.07, 1.0)
    sand: Annotated[Length, msgspec.Meta(description="Breadth of the coarsest sand", extra={"usual": (0.0005, 0.004)})] = 0.0018
    share: Annotated[Share, msgspec.Meta(description="Share of the face the sand takes")] = 0.24
    relief: Annotated[Length, msgspec.Meta(description="Unevenness of the packed face", extra={"usual": (0.0, 0.002)})] = 0.0006
    mottle: Annotated[Share, msgspec.Meta(description="Change of tone from batch to batch and place to place", extra={"usual": (0.02, 0.3)})] = 0.12
    hardness: Annotated[Share, msgspec.Meta(description="Resistance to wear, Mohs over 10")] = 0.25
    pores: Annotated[Share, msgspec.Meta(description="Open share, which water darkens")] = 0.3


class Pointing(Process, frozen=True, kw_only=True):
    """Fills the joints with mortar, strikes them, and leaves a smear beside them."""

    mortar: Mortar = Mortar()
    joint: Joint = Joint()
    missing: Annotated[Share, msgspec.Meta(description="Share of the joint its mortar fell out of", extra={"usual": (0.0, 0.1)})] = 0.02
    cavity: Annotated[Length, msgspec.Meta(description="Depth left where it fell out", extra={"usual": (0.005, 0.03)})] = 0.012
    crumble: Annotated[Length, msgspec.Meta(description="Distance between places it fell out", extra={"usual": (0.02, 0.1)})] = 0.06
    smear: Annotated[Share, msgspec.Meta(description="Share of the arris mortar was left on", extra={"usual": (0.0, 0.2)})] = 0.12
    reach: Annotated[Length, msgspec.Meta(description="Distance a smear spreads from the joint", extra={"usual": (0.004, 0.03)})] = 0.012
    tooling: Annotated[Share, msgspec.Meta(description="How firmly a jointer compacts the paste and drags its sand")] = 0.4
    age: Annotated[Years, msgspec.Meta(description="Time since it was pointed, less than the wall's own after a repair")] = 100.0

    def formed(self, held: SurfaceState, /) -> SurfaceState:
        """Beds the mortar behind the faces, then keeps it wherever it stands above them, as it does over a chipped arris."""
        smeared = held.laid(self._smear(held), math("MULTIPLY", self.reach, 0.5))
        mortar = self._packed(held)
        contact = mortar.coat_height - smeared.coat_height
        width = math("MAXIMUM", held.step, math("MULTIPLY", self.mortar.sand, 0.4))
        return smeared.joined(mortar, profile(contact, (width * -0.5, width * 0.5)))

    def _smear(self, held: SurfaceState, /) -> Layer:
        """Thin residue, thickest at the arris, broken up by the drag of the trowel."""
        behind = positive(held.edge_distance * -1.0) / self.reach
        load = positive(ruggedness(held.site, math("MULTIPLY", self.reach, 2.0), 0.6, seed=math("ADD", self.seed, 11.0)) + deviate(self.smear) - behind)
        return Layer(substance=Substance.of(self.mortar.color, self.mortar.roughness), thickness=load * 0.00012, hiding=number(0.00009))

    def _packed(self, held: SurfaceState, /) -> SurfaceState:
        """Mortar at every place, as it lies in the joint and as it would feather over the faces beside it."""
        joint, mortar, seed = self.joint, self.mortar, math("ADD", self.seed, 20.0)
        across = math("DIVIDE", held.edge_distance * 2.0, held.gap, clamp=True)
        bowed = 1.0 - math("POWER", 1.0 - across, joint.fullness)
        above = mixed(held.inward["Y"] < held.inward["X"], 0.0, math("SIGN", held.within["Y"]))
        level = held.bed - joint.recess - bowed * joint.hollow - above * (1.0 - across) * math("MULTIPLY", joint.splay, 0.5)
        feathered = positive(held.edge_distance * -1.0) * joint.feather
        fallen = patches(ruggedness(held.site, self.crumble, 0.6, seed=seed), self.missing) * profile(held.edge_distance, (0.0, math("MULTIPLY", self.reach, 0.2)))
        batch = math("EXPONENT", ruggedness(held.site, 0.4, 0.6, seed=math("ADD", seed, 3.0)) * mortar.mottle)
        flat = msgspec.structs.replace(
            held,
            stock=held.site + xyz(7.0, 3.0, 5.0),
            element=xyz(0.0, 0.0, -1.0),
            part=number(0.0),
            height=level - feathered,
            coat_height=level - feathered,
            carried=level - feathered,
            slope_variance=number(0.0),
            body=Substance.of(mortar.color, mortar.roughness).toned(batch),
            layers=SurfaceState().layers,
            scattering=number(0.0),
            hardness=number(mortar.hardness),
            pores=number(mortar.pores),
            plane=level,
            age=number(self.age),
        )
        rough = ruggedness(held.site, 0.02, 0.6, seed=math("ADD", seed, 5.0)) * mortar.relief
        dragged = reduce(lambda sum_, mark: sum_ + mark.pressure, strands(held.site, 0.03, mortar.sand, 0.3, stray=0.002, seed=math("ADD", seed, 7.0)), number(0.0))
        loosened = 1.0 - math("MULTIPLY", self.tooling, 0.7)
        packed = flat.raised(rough * loosened - fallen * self.cavity - dragged * self.tooling * math("MULTIPLY", mortar.sand, 0.25), 0.01, deviation=mortar.relief)

        def bedded(state: SurfaceState, body: tuple[int, Expr, Expr, Expr], /) -> SurfaceState:
            index, cover, dome, shade = body
            breadth = math("MULTIPLY", mortar.sand, 0.5**index)
            grain = Substance.of(mixed(shade, mortar.dark, mortar.pale), 0.6)
            shown = msgspec.structs.replace(state, body=grain.over(state.body, cover))
            return shown.raised(cover * dome * breadth * 0.35 * loosened, breadth, deviation=breadth * 0.08)

        grains = tuple(
            (index, body.cover(math("MULTIPLY", mortar.sand, 0.15)), body.dome, body.marks["Red"]) for index, body in enumerate(bodies(flat.stock, mortar.sand, mortar.share, halvings=2, seed=seed))
        )
        return reduce(bedded, grains, packed)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Bond", "Breaks", "EdgeSection", "Joint", "Mortar", "Order", "Pointing", "Tolerance", "Units"]

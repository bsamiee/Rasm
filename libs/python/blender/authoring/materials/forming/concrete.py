"""Concrete poured in lifts against a form, with the boards, seams and ties the form leaves in it."""

from typing import Annotated, override

import msgspec

from rasm.materials.forming.fields import Courses, deviate, patches, profile, ruggedness
from rasm.materials.forming.processes import Layer, Length, number, Offset, Place, Process, Share, Substance, SurfaceState
from rasm.materials.surfaces.inputs import Color, Ior
from rasm.nodes.expressions.textures import WhiteNoise
from rasm.nodes.expressions.values import clamp, combine_xyz, Input, math, mix, positive, vector_math

# --- [TYPES] ----------------------------------------------------------------------------

type Toning = Annotated[Input[float], msgspec.Meta(ge=-2.0, le=2.0)]


class Paste(Process, frozen=True, kw_only=True):
    """Hardens cement paste, clouded in two shades, with weak pale fines where it bled."""

    color: Color = (0.40, 0.385, 0.36, 1.0)
    shade: Annotated[Color, msgspec.Meta(description="Color of the darker clouds")] = (0.27, 0.25, 0.225, 1.0)
    roughness: Annotated[Share, msgspec.Meta(description="Roughness of the skin", extra={"usual": (0.5, 0.95)})] = 0.86
    ior: Ior = 1.52
    shaded: Annotated[Share, msgspec.Meta(description="Share of the face the darker clouds take")] = 0.33
    cloud: Annotated[Length, msgspec.Meta(description="Size of the largest cloud", extra={"usual": (0.1, 1.5)})] = 0.7
    stretch: Annotated[Input[float], msgspec.Meta(ge=0.05, le=20.0, description="Height of a cloud over its width", extra={"usual": (0.3, 3.0)})] = 1.8
    contrast: Annotated[Share, msgspec.Meta(description="Sharpness of the border between shades", extra={"usual": (0.0, 0.7)})] = 0.35
    flour: Annotated[Share, msgspec.Meta(description="Standard deviation of tone between grains of cement and filler", extra={"usual": (0.0, 0.1)})] = 0.04
    grain: Annotated[Length, msgspec.Meta(description="Distance between those grains", extra={"usual": (0.0002, 0.001)})] = 0.0006
    relief: Annotated[Length, msgspec.Meta(description="Standard deviation of the skin over them", extra={"usual": (0.0, 0.0002)})] = 0.00002
    laitance: Annotated[Share, msgspec.Meta(description="Share of the face under weak pale fines that bled up")] = 0.2
    fines: Annotated[Color, msgspec.Meta(description="Color of those fines")] = (0.56, 0.545, 0.51, 1.0)
    crust: Annotated[Length, msgspec.Meta(description="Thickness of the fines, which wear off first", extra={"usual": (0.0, 0.0005)})] = 0.00012
    porosity: Annotated[Share, msgspec.Meta(description="Open share, which water darkens", extra={"usual": (0.05, 0.3)})] = 0.16
    hardness: Annotated[Share, msgspec.Meta(description="Resistance to wear, Mohs over 10")] = 0.45

    @override
    def formed(self, held: SurfaceState, /) -> SurfaceState:
        """Clouds the paste, and lays the fines on it as a skin of their own."""
        seed, stretched = held.object + self.seed, held.stock / combine_xyz(1.0, self.stretch, 1.0)
        shaded = patches(ruggedness(stretched, self.cloud, 0.55, seed=seed + 1.0, octaves=6.0), self.shaded, mix(self.contrast, 3.0, 0.3))
        flour = ruggedness(held.stock, self.grain, 0.5, seed=seed + 2.0, octaves=2.0)
        bled = patches(ruggedness(stretched, math("MULTIPLY", self.cloud, 0.45), 0.6, seed=seed + 3.0), self.laitance, 0.9)
        paste = Substance.of(mix(shaded, self.color, self.shade), self.roughness, ior=self.ior).toned(math("EXPONENT", flour * self.flour))
        skin = Layer(substance=Substance.of(self.fines, 0.95), thickness=bled * self.crust, hiding=number(0.00015))
        body = held.replaced(paste, hardness=self.hardness, pores=self.porosity)
        return body.raised(flour * self.relief, self.grain, deviation=self.relief).coated(skin)


class Lifts(Process, frozen=True, kw_only=True):
    """Pours a wall in lifts, each a batch of its own, darker where water rose to its top and marked by a line where the next one met it."""

    height: Annotated[Length, msgspec.Meta(description="Height of a lift", extra={"usual": (0.3, 2.0)})] = 0.8
    variation: Annotated[Share, msgspec.Meta(description="Difference in height between lifts")] = 0.3
    slump: Annotated[Length, msgspec.Meta(description="Departure of the line from level", extra={"usual": (0.0, 0.2)})] = 0.05
    reach: Annotated[Length, msgspec.Meta(description="Distance between its rises", extra={"usual": (0.2, 2.0)})] = 0.7
    tone: Annotated[Share, msgspec.Meta(description="Standard deviation of tone between batches", extra={"usual": (0.0, 0.15)})] = 0.025
    bleed: Annotated[Toning, msgspec.Meta(description="Change of tone at the top of a lift, darker below 0", extra={"usual": (-0.3, 0.2)})] = -0.06
    depth: Annotated[Length, msgspec.Meta(description="Distance below the top it reaches", extra={"usual": (0.02, 0.3)})] = 0.05
    line: Annotated[Offset, msgspec.Meta(description="Depth of the line between two lifts, a lip below 0", extra={"usual": (-0.002, 0.003)})] = 0.0004
    width: Annotated[Length, msgspec.Meta(description="Width of that line", extra={"usual": (0.001, 0.02)})] = 0.004

    @override
    def formed(self, held: SurfaceState, /) -> SurfaceState:
        """Finds the lift each place was poured in, and how far below its top."""
        seed = held.object + self.seed
        height = held.site["Y"] + ruggedness(combine_xyz(held.site["X"]), self.reach, 0.5, seed=seed) * self.slump
        lifts = Courses(pitch=number(self.height), departure=math("MULTIPLY", math("MULTIPLY", self.height, self.variation), 0.45), seed=seed)
        lift = lifts.at(height)
        above, below = lifts.edge(lift + 1.0) - height, height - lifts.edge(lift)
        batch = deviate(WhiteNoise().node(combine_xyz(lift, seed, 3.0), socket="Value")) * self.tone
        risen = math("EXPONENT", above / self.depth * -1.0) * self.bleed * (1.0 + ruggedness(held.site, 0.15, 0.6, seed=seed + 1.0) * 0.5)
        seam = positive(1.0 - math("MINIMUM", above, below) * 2.0 / self.width)
        broken = clamp(0.6 + ruggedness(held.site, 0.2, 0.6, seed=seed + 2.0) * 0.5)
        return held.toned(math("EXPONENT", batch + risen)).pressed(seam * seam * broken * self.line * -1.0, self.width)


class WoodGrain(Process, frozen=True, kw_only=True):
    """Stands the grain of a sawn board in each piece, or prints it in reverse, as concrete takes it from its form."""

    relief: Annotated[Offset, msgspec.Meta(description="Height late wood stands proud of early wood, a print in reverse below 0", extra={"usual": (-0.001, 0.001)})] = -0.0004
    ring: Annotated[Length, msgspec.Meta(description="Width of a year", extra={"usual": (0.001, 0.012)})] = 0.005
    crown: Annotated[Length, msgspec.Meta(description="Distance from the face to the heart of the log, less for wider arches", extra={"usual": (0.0, 0.3)})] = 0.05
    taper: Annotated[Share, msgspec.Meta(description="Lean of the years from the length of a board", extra={"usual": (0.0, 0.08)})] = 0.02
    waver: Annotated[Length, msgspec.Meta(description="Departure of the grain from its line", extra={"usual": (0.0, 0.02)})] = 0.004
    fiber: Annotated[Length, msgspec.Meta(description="Breadth of a fiber", extra={"usual": (0.0002, 0.002)})] = 0.0007
    fibers: Annotated[Share, msgspec.Meta(description="Relief of the fibers over that of the years")] = 0.35
    knots: Annotated[Share, msgspec.Meta(description="Share of places along a board that hold a knot")] = 0.3
    knot: Annotated[Length, msgspec.Meta(description="Diameter of the largest knot", extra={"usual": (0.005, 0.06)})] = 0.028
    spacing: Annotated[Length, msgspec.Meta(description="Distance between those places", extra={"usual": (0.2, 1.5)})] = 0.5
    tone: Annotated[Toning, msgspec.Meta(description="Change of tone on late wood, or on the paste it touched", extra={"usual": (-0.8, 0.3)})] = -0.08

    @override
    def formed(self, held: SurfaceState, /) -> SurfaceState:
        """Cuts each piece from a log of its own, whose years part around its knots."""
        seed, own = held.object + self.seed, held.draw(self.seed, 1.0)
        breadth = math("MINIMUM", held.half_extent["Y"], 0.2)
        point = held.within + combine_xyz((own["Red"] - 0.5) * 40.0)
        heart = point["Y"] - (own["Green"] - 0.5) * breadth * 2.4 + ruggedness(combine_xyz(point["X"], own["Blue"] * 9.0), 0.6, 0.45, seed=seed, octaves=3.0) * self.waver
        deep = math("MULTIPLY", self.crown, 0.3) + own["Blue"] * self.crown + abs(held.within["X"] + own["Green"] * 2.0 - 1.0) * self.taper

        cell = math("FLOOR", point["X"] / self.spacing)
        marks = WhiteNoise(noise_dimensions="4D").node(combine_xyz(cell, own["Green"] * 64.0), seed)
        size = mix(WhiteNoise().node(combine_xyz(cell, seed, 7.0), socket="Value"), 0.35, 1.0) * self.knot * 0.5
        aside = WhiteNoise().node(combine_xyz(cell, seed, 11.0), socket="Value")
        away = combine_xyz((math("FRACT", point["X"] / self.spacing) - 0.5) * self.spacing, point["Y"] - (aside - 0.5) * breadth * 1.6)
        distance = vector_math("LENGTH", away / combine_xyz(1.25, 1.0, 1.0)) + ruggedness(point, self.knot, 0.5, seed=seed + 1.0, octaves=2.0) * size * 0.08
        present = marks < self.knots
        parted = math("EXPONENT", (distance / (size * 2.4)) ** 2.0 * -1.0) * present * size * 2.2

        years = (math("SQRT", heart * heart + deep * deep) + parted) / self.ring
        uneven = years + ruggedness(combine_xyz(math("FLOOR", years) * 0.37, seed), 1.0, seed=seed + 2.0, octaves=1.0) * 0.12
        late = math("FRACT", uneven)
        season = late**3.0 * (1.0 - profile(late, (0.92, 1.0)))
        inside = 1.0 - profile(distance, (size * 0.85, size))
        tight = 0.75 + math("SINE", distance / size * 22.0) * 0.25
        wood = mix(inside * present, season, tight)
        thread = ruggedness(point / combine_xyz(60.0, 1.0, 1.0), self.fiber, 0.5, seed=seed + 3.0, octaves=2.0) * self.fibers * 0.4
        printed = held.toned(math("EXPONENT", wood * self.tone))
        return printed.raised((wood - 0.3 + thread) * self.relief, math("MULTIPLY", self.ring, 0.4), deviation=math("MULTIPLY", math("ABSOLUTE", self.relief), 0.3))


class Formwork(Process, frozen=True, kw_only=True):
    """Strikes the form its panels made, laid by Units with no depth: fins where paste ran into the seams, dark leaks beside them, and oil."""

    fin: Annotated[Length, msgspec.Meta(description="Height of a fin", extra={"usual": (0.0, 0.004)})] = 0.0009
    fin_share: Annotated[Share, msgspec.Meta(description="Share of a seam that kept its fin")] = 0.55
    breaks: Annotated[Length, msgspec.Meta(description="Distance between places a fin broke off", extra={"usual": (0.02, 0.5)})] = 0.12
    batch: Annotated[Share, msgspec.Meta(description="Standard deviation of tone between panels", extra={"usual": (0.0, 0.15)})] = 0.04
    leak: Annotated[Toning, msgspec.Meta(description="Change of tone where water left through a seam", extra={"usual": (-0.5, 0.2)})] = -0.16
    leakage: Annotated[Length, msgspec.Meta(description="Distance from the seam it left", extra={"usual": (0.003, 0.05)})] = 0.012
    release: Annotated[Share, msgspec.Meta(description="Share of the face where form oil gathered")] = 0.18
    stain: Annotated[Toning, msgspec.Meta(description="Change of tone under that oil", extra={"usual": (-0.5, 0.3)})] = -0.1
    spread: Annotated[Length, msgspec.Meta(description="Size of an oiled place", extra={"usual": (0.02, 0.4)})] = 0.1

    @override
    def formed(self, held: SurfaceState, /) -> SurfaceState:
        """Tones each panel as one and each seam along its length, then raises what the seams let through."""
        seed = held.object + self.seed
        soft = math("MAXIMUM", held.step, held.joint_width * 0.35)
        seam = profile(held.edge_distance, (soft * -0.5, soft * 0.5))
        rough = ruggedness(held.site, math("MULTIPLY", self.breaks, 0.2), 0.6, seed=seed + 1.0)
        whole = patches(ruggedness(held.site, self.breaks, 0.55, seed=seed), self.fin_share, 0.4)
        leaked = math("EXPONENT", math("MINIMUM", held.edge_distance, 0.0) / self.leakage) * clamp(0.7 + ruggedness(held.site, 0.3, 0.5, seed=seed + 2.0) * 0.4)
        oiled = patches(ruggedness(held.stock / combine_xyz(1.0, 2.5, 1.0), self.spread, 0.6, seed=seed + 3.0), self.release, 1.2)
        panel = deviate(held.draw(self.seed, 1.0)["Red"]) * self.batch
        struck = held.toned(math("EXPONENT", panel + leaked * self.leak + oiled * self.stain))
        return struck.raised(seam * whole * positive(1.0 + rough * 0.35) * self.fin, 0.001, deviation=0.0001)


class Ties(Process, frozen=True, kw_only=True):
    """Leaves the cones of the ties that held a form, open or plugged with mortar."""

    along: Annotated[Length, msgspec.Meta(description="Distance between ties along the wall", extra={"usual": (0.3, 1.5)})] = 0.6
    up: Annotated[Length, msgspec.Meta(description="Distance between them up it", extra={"usual": (0.3, 1.5)})] = 0.6
    origin: Annotated[Place, msgspec.Meta(description="Place of the first tie")] = (0.3, 0.3, 0.0)
    radius: Annotated[Length, msgspec.Meta(description="Radius of a cone at the face", extra={"usual": (0.008, 0.03)})] = 0.014
    taper: Annotated[Share, msgspec.Meta(description="Radius of its floor over that at the face")] = 0.8
    depth: Annotated[Length, msgspec.Meta(description="Depth of a cone", extra={"usual": (0.005, 0.04)})] = 0.018
    stray: Annotated[Length, msgspec.Meta(description="Distance a tie misses its place", extra={"usual": (0.0, 0.01)})] = 0.001
    halo: Annotated[Length, msgspec.Meta(description="Distance around a tie that water stained", extra={"usual": (0.0, 0.04)})] = 0.012
    tone: Annotated[Toning, msgspec.Meta(description="Change of tone there", extra={"usual": (-0.6, 0.2)})] = -0.15
    plugged: Annotated[Share, msgspec.Meta(description="Share of the cones filled with mortar")] = 0.0
    plug: Annotated[Color, msgspec.Meta(description="Color of that mortar")] = (0.38, 0.37, 0.35, 1.0)
    recess: Annotated[Length, msgspec.Meta(description="Depth of a plug behind the face", extra={"usual": (0.0, 0.01)})] = 0.004

    @override
    def formed(self, held: SurfaceState, /) -> SurfaceState:
        """Sinks a cone at each place of the grid, and stands mortar in the share of them that was filled."""
        seed, pitch = held.object + self.seed, combine_xyz(self.along, self.up, 1.0)
        point = vector_math("SUBTRACT", held.site, self.origin)
        cell = vector_math("FLOOR", point / pitch + (0.5, 0.5, 0.0))
        marks = combine_xyz(cell["X"], cell["Y"], seed)
        off = combine_xyz(*(WhiteNoise(noise_dimensions="4D").node(marks, stream) - 0.5 for stream in (1.0, 2.0))) * self.stray * 2.0
        away = point - cell * pitch - off
        inward = self.radius - vector_math("LENGTH", combine_xyz(away["X"], away["Y"]))
        wall = positive(math("MULTIPLY", self.radius, math("SUBTRACT", 1.0, self.taper)))
        filled = WhiteNoise(noise_dimensions="4D").node(marks, 3.0) < self.plugged
        floor = mix(filled, self.depth, math("MAXIMUM", self.recess, 0.0002))
        sunk = clamp(inward / (wall * floor / self.depth + 0.0002)) * (inward > 0.0) * floor
        stained = math("EXPONENT", positive(inward * -1.0) / self.halo * -1.0) * (1.0 - (inward > 0.0)) * self.tone
        cut = held.toned(math("EXPONENT", stained)).carved(sunk)
        mortar = Substance.of(self.plug, 0.9).toned(math("EXPONENT", ruggedness(held.stock, 0.004, 0.6, seed=seed + 4.0) * 0.06))
        return msgspec.structs.replace(cut, body=mortar.over(cut.body, filled * (inward > wall * 0.5)))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Formwork", "Lifts", "Paste", "Ties", "WoodGrain"]

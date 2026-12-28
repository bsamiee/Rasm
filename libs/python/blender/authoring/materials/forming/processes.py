"""The surface a material's processes pass along, and what each process is."""

from abc import abstractmethod
from collections.abc import Callable, Mapping
from enum import Enum
from functools import cache, reduce
from inspect import cleandoc, Parameter, Signature
from itertools import starmap
from math import tau
from typing import Annotated, get_type_hints, override, Protocol, Self

import bpy
import msgspec

from rasm.materials.forming.fields import Amount, Angle, Direction, draws, fading, in_meters, inputs, Length, Offset, Place, profile, Relief, resolved, Share, usual, Variation, Years
from rasm.materials.surfaces.inputs import Color, Ior
from rasm.materials.surfaces.normals import shading_vector, uv_frame
from rasm.nodes.expressions.conditions import menu_switches
from rasm.nodes.expressions.values import clamp, combine_color, combine_xyz, Expr, Input, math, mix, positive, vector_math, vector_rotate
from rasm.nodes.expressions.zones import combine_bundle, separate_bundle
from rasm.nodes.groups.definitions import Body, node_group
from rasm.nodes.interfaces.controls import item_key, replace_controls

# --- [TYPES] ----------------------------------------------------------------------------

type Formed = Annotated[
    Expr | None, bpy.types.NodeSocketBundle, msgspec.Meta(description="Surface the processes before this one formed. Left open, the process works on bare stock in the object's own meters")
]
type _Tint = Annotated[Expr, bpy.types.NodeSocketColor]
type _Vector = Annotated[Expr, bpy.types.NodeSocketVector]


# --- [SURFACE]


def number(value: Input[float], /) -> Expr:
    """States a number as an expression."""
    return value if isinstance(value, Expr) and value.socket_type is bpy.types.NodeSocketFloat else math("ADD", value, 0.0)


def colored(value: Input, /) -> Expr:
    """States a color as an expression."""
    return value if isinstance(value, Expr) and value.socket_type is bpy.types.NodeSocketColor else mix(0.0, value, value, socket_type=bpy.types.NodeSocketColor)


class Substance(msgspec.Struct, frozen=True, kw_only=True):
    """What a body or a layer is made of, dry."""

    color: _Tint
    roughness: Expr
    ior: Expr = number(1.5)
    metalness: Expr = number(0.0)
    edge_tint: _Tint = combine_color(1.0, 1.0, 1.0)

    @classmethod
    def of(cls, color: Input, roughness: Input[float], /, *, ior: Input[float] = 1.5) -> Self:
        """States a mineral, paste or film by its color and roughness."""
        return cls(color=colored(color), roughness=number(roughness), ior=number(ior))

    def toned(self, change: Input[float], /) -> Self:
        """The same substance lighter or darker, by the logarithm of what its color is multiplied by."""
        return msgspec.structs.replace(self, color=self.color * math("EXPONENT", change))

    def over(self, lower: "Substance", share: Expr, /) -> "Substance":
        """This substance over a share of another."""
        held = {name: mix(share, getattr(lower, name), getattr(self, name)) for name in self.__struct_fields__}
        return Substance(**{**held, "roughness": mix(share, lower.roughness**4.0, self.roughness**4.0) ** 0.25})


class Layer(msgspec.Struct, frozen=True, kw_only=True):
    """Skin, film or crust on a body.

    `hiding` is the thickness in meters that hides two thirds of what lies beneath an opaque layer,
    and the depth over which light takes the color of a clear one.
    """

    substance: Substance
    thickness: Expr
    hiding: Expr = number(0.0001)
    clear: Expr = number(0.0)

    @classmethod
    def of(cls, color: Input, roughness: Input[float], thickness: Input[float], hiding: Input[float], /, *, ior: Input[float] = 1.5, clear: Input[float] = 0.0) -> Self:
        """States a skin, film or crust by its color, roughness and thickness."""
        return cls(substance=Substance.of(color, roughness, ior=ior), thickness=number(thickness), hiding=number(hiding), clear=number(clear))

    @property
    def opacity(self) -> Expr:
        """Share of what lies beneath that the layer hides."""
        return (1.0 - self.clear) * (1.0 - fading(self.thickness, self.hiding))

    @property
    def transmittance(self) -> Expr:
        """Color light keeps on its way through a clear layer and back."""
        depth, color = self.thickness / self.hiding, self.substance.color
        kept = combine_color(color["Red"] ** depth, color["Green"] ** depth, color["Blue"] ** depth)
        return mix(self.clear, (1.0, 1.0, 1.0, 1.0), kept)

    def over(self, lower: Substance, /) -> Substance:
        """What shows of a substance beneath the layer."""
        shown = self.substance.over(lower, self.opacity)
        return msgspec.structs.replace(shown, color=shown.color * self.transmittance)


class Solid(msgspec.Struct, frozen=True, kw_only=True):
    """What a body is like beside its color."""

    roughness: Annotated[Share, msgspec.Meta(description="Roughness of its dry face, inside the finest relief"), usual(0.05, 0.95)] = 0.8
    ior: Ior = 1.5
    hardness: Annotated[Share, msgspec.Meta(description="Resistance to wear, Mohs over 10")] = 0.5
    pores: Annotated[Share, msgspec.Meta(description="Open share, which water darkens"), usual(0.0, 0.5)] = 0.0


class Coating(msgspec.Struct, frozen=True, kw_only=True):
    """What a wash, a run, dust or a crust is made of."""

    color: Color = (0.5, 0.48, 0.45, 1.0)
    roughness: Share = 0.9
    hiding: Annotated[Length, msgspec.Meta(description="Thickness that hides what lies beneath"), usual(0.000002, 0.0002)] = 0.0001

    def layer(self, thickness: Input[float], /) -> Layer:
        """The film at a thickness."""
        return Layer.of(self.color, self.roughness, thickness, self.hiding)


class Crust(Coating, frozen=True, kw_only=True):
    """Coating that turns from one color to another as it ages."""

    aged: Annotated[Color, msgspec.Meta(description="Color it turns to")] = (0.5, 0.48, 0.45, 1.0)
    turning: Annotated[Years, msgspec.Meta(description="Time in which it turns")] = 10.0

    def aged_layer(self, thickness: Input[float], years: Expr, /) -> Layer:
        """The film at a thickness, some years after it formed."""
        return Layer.of(mix(fading(years, self.turning), self.aged, self.color), self.roughness, thickness, self.hiding)


_NOTHING = Layer(substance=Substance(color=combine_color(1.0, 1.0, 1.0), roughness=number(0.8)), thickness=number(0.0))


class SurfaceState(msgspec.Struct, frozen=True, kw_only=True):
    """Everything a later process may read of a surface, in meters, kelvin and years.

    A link carries each property under its name here, and saved materials hold those links. A process
    of a later release reads what an earlier one left by these names, so a new property is safe to
    add, and a name keeps its meaning.

    Places are X along the face, Y up it and Z out of it. `site` is the place on the wall and
    `stock` the place in the block a piece was cut from. `along` and `upward` are the directions of
    X and Y in the world. `within` is the place in the piece's own frame, from its middle,
    `half_extent` how far it reaches and `turn` the angle its length makes with X. `lay` is the
    direction of the finest marks in X and Y. `height` is the body and `coat_height` the outermost
    face, which stand apart where a clear layer lies between them. `carried` is the part of the
    outermost face the mesh takes, the water on it included, wherever `step` states a distance
    between its vertices. `heat` is 0 where nothing fired the body. Colors are dry, `moisture` and
    `water` darken them once the material is shaded.
    """

    site: _Vector = combine_xyz()
    stock: _Vector = combine_xyz()
    facing: _Vector = combine_xyz(0.0, -1.0, 0.0)
    along: _Vector = combine_xyz(1.0, 0.0, 0.0)
    upward: _Vector = combine_xyz(0.0, 0.0, 1.0)
    element: _Vector = combine_xyz()
    center: _Vector = combine_xyz()
    within: _Vector = combine_xyz()
    half_extent: _Vector = combine_xyz(1000.0, 1000.0, 1000.0)
    turn: Expr = number(0.0)
    part: Expr = number(0.0)
    lot: Expr = number(0.0)
    object: Expr = number(0.0)
    edge_distance: Expr = number(-1000.0)
    joint_width: Expr = number(0.0)
    bed: Expr = number(0.0)
    plane: Expr = number(0.0)

    height: Expr = number(0.0)
    coat_height: Expr = number(0.0)
    carried: Expr = number(0.0)
    slope_variance: Expr = number(0.0)

    body: Substance = Substance(color=combine_color(0.5, 0.48, 0.45), roughness=number(0.8))
    layers: tuple[Layer, Layer, Layer] = (_NOTHING, _NOTHING, _NOTHING)
    scattering: Expr = number(0.0)
    free_path: _Vector = combine_xyz()
    refractive_index: _Vector = combine_xyz()
    extinction: _Vector = combine_xyz()
    lay: _Vector = combine_xyz(1.0, 0.0, 0.0)
    anisotropy: Expr = number(0.0)
    thin_film_thickness: Expr = number(0.0)
    thin_film_ior: Expr = number(1.4)

    hardness: Expr = number(0.5)
    heat: Expr = number(0.0)
    age: Expr = number(100.0)
    pores: Expr = number(0.0)
    moisture: Expr = number(0.0)
    water: Expr = number(0.0)
    deposit: Expr = number(0.0)

    step: Expr = number(0.0)
    footprint: Expr = number(0.0)
    meters_per_unit: Expr = number(1.0)

    # --- [LINKS]

    @classmethod
    def entered(cls, surface: Input, /) -> Self:
        """Reads the surface a link carries, bare stock standing in for each property the link lacks."""
        kind = bpy.types.NodeSocketBundle
        held = Expr(kind=bpy.types.NodeJoinBundle, inputs=(("Bundle", surface), ("Bundle", _bare())), socket="Bundle", socket_type=kind)
        return separate_bundle(held, cls())

    @property
    def bundle(self) -> dict[str, Input]:
        """One link that carries the whole surface."""
        return {"surface": combine_bundle(self)}

    @property
    def condition(self) -> dict[str, Input]:
        """What its history left of a place, for a bake to keep and a control to follow."""
        return {name: getattr(self, name) for name in ("edge_distance", "hardness", "heat", "age", "pores", "moisture", "water", "deposit")}

    # --- [PIECES]

    @property
    def inward(self) -> Expr:
        """Distances from the piece's straight sides, along it and up it."""
        return self.half_extent - abs(self.within)

    def draw(self, seed: Expr, stream: float, /) -> Expr:
        """Three uniform numbers of the piece, apart for every stream."""
        return draws(self.element, seed + stream)

    @property
    def hollow(self) -> Expr:
        """Depth below the face the piece was given."""
        return self.plane - self.coat_height

    def sunk(self, reach: Input[float], /) -> Expr:
        """How far a place lies in a hollow of a depth, from 1 at its floor to -1 on a crest as high."""
        return clamp(self.hollow / reach, -1.0, 1.0)

    def arris(self, reach: Input[float], /) -> Expr:
        """How near a place is to the edge of its piece, 1 there and falling off inward over a reach."""
        return fading(self.edge_distance * -1.0, reach)

    def years(self, age: Input[float], /) -> Expr:
        """Time weather had, the lesser of its own and the age of the face."""
        return math("MINIMUM", age, self.age)

    # --- [SUBSTANCE]

    def replaced(self, body: Substance, solid: Solid, /) -> Self:
        """Makes the body of another substance, and keeps its place, its pieces and its relief."""
        return msgspec.structs.replace(
            self,
            body=body,
            layers=_BARE.layers,
            hardness=number(solid.hardness),
            pores=number(solid.pores),
            scattering=_BARE.scattering,
            refractive_index=_BARE.refractive_index,
            extinction=_BARE.extinction,
            anisotropy=_BARE.anisotropy,
            thin_film_thickness=_BARE.thin_film_thickness,
        )

    def made(self, color: Input, solid: Solid, /) -> Self:
        """Makes the body of a mineral, a paste or a metal by its color and what it is like."""
        return self.replaced(Substance.of(color, solid.roughness, ior=solid.ior), solid)

    def changed(self, change: Callable[[Substance], Substance], /) -> Self:
        """The same surface with one change made to its body and to every layer."""
        first, second, third = (layer if layer is _NOTHING else msgspec.structs.replace(layer, substance=change(layer.substance)) for layer in self.layers)
        return msgspec.structs.replace(self, body=change(self.body), layers=(first, second, third))

    def toned(self, change: Input[float], /) -> Self:
        """The same surface lighter or darker, through every layer, by the logarithm of what its color is multiplied by."""
        return self.changed(lambda substance: substance.toned(change))

    @property
    def bare(self) -> Expr:
        """Share of the body no layer hides."""
        return reduce(lambda share, layer: share * (1.0 - layer.opacity), self.layers, number(1.0))

    # --- [RELIEF]

    def raised(self, rise: Expr, pitch: Input[float] | None = None, /, *, deviation: Input[float] = 0.0) -> Self:
        """Moves the body and what lies on it, a pitch leaving relief finer than the mesh to the normal and finer than a pixel to the highlight."""
        if pitch is None:
            seen, meshed, hidden = rise, rise, number(0.0)
        else:
            kept, slope = resolved(self.footprint, pitch), number(deviation * tau / pitch)
            seen, meshed = rise * kept, rise * kept * resolved(self.step * 2.0, pitch)
            hidden = (1.0 - kept * kept) * slope * slope
        return msgspec.structs.replace(self, height=self.height + seen, coat_height=self.coat_height + seen, carried=self.carried + meshed, slope_variance=self.slope_variance + hidden)

    def roughened(self, relief: Relief, place: Expr, seed: Input[float], /, *, octaves: float = 5.0) -> Self:
        """Moves the body and what lies on it by random relief."""
        return self.raised(relief.at(place, seed, octaves=octaves), relief.wavelength, deviation=relief.height)

    def surface_tone(self, variation: Variation, place: Expr, seed: Input[float], relief: Expr, /) -> Self:
        """Exposed grains pale and recesses retain color. Mixing varies independently at one eighth strength."""
        rim = self.arris(variation.wavelength) * math("SIGN", self.edge_distance * -1.0)
        form = relief + rim - self.pores * self.moisture
        return self.toned(variation.amount * math("TANH", form + math("DIVIDE", variation.at(place, seed), variation.amount) * 0.125))

    def coated(self, layer: Layer, /) -> Self:
        """Adds a film or skin that keeps the relief beneath it, the deepest of three earlier layers joining the body."""
        deepest, lower, middle = self.layers
        return msgspec.structs.replace(self, body=deepest.over(self.body), layers=(lower, middle, layer))

    def laid(self, layer: Layer, pitch: Input[float] | None = None, /, *, deviation: Input[float] = 0.0) -> Self:
        """Adds a layer that raises the surface by its thickness."""
        return self.coated(layer).raised(layer.thickness, pitch, deviation=deviation)

    def glazed(self, layer: Layer, /) -> Self:
        """Adds a clear layer, under which the body keeps its own height."""
        held = self.coated(layer)
        return msgspec.structs.replace(held, coat_height=held.coat_height + layer.thickness, carried=held.carried + layer.thickness)

    def carved(self, depth: Expr, pitch: Input[float] | None = None, /, *, deviation: Input[float] = 0.0) -> Self:
        """Removes depth from the outside in, through as many layers as it reaches, so whatever lies beneath shows and the face it opens is new."""

        def peeled(held: tuple[Expr, tuple[Layer, ...]], layer: Layer, /) -> tuple[Expr, tuple[Layer, ...]]:
            left, above = held
            return positive(left - layer.thickness), (msgspec.structs.replace(layer, thickness=positive(layer.thickness - left)), *above)

        loss = positive(depth)
        opened, (lower, middle, upper) = reduce(peeled, reversed(self.layers), (loss, ()))
        cut, kept = self.raised(loss * -1.0, pitch, deviation=deviation), 1.0 - profile(opened, (0.0, 0.00002))
        return msgspec.structs.replace(
            cut,
            height=math("MINIMUM", self.height, cut.coat_height),
            layers=(lower, middle, upper),
            age=self.age * kept,
            deposit=self.deposit * kept,
            thin_film_thickness=self.thin_film_thickness * kept,
        )

    def pressed(self, lift: Expr, pitch: Input[float], /, *, deviation: Input[float] = 0.0) -> Self:
        """Cuts into the face where the lift is below 0, and raises it with what lies on it elsewhere."""
        return self.carved(positive(lift * -1.0), pitch).raised(positive(lift), pitch, deviation=deviation)

    def polished(self, share: Expr, /) -> Self:
        """Takes a share of the roughness off every layer and the relief too fine to see."""
        smoothed = self.changed(lambda substance: msgspec.structs.replace(substance, roughness=substance.roughness * (1.0 - share)))
        return msgspec.structs.replace(smoothed, slope_variance=self.slope_variance * (1.0 - share) ** 2.0)

    def stroked(self, direction: Expr, share: Expr, /) -> Self:
        """Turns the finest marks the way a tool ran in the frame of the piece, where it left more of them than there were."""
        heading = vector_rotate(direction, self.turn)
        return msgspec.structs.replace(self, lay=mix(share > self.anisotropy, self.lay, heading), anisotropy=math("MAXIMUM", self.anisotropy, share))

    @property
    def visible(self) -> Substance:
        """Dry substance that shows through every layer."""
        return reduce(lambda lower, layer: layer.over(lower), self.layers, self.body)

    def joined(self, other: Self, share: Expr, /) -> Self:
        """Another surface over a share of the area, each point keeping the piece and place of the surface that covers it."""

        def shared(factor: Expr, first: Expr, second: Expr, /) -> Expr:
            return first if first is second else mix(factor, first, second)

        def merged(first: Layer, second: Layer, /) -> Layer:
            """Both layers side by side, each giving its substance by the matter it brings, so a face without one adds nothing to the color of the other."""
            match first, second:
                case _ if first is second:
                    return first
                case _, _ if second is _NOTHING:
                    return msgspec.structs.replace(first, thickness=first.thickness * (1.0 - share))
                case _, _ if first is _NOTHING:
                    return msgspec.structs.replace(second, thickness=second.thickness * share)
                case _:
                    thickness = shared(share, first.thickness, second.thickness)
                    brought = math("DIVIDE", second.thickness * share, thickness, clamp=True)
                    return Layer(
                        substance=second.substance.over(first.substance, brought),
                        thickness=thickness,
                        hiding=shared(brought, first.hiding, second.hiding),
                        clear=shared(brought, first.clear, second.clear),
                    )

        nearer = share > 0.5
        identities = frozenset({"site", "stock", "element", "center", "within", "half_extent", "part", "lot", "object", "lay", "along", "upward", "turn"})
        held = {name: shared(nearer if name in identities else share, value, getattr(other, name)) for name in self.__struct_fields__ if isinstance(value := getattr(self, name), Expr)}
        first, second, third = starmap(merged, zip(self.layers, other.layers, strict=True))
        return msgspec.structs.replace(self, **held, body=other.body.over(self.body, share), layers=(first, second, third))


_BARE = SurfaceState()

# --- [PROCESS]


class Process(msgspec.Struct, frozen=True, kw_only=True):
    """One process, its fields the controls of its node.

    Called with a surface it places the process's node group, and returns the surface it leaves.
    Any control takes a value or an expression, and in the shader editor any link. A length in a node is
    in units of the scene, as Blender shows it, and `formed` reads it in meters. A saved material finds
    the next release of a process by the names of its module and class.
    """

    seed: Annotated[Input[float], msgspec.Meta(description="Draw of everything the process leaves to chance")] = 0.0

    @abstractmethod
    def formed(self, held: SurfaceState, seed: Expr, /) -> SurfaceState:
        """Forms the surface it is given, drawing whatever it leaves to chance by a seed that joins its own to the object's."""

    def __call__(self, surface: Expr | None = None, /) -> Expr:
        """Places the process after the ones that formed a surface."""
        return process_group(type(self))(surface, **{name: getattr(self, name) for name in self.__struct_fields__})


class _DefaultGroup(Protocol):
    """A named group that can be placed with all controls at their defaults."""

    @property
    def body(self) -> Body[[]]: ...

    def __call__(self, /) -> Expr: ...


type Step = Process | _DefaultGroup


class _ProcessGroup(Protocol):
    """A process applied to a surface with the controls of its record."""

    def __call__(self, surface: Expr | None, /, **controls: object) -> Expr: ...


class _Body:
    """Process class as the function its node group is built from."""

    def __init__(self, kind: type[Process], /) -> None:
        hints = get_type_hints(kind, include_extras=True)
        names = (*(name for name in kind.__struct_fields__ if name != "seed"), "seed")
        self.plain = kind()
        self.__name__ = item_key(kind)
        self.__module__ = kind.__module__
        self.__annotations__ = {"surface": Formed, **{name: hints[name] for name in names}}
        self.__signature__ = Signature((Parameter("surface", Parameter.POSITIONAL_ONLY, default=None), *(Parameter(name, Parameter.KEYWORD_ONLY, default=getattr(self.plain, name)) for name in names)))

    def __call__(self, surface: Expr | None, /, **controls: object) -> Mapping[str, Input]:
        held, stated = SurfaceState.entered(surface), msgspec.structs.replace(self.plain, **controls)
        process = in_meters(stated, stated.meters_per_unit if isinstance(stated, Stock) else held.meters_per_unit)
        return process.formed(held, held.object + process.seed).bundle


def picked[R: msgspec.Struct](kind: type[Enum], choice: Enum | Expr, custom: R, /) -> R:
    """Record a named case holds, one menu selecting every control of it, a case that holds none taking the custom one."""
    rows = {case: tuple(inputs(custom if case.value is None else case.value).values()) for case in kind}
    return replace_controls(custom, dict(zip(inputs(custom), menu_switches(choice, rows), strict=True)))


def summary(documented: object, /) -> str:
    """First paragraph a process or a node says of itself, on one line."""
    return " ".join(cleandoc(documented.__doc__ or "").split("\n\n")[0].split()).removesuffix(".")


@cache
def process_group(kind: type[Process], /) -> _ProcessGroup:
    """Node group of a process, its controls sockets and its records panels."""
    return node_group(bpy.types.ShaderNodeTree, members={"description": summary(kind), "color_tag": "SHADER", "default_group_node_width": 220})(_Body(kind))


# --- [STOCK]


class Coordinates(Enum):
    """What places in meters are read from."""

    OBJECT = "Each side of the object, X and Y running along its walls and Z up"
    PLAN = "The object seen from above, X along and Y up the picture"
    UV = "The active UV map, over an extent in meters"
    POSITION = "The place linked to Position, in meters"


class Stock(Process, frozen=True, kw_only=True):
    """Places a substance on an object in real meters, for other processes to work on."""

    coordinates: Annotated[Coordinates | Expr, msgspec.Meta(description="Where places on the surface come from")] = Coordinates.OBJECT
    position: Annotated[Place, msgspec.Meta(description="Place on the surface, read where Coordinates is Position")] = (0.0, 0.0, 0.0)
    extent: Annotated[Length, msgspec.Meta(description="Width and height the UV square covers, read where Coordinates is UV")] = 1.0
    origin: Annotated[Place, msgspec.Meta(description="Place of the cut in the quarry, the log or the batch")] = (0.0, 0.0, 0.0)
    up: Annotated[Direction, msgspec.Meta(description="Direction against gravity in the world")] = (0.0, 0.0, 1.0)
    color: Color = (0.5, 0.48, 0.45, 1.0)
    solid: Solid = Solid()
    relief: Annotated[Offset, msgspec.Meta(description="Height of a measured or painted face")] = 0.0
    age: Annotated[Years, msgspec.Meta(description="Time since the face was made. Weather acts for the lesser of its own years and this")] = 100.0
    vary: Annotated[Share, msgspec.Meta(description="1 gives every object of the scene its own draw, 0 forms equal objects alike")] = 1.0
    step: Annotated[Length, msgspec.Meta(description="Distance between the vertices of a mesh that takes relief, 0 to keep all of it in the shading")] = 0.0
    pixel: Annotated[Angle, msgspec.Meta(description="Angle a pixel spans from the camera, which fades detail too fine to see. 0 keeps all of it")] = 0.0
    meters_per_unit: Annotated[Amount, msgspec.Meta(description="Meters in one unit of the scene")] = 1.0

    @override
    def formed(self, _held: SurfaceState, _seed: Expr, /) -> SurfaceState:
        """Starts a surface, whatever came before it."""
        vectors, coordinate = bpy.types.NodeSocketVector, Expr.of(bpy.types.ShaderNodeTexCoord, socket="Object", socket_type=bpy.types.NodeSocketVector)
        normal = Expr.of(bpy.types.ShaderNodeNewGeometry, socket="True Normal", socket_type=vectors)
        upward = vector_math("NORMALIZE", self.up)
        axes = ((1.0, 0.0, 0.0), (0.0, 1.0, 0.0), (0.0, 0.0, 1.0))
        lengthwise, crosswise, risen = (shading_vector(axis, vector_type="VECTOR", to="WORLD") for axis in axes)
        scale = combine_xyz(vector_math("LENGTH", lengthwise), vector_math("LENGTH", crosswise), vector_math("LENGTH", risen))

        def along_axes(direction: Expr, /) -> Expr:
            return shading_vector(direction, vector_type="VECTOR", to="OBJECT") * scale

        solid = coordinate * scale * self.meters_per_unit
        out, pull, climb = along_axes(normal), along_axes(upward * -1.0), vector_math("DOT_PRODUCT", normal, upward)
        faced = abs(out)
        across = faced["X"] > faced["Y"]
        level = faced["Z"] > 2.0**-0.5
        wall = combine_xyz(solid["X"] + solid["Y"], solid["Z"], mix(across, solid["Y"], solid["X"]))
        chart, tangent = uv_frame("")
        spread = vector_math("NORMALIZE", tangent)
        rise = vector_math("CROSS_PRODUCT", normal, spread)
        flat = combine_xyz(pull["X"], pull["Y"])
        place, falling, rightward, climbing = menu_switches(
            self.coordinates,
            {
                Coordinates.OBJECT: (
                    mix(level, wall, solid),
                    mix(level, combine_xyz(mix(across, pull["X"], pull["Y"]), pull["Z"]), flat),
                    mix(level, mix(across, lengthwise, crosswise), lengthwise),
                    mix(level, risen, crosswise),
                ),
                Coordinates.PLAN: (solid, flat, lengthwise, crosswise),
                Coordinates.UV: (chart * self.extent, combine_xyz(*(-vector_math("DOT_PRODUCT", upward, axis) for axis in (spread, rise))), spread, rise),
                Coordinates.POSITION: (vector_math("ADD", self.position, (0.0, 0.0, 0.0)), flat, lengthwise, crosswise),
            },
        )
        distance = Expr.of(bpy.types.ShaderNodeCameraData, socket="View Distance")
        random = Expr.of(bpy.types.ShaderNodeObjectInfo, socket="Random")
        stock = SurfaceState(
            site=place,
            stock=place + self.origin,
            facing=falling + combine_xyz(z=climb),
            along=vector_math("NORMALIZE", rightward),
            upward=vector_math("NORMALIZE", climbing),
            within=place,
            object=random * self.vary * 512.0,
            age=number(self.age),
            step=number(self.step),
            footprint=distance * self.meters_per_unit * self.pixel,
            meters_per_unit=number(self.meters_per_unit),
        )
        return stock.made(self.color, self.solid).raised(number(self.relief))


# --- [OPERATIONS] -----------------------------------------------------------------------


@node_group(bpy.types.ShaderNodeTree)
def _bare() -> dict[str, Input]:
    """Plain mineral in the object's own meters, where a process is given no surface."""
    return Stock().formed(SurfaceState(), number(0.0)).bundle


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Coating", "Coordinates", "Crust", "Formed", "Layer", "Process", "Solid", "Step", "Stock", "Substance", "SurfaceState", "number", "picked"]

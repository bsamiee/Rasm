"""The surface a material's processes pass along, and what each process is."""

from abc import abstractmethod
from collections.abc import Mapping
from enum import Enum
from functools import cache, reduce
from inspect import cleandoc, Parameter, Signature
from itertools import starmap
from math import pi, tau
from typing import Annotated, get_type_hints, override, Self

import bpy
import msgspec

from rasm.materials.forming.fields import profile, resolved
from rasm.materials.surfaces.inputs import Color, Ior
from rasm.materials.surfaces.normals import shading_vector, uv_frame
from rasm.nodes.expressions.bundles import combine_bundle, separate_bundle
from rasm.nodes.expressions.choices import menus
from rasm.nodes.expressions.terms import Expr, math, mixed, positive, rgba, Scalar, Term, vector, xyz
from rasm.nodes.expressions.textures import WhiteNoise
from rasm.nodes.graphs.groups import Group, grouped
from rasm.nodes.interfaces.menus import MenuItem
from rasm.nodes.interfaces.records import bound, controls, item_key

# --- [TYPES] ----------------------------------------------------------------------------

type Amount = Annotated[Scalar, msgspec.Meta(ge=0.0)]
type Angle = Annotated[Scalar, msgspec.Meta(ge=-pi, le=pi, extra={"unit": "rad"})]
type Length = Annotated[Scalar, msgspec.Meta(ge=0.0, extra={"unit": "m"})]
type Offset = Annotated[Scalar, msgspec.Meta(extra={"unit": "m"})]
type Place = Annotated[Term, bpy.types.NodeSocketVectorTranslation]
type Direction = Annotated[Term, bpy.types.NodeSocketVectorDirection]
type Share = Annotated[Scalar, msgspec.Meta(ge=0.0, le=1.0)]
type Temperature = Annotated[Scalar, msgspec.Meta(ge=0.0, extra={"unit": "K"})]
type Years = Annotated[Scalar, msgspec.Meta(ge=0.0, extra={"unit": "a"})]
type Formed = Annotated[
    Expr | None, bpy.types.NodeSocketBundle, msgspec.Meta(description="Surface the processes before this one formed. Left open, the process works on bare stock in the object's own meters")
]
type _Tint = Annotated[Expr, bpy.types.NodeSocketColor]
type _Vector = Annotated[Expr, bpy.types.NodeSocketVector]


# --- [SURFACE]


def number(value: Scalar, /) -> Expr:
    """States a number as an expression."""
    return math("ADD", value, 0.0)


def colored(value: Term, /) -> Expr:
    """States a color as an expression."""
    return mixed(0.0, value, value, socket_type=bpy.types.NodeSocketColor)


class Substance(msgspec.Struct, frozen=True, kw_only=True):
    """What a body or a layer is made of, dry."""

    color: _Tint
    roughness: Expr
    ior: Expr = number(1.5)
    metalness: Expr = number(0.0)
    edge_tint: _Tint = rgba(1.0, 1.0, 1.0)

    @classmethod
    def of(cls, color: Term, roughness: Scalar, /, *, ior: Scalar = 1.5) -> Self:
        """States a mineral, paste or film by its color and roughness."""
        return cls(color=colored(color), roughness=number(roughness), ior=number(ior))

    def toned(self, factor: Expr, /) -> Self:
        """The same substance in a lighter or darker tone."""
        return msgspec.structs.replace(self, color=self.color * factor)

    def over(self, lower: "Substance", share: Expr, /) -> "Substance":
        """This substance over a share of another."""
        slopes = mixed(share, lower.roughness**4.0, self.roughness**4.0)
        return Substance(
            color=mixed(share, lower.color, self.color),
            roughness=slopes**0.25,
            ior=mixed(share, lower.ior, self.ior),
            metalness=mixed(share, lower.metalness, self.metalness),
            edge_tint=mixed(share, lower.edge_tint, self.edge_tint),
        )


class Layer(msgspec.Struct, frozen=True, kw_only=True):
    """Skin, film or crust on a body.

    `hiding` is the thickness in meters that hides two thirds of what lies beneath an opaque layer,
    and the depth over which light takes the color of a clear one.
    """

    substance: Substance
    thickness: Expr
    hiding: Expr = number(0.0001)
    clear: Expr = number(0.0)

    @property
    def opacity(self) -> Expr:
        """Share of what lies beneath that the layer hides."""
        return (1.0 - self.clear) * (1.0 - math("EXPONENT", -self.thickness / self.hiding))

    @property
    def transmittance(self) -> Expr:
        """Color light keeps on its way through a clear layer and back."""
        depth, color = self.thickness / self.hiding, self.substance.color
        kept = rgba(color["Red"] ** depth, color["Green"] ** depth, color["Blue"] ** depth)
        return mixed(self.clear, (1.0, 1.0, 1.0, 1.0), kept)

    def over(self, lower: Substance, /) -> Substance:
        """What shows of a substance beneath the layer."""
        shown = self.substance.over(lower, self.opacity)
        return msgspec.structs.replace(shown, color=shown.color * self.transmittance)


_NOTHING = Layer(substance=Substance(color=rgba(1.0, 1.0, 1.0), roughness=number(0.8)), thickness=number(0.0))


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

    site: _Vector = xyz()
    stock: _Vector = xyz()
    facing: _Vector = xyz(0.0, -1.0, 0.0)
    along: _Vector = xyz(1.0, 0.0, 0.0)
    upward: _Vector = xyz(0.0, 0.0, 1.0)
    element: _Vector = xyz()
    center: _Vector = xyz()
    within: _Vector = xyz()
    half_extent: _Vector = xyz(1000.0, 1000.0, 1000.0)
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

    body: Substance = Substance(color=rgba(0.5, 0.48, 0.45), roughness=number(0.8))
    layers: tuple[Layer, Layer, Layer] = (_NOTHING, _NOTHING, _NOTHING)
    scattering: Expr = number(0.0)
    free_path: _Vector = xyz()
    refractive_index: _Vector = xyz()
    extinction: _Vector = xyz()
    lay: _Vector = xyz(1.0, 0.0, 0.0)
    anisotropy: Expr = number(0.0)
    thin_film_thickness: Expr = number(0.0)
    thin_film_ior: Expr = number(1.4)

    hardness: Expr = number(0.5)
    heat: Expr = number(0.0)
    age: Expr = number(100.0)
    pores: Expr = number(0.0)
    pore_depth: Expr = number(0.01)
    moisture: Expr = number(0.0)
    water: Expr = number(0.0)
    deposit: Expr = number(0.0)

    step: Expr = number(0.0)
    footprint: Expr = number(0.0)
    meters_per_unit: Expr = number(1.0)

    # --- [LINKS]

    @classmethod
    def entered(cls, surface: Term, /) -> Self:
        """Reads the surface a link carries, bare stock standing in for each property the link lacks."""
        kind = bpy.types.NodeSocketBundle
        held = Expr(kind=bpy.types.NodeJoinBundle, inputs=(("Bundle", surface), ("Bundle", _bare())), socket="Bundle", socket_type=kind)
        return separate_bundle(held, cls())

    @property
    def bundle(self) -> dict[str, Term]:
        """One link that carries the whole surface."""
        return {"surface": combine_bundle(self)}

    # --- [PIECES]

    @property
    def inward(self) -> Expr:
        """Distances from the piece's straight sides, along it and up it."""
        return self.half_extent - abs(self.within)

    def draw(self, seed: Scalar, stream: float, /) -> Expr:
        """Three uniform numbers of the piece, apart for every stream and object."""
        return WhiteNoise(noise_dimensions="4D").node(self.element, self.object + seed + stream, socket="Color", socket_type=bpy.types.NodeSocketColor)

    @property
    def hollow(self) -> Expr:
        """Depth below the face the piece was given."""
        return self.plane - self.coat_height

    # --- [SUBSTANCE]

    def replaced(self, body: Substance, /, *, hardness: Scalar, pores: Scalar = 0.0, pore_depth: Scalar | None = None) -> Self:
        """Makes the body of another substance, and keeps its place, its pieces and its relief."""
        return msgspec.structs.replace(
            self,
            body=body,
            layers=(_NOTHING, _NOTHING, _NOTHING),
            hardness=number(hardness),
            pores=number(pores),
            pore_depth=self.pore_depth if pore_depth is None else number(pore_depth),
            scattering=number(0.0),
            refractive_index=xyz(),
            extinction=xyz(),
            anisotropy=number(0.0),
            thin_film_thickness=number(0.0),
        )

    def toned(self, factor: Expr, /) -> Self:
        """The same surface in a lighter or darker tone, through every layer."""
        first, second, third = (msgspec.structs.replace(layer, substance=layer.substance.toned(factor)) for layer in self.layers)
        return msgspec.structs.replace(self, body=self.body.toned(factor), layers=(first, second, third))

    @property
    def bare(self) -> Expr:
        """Share of the body no layer hides."""
        return reduce(lambda share, layer: share * (1.0 - layer.opacity), self.layers, number(1.0))

    # --- [RELIEF]

    def raised(self, rise: Expr, pitch: Scalar | None = None, /, *, deviation: Scalar = 0.0) -> Self:
        """Moves the body and what lies on it, a pitch leaving relief finer than the mesh to the normal and finer than a pixel to the highlight."""
        if pitch is None:
            seen, meshed, hidden = rise, rise, number(0.0)
        else:
            kept = resolved(self.footprint, pitch)
            seen, meshed = rise * kept, rise * kept * resolved(self.step * 2.0, pitch)
            hidden = (1.0 - kept * kept) * math("DIVIDE", math("MULTIPLY", deviation, tau), pitch) ** 2.0
        return msgspec.structs.replace(self, height=self.height + seen, coat_height=self.coat_height + seen, carried=self.carried + meshed, slope_variance=self.slope_variance + hidden)

    def coated(self, layer: Layer, /) -> Self:
        """Adds a film or skin that keeps the relief beneath it, the deepest of three earlier layers joining the body."""
        deepest, *upper = self.layers
        lower, middle = upper
        return msgspec.structs.replace(self, body=deepest.over(self.body), layers=(lower, middle, layer))

    def laid(self, layer: Layer, pitch: Scalar | None = None, /, *, deviation: Scalar = 0.0) -> Self:
        """Adds a layer that raises the surface by its thickness."""
        return self.coated(layer).raised(layer.thickness, pitch, deviation=deviation)

    def glazed(self, layer: Layer, /) -> Self:
        """Adds a clear layer, under which the body keeps its own height."""
        held = self.coated(layer)
        return msgspec.structs.replace(held, coat_height=held.coat_height + layer.thickness, carried=held.carried + layer.thickness)

    def carved(self, depth: Expr, pitch: Scalar | None = None, /, *, deviation: Scalar = 0.0) -> Self:
        """Removes depth from the outside in, through as many layers as it reaches, so whatever lies beneath shows and the face it opens is new."""

        def peeled(held: tuple[Expr, tuple[Layer, ...]], layer: Layer, /) -> tuple[Expr, tuple[Layer, ...]]:
            left, kept = held
            return positive(left - layer.thickness), (msgspec.structs.replace(layer, thickness=positive(layer.thickness - left)), *kept)

        loss = positive(depth)
        opened, kept = reduce(peeled, reversed(self.layers), (loss, ()))
        lower, middle, upper = kept
        cut = self.raised(loss * -1.0, pitch, deviation=deviation)
        fresh = profile(opened, (0.0, 0.00002))
        kept_share = 1.0 - fresh
        return msgspec.structs.replace(
            cut,
            height=math("MINIMUM", self.height, cut.coat_height),
            layers=(lower, middle, upper),
            age=self.age * kept_share,
            deposit=self.deposit * kept_share,
            thin_film_thickness=self.thin_film_thickness * kept_share,
        )

    def pressed(self, lift: Expr, pitch: Scalar, /, *, deviation: Scalar = 0.0) -> Self:
        """Cuts into the face where the lift is below 0, and raises it with what lies on it elsewhere."""
        return self.carved(positive(lift * -1.0), pitch).raised(positive(lift), pitch, deviation=deviation)

    def worn(self, depth: Expr, /) -> Self:
        """Rubs or washes films off without a mark in the relief."""
        held = self.carved(depth)
        return msgspec.structs.replace(held, height=self.height, coat_height=self.coat_height, carried=self.carried)

    def polished(self, share: Expr, /) -> Self:
        """Takes a share of the roughness off every layer and the relief too fine to see."""

        def smoothed(substance: Substance, /) -> Substance:
            return msgspec.structs.replace(substance, roughness=substance.roughness * (1.0 - share))

        first, second, third = (msgspec.structs.replace(layer, substance=smoothed(layer.substance)) for layer in self.layers)
        return msgspec.structs.replace(self, body=smoothed(self.body), layers=(first, second, third), slope_variance=self.slope_variance * (1.0 - share) ** 2.0)

    @property
    def visible(self) -> Substance:
        """Dry substance that shows through every layer."""
        return reduce(lambda lower, layer: layer.over(lower), self.layers, self.body)

    def joined(self, other: Self, share: Expr, /) -> Self:
        """Another surface over a share of the area, each point keeping the piece and place of the surface that covers it."""

        def shared(factor: Expr, first: Expr, second: Expr, /) -> Expr:
            return first if first is second else mixed(factor, first, second)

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


# --- [PROCESS]


class Process(msgspec.Struct, frozen=True, kw_only=True):
    """One process, its fields the controls of its node.

    Called with a surface it places the process's node group, and returns the surface it leaves.
    Any control takes a value or an expression, and in the shader editor any link.
    """

    seed: Annotated[Scalar, msgspec.Meta(description="Draw of everything the process leaves to chance")] = 0.0

    @abstractmethod
    def formed(self, held: SurfaceState, /) -> SurfaceState:
        """Forms the surface it is given."""

    def __call__(self, surface: Expr | None = None, /) -> Expr:
        """Places the process after the ones that formed a surface."""
        return process_group(type(self))(surface, **{name: getattr(self, name) for name in self.__struct_fields__})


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

    def __call__(self, surface: Expr | None, /, **controls: object) -> Mapping[str, Term]:
        return msgspec.structs.replace(self.plain, **controls).formed(SurfaceState.entered(surface)).bundle


def chosen[C: Enum](choice: C | Expr, cases: Mapping[C, tuple[Term, ...]], /) -> tuple[Expr, ...]:
    """Values of a named case, one menu selecting every one of them, so a shader runs the chosen case alone."""
    return menus(choice if isinstance(choice, Expr) else MenuItem.of(choice), {MenuItem.of(case): row for case, row in cases.items()})


def picked[R: msgspec.Struct](kind: type[Enum], choice: Enum | Expr, custom: R, /) -> R:
    """Record a named case holds, one menu selecting every control of it, a case that holds none taking the custom one."""
    rows = {case: tuple(part.value for _, part in controls(custom if case.value is None else case.value)) for case in kind}
    return bound(custom, dict(zip((key for key, _ in controls(custom)), chosen(choice, rows), strict=True)))


def summary(documented: object, /) -> str:
    """First paragraph a process or a node says of itself, on one line."""
    return " ".join(cleandoc(documented.__doc__ or "").split("\n\n")[0].split()).removesuffix(".")


@cache
def process_group(kind: type[Process], /) -> Group[...]:
    """Node group of a process, its controls sockets and its records panels."""
    return grouped(kind=bpy.types.ShaderNodeTree, members={"description": summary(kind), "color_tag": "SHADER", "default_group_node_width": 220})(_Body(kind))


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
    roughness: Share = 0.8
    ior: Ior = 1.5
    relief: Annotated[Offset, msgspec.Meta(description="Height of a measured or painted face")] = 0.0
    hardness: Annotated[Share, msgspec.Meta(description="Resistance to wear, Mohs over 10")] = 0.5
    pores: Annotated[Share, msgspec.Meta(description="Open share, which water darkens")] = 0.0
    pore_depth: Annotated[Length, msgspec.Meta(description="Depth of the open pores")] = 0.01
    age: Annotated[Years, msgspec.Meta(description="Time since the face was made. Weather acts for the lesser of its own years and this")] = 100.0
    vary: Annotated[Share, msgspec.Meta(description="1 gives every object of the scene its own draw, 0 forms equal objects alike")] = 1.0
    step: Annotated[Length, msgspec.Meta(description="Distance between the vertices of a mesh that takes relief, 0 to keep all of it in the shading")] = 0.0
    pixel: Annotated[Angle, msgspec.Meta(description="Angle a pixel spans from the camera, which fades detail too fine to see. 0 keeps all of it")] = 0.0
    meters_per_unit: Annotated[Amount, msgspec.Meta(description="Meters in one unit of the scene")] = 1.0

    @override
    def formed(self, _held: SurfaceState, /) -> SurfaceState:
        """Starts a surface, whatever came before it."""
        vectors, coordinate = bpy.types.NodeSocketVector, Expr.of(bpy.types.ShaderNodeTexCoord, socket="Object", socket_type=bpy.types.NodeSocketVector)
        normal = Expr.of(bpy.types.ShaderNodeNewGeometry, socket="True Normal", socket_type=vectors)
        upward = vector("NORMALIZE", self.up)
        axes = ((1.0, 0.0, 0.0), (0.0, 1.0, 0.0), (0.0, 0.0, 1.0))
        lengthwise, crosswise, risen = (shading_vector(axis, vector_type="VECTOR", to="WORLD") for axis in axes)
        scale = xyz(vector("LENGTH", lengthwise), vector("LENGTH", crosswise), vector("LENGTH", risen))

        def along_axes(direction: Expr, /) -> Expr:
            return shading_vector(direction, vector_type="VECTOR", to="OBJECT") * scale

        solid = coordinate * scale * self.meters_per_unit
        out, pull, climb = along_axes(normal), along_axes(upward * -1.0), vector("DOT_PRODUCT", normal, upward)
        faced = abs(out)
        across = faced["X"] > faced["Y"]
        level = faced["Z"] > 2.0**-0.5
        wall = xyz(solid["X"] + solid["Y"], solid["Z"], mixed(across, solid["Y"], solid["X"]))
        chart, tangent = uv_frame("")
        spread = vector("NORMALIZE", tangent)
        rise = vector("CROSS_PRODUCT", normal, spread)
        flat = xyz(pull["X"], pull["Y"])
        place, falling, rightward, climbing = chosen(
            self.coordinates,
            {
                Coordinates.OBJECT: (
                    mixed(level, wall, solid),
                    mixed(level, xyz(mixed(across, pull["X"], pull["Y"]), pull["Z"]), flat),
                    mixed(level, mixed(across, lengthwise, crosswise), lengthwise),
                    mixed(level, risen, crosswise),
                ),
                Coordinates.PLAN: (solid, flat, lengthwise, crosswise),
                Coordinates.UV: (chart * self.extent, xyz(*(-vector("DOT_PRODUCT", upward, axis) for axis in (spread, rise))), spread, rise),
                Coordinates.POSITION: (vector("ADD", self.position, (0.0, 0.0, 0.0)), flat, lengthwise, crosswise),
            },
        )
        distance = Expr.of(bpy.types.ShaderNodeCameraData, socket="View Distance")
        random = Expr.of(bpy.types.ShaderNodeObjectInfo, socket="Random")
        stock = SurfaceState(
            site=place,
            stock=place + self.origin,
            facing=falling + xyz(z=climb),
            along=vector("NORMALIZE", rightward),
            upward=vector("NORMALIZE", climbing),
            within=place,
            object=random * self.vary * 512.0,
            body=Substance.of(self.color, self.roughness, ior=self.ior),
            hardness=number(self.hardness),
            pores=number(self.pores),
            pore_depth=number(self.pore_depth),
            age=number(self.age),
            step=number(self.step),
            footprint=distance * self.meters_per_unit * self.pixel,
            meters_per_unit=number(self.meters_per_unit),
        )
        return stock.raised(number(self.relief))


# --- [OPERATIONS] -----------------------------------------------------------------------


@grouped(kind=bpy.types.ShaderNodeTree)
def _bare() -> dict[str, Term]:
    """Plain mineral in the object's own meters, where a process is given no surface."""
    return Stock().formed(SurfaceState()).bundle


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "Amount",
    "Angle",
    "Coordinates",
    "Direction",
    "Formed",
    "Layer",
    "Length",
    "Offset",
    "Place",
    "Process",
    "Share",
    "Stock",
    "Substance",
    "SurfaceState",
    "Temperature",
    "Years",
    "chosen",
    "number",
    "picked",
]

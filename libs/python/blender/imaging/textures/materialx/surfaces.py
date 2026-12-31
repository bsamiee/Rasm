"""State an OpenPBR surface over a tile or a mesh chart as a MaterialX document."""

from collections.abc import Mapping
from functools import cache
from types import MappingProxyType
from typing import Final

from MaterialX.PyMaterialXCore import createDocument, DISPLACEMENT_SHADER_TYPE_STRING, Document, MATERIAL_TYPE_STRING, Node, SURFACE_MATERIAL_NODE_STRING, SURFACE_SHADER_TYPE_STRING
import msgspec

from rasm.textures.errors import MaterialXError
from rasm.textures.materialx.documents import data_library, length_units
from rasm.textures.materialx.networks import Feed, Network, Operand, Stated

# --- [VALUES] ---------------------------------------------------------------------------

OPENPBR: Final = "open_pbr_surface"

OPENPBR_LENGTHS: Final[Mapping[str, str]] = MappingProxyType({"transmission_depth": "centimeter", "subsurface_radius": "centimeter", "thin_film_thickness": "micron"})
"""Unit OpenPBR reads each length in where a document states none."""

# --- [TYPES] ----------------------------------------------------------------------------


class Texture(msgspec.Struct, frozen=True):
    """An image file with its number of channels, holding sRGB color or numbers."""

    path: str
    channels: int
    color: bool = False

    @property
    def kind(self) -> str:
        """MaterialX type the channels read as, a color of fewer than three as one of three, which alone is decoded."""
        return f"color{max(self.channels, 3)}" if self.color else "float" if self.channels == 1 else f"vector{self.channels}"


class SurfaceLane(msgspec.Struct, frozen=True):
    """One channel of an image, with the values its black and its white stand for."""

    texture: Texture
    index: int = 0
    low: float = 0.0
    high: float = 1.0


class Direction(msgspec.Struct, frozen=True):
    """A direction in the tangent frame that images hold in part.

    - `parts`: Its components to the right, up and outward, `None` for one no image holds. The outward one follows from both others
    - `slopes`: Rise to the right and down in place of the first two, `None` where `parts` tells it
    """

    parts: tuple[SurfaceLane | None, SurfaceLane | None, SurfaceLane | None]
    slopes: tuple[float | SurfaceLane | None, float | SurfaceLane | None]


# --- [OPERATIONS] -----------------------------------------------------------------------


def surface_document(
    name: str,
    terms: Mapping[str, tuple[float | SurfaceLane, ...] | Direction],
    /,
    *,
    uv_map: str | None = None,
    size: tuple[float, float] | None = None,
    height: float | SurfaceLane | None = None,
    visibility: float | SurfaceLane | None = None,
) -> Document:
    """Builds a document that shades one material with OpenPBR, its lengths given in meters.

    Args:
        name: Name of the material.
        terms: Components of OpenPBR inputs by input name, colors in linear Rec.709, normals and tangents as vectors in the tangent frame, whole or as a `Direction`.
        uv_map: Chart the images were baked on, `None` for images that repeat with the first one.
        size: Meters one repeat covers across and down, where they are known.
        height: Relief of the outer surface in meters.
        visibility: Share of the sky the surface sees, available at the occlusion output.

    Returns:
        Document stating its color space, its units and where its images lie.

    Raises:
        MaterialXError: A term is no OpenPBR input, or has another number of components.
    """
    document = createDocument()
    document.setDataLibrary(data_library())
    document.setColorSpace("lin_rec709")
    network = Network(document)
    material = network.placed(SURFACE_MATERIAL_NODE_STRING, name, "material", MATERIAL_TYPE_STRING)
    ports = {port.getName(): port for port in network.definition(OPENPBR, SURFACE_SHADER_TYPE_STRING).getActiveInputs()}
    if unknown := terms.keys() - ports:
        raise MaterialXError(OPENPBR, "holds no input", tuple(sorted(unknown)))

    @cache
    def placement() -> tuple[str, Mapping[str, Operand]]:
        """Says where the images lie: on a chart, by the size of a repeat, or wherever they are drawn."""
        match uv_map, size:
            case None, None:
                return "image", {}
            case None, (across, down):
                return "tiledimage", dict.fromkeys(("realworldimagesize", "realworldtilesize"), Stated((across, down), unit="meter"))
            case _:
                chart = network.node("geompropvalue", "vector2", "chart", geomprop=uv_map or "")
                return "image", {"texcoord": chart, "uaddressmode": "clamp", "vaddressmode": "clamp"}

    @cache
    def image(texture: Texture, /) -> Node:
        category, placed = placement()
        return network.node(category, texture.kind, texture.path.rpartition(".")[0], file=Stated(texture.path, space="srgb_texture" if texture.color else "raw"), **placed)

    @cache
    def channel(lane: float | SurfaceLane, /) -> Node | float:
        if not isinstance(lane, SurfaceLane):
            return lane
        source = image(lane.texture)
        held = source if lane.texture.kind == "float" else network.node("extract", "float", f"{source.getName()}_{lane.index}", **{"in": source}, index=lane.index)
        return held if (lane.low, lane.high) == (0.0, 1.0) else network.node("remap", "float", f"{held.getName()}_value", **{"in": held}, outlow=lane.low, outhigh=lane.high)

    def joined(components: tuple[float | SurfaceLane, ...], kind: str, label: str, /) -> Feed:
        """Reads a whole image as it is, and joins components that lie apart."""
        match components:
            case (single,):
                return channel(single)
            case (SurfaceLane(texture=texture), *_) if components == tuple(SurfaceLane(texture, index) for index in range(len(components))):
                source = image(texture)
                return source if texture.kind == kind else network.node("convert", kind, label, **{"in": source})
            case _ if len(values := tuple(component for component in components if not isinstance(component, SurfaceLane))) == len(components):
                return values
            case _:
                return network.node(f"combine{len(components)}", kind, label, **{f"in{index}": channel(component) for index, component in enumerate(components, 1)})

    def directed(term: str, held: Direction, /) -> Node:
        """Builds a direction out of its parts, as a map encodes it."""

        def part(category: str, label: str, /, **inputs: Operand) -> Node:
            return network.node(category, "float", f"{term}_{label}", **inputs)

        right, up, outward = (None if component is None else channel(component) for component in held.parts)
        if outward is None and right is not None and up is not None:
            flat = network.node("combine2", "vector2", f"{term}_sideways", in1=right, in2=up)
            left = part("subtract", "left", in1=1.0, in2=part("dotproduct", "square", in1=flat, in2=flat))
            outward = part("sqrt", "outward", **{"in": part("max", "clipped", in1=left, in2=0.0)})
        away = 1.0 if None not in held.slopes or outward is None else part("max", "away", in1=outward, in2=0.05)

        def side(label: str, sign: float, rise: float | SurfaceLane | None, told: Node | float | None, /) -> Node | float | None:
            return told if rise is None else part("multiply", label, in1=channel(_scaled(rise, sign, 0.0)), in2=away)

        rises = {"in1": side("right", -1.0, held.slopes[0], right), "in2": side("up", 1.0, held.slopes[1], up), "in3": away}
        unit = network.node("normalize", "vector3", f"{term}_unit", **{"in": network.node("combine3", "vector3", f"{term}_parts", **rises)})
        return network.node("remap", "vector3", f"{term}_encoded", **{"in": unit}, inlow=-1.0)

    def operand(term: str, components: tuple[float | SurfaceLane, ...] | Direction, /) -> Operand:
        """States a length in the unit OpenPBR reads, and a direction as a map encodes it."""
        port, unit = ports[term], OPENPBR_LENGTHS.get(term, "meter")
        kind, encoded = port.getType(), port.hasDefaultGeomPropString()
        gain, offset = (0.5, 0.5) if encoded else (1.0 / length_units()[unit], 0.0)
        held = (
            directed(term, components)
            if isinstance(components, Direction)
            else joined(tuple(_scaled(component, gain, offset) for component in components), kind, f"{term}_encoded" if encoded else term)
        )
        return network.node("normalmap", kind, term, **{"in": held}) if encoded else Stated(held, unit=OPENPBR_LENGTHS.get(term, ""))

    def surface(label: str, /, **fixed: bool) -> Node:
        return network.node(OPENPBR, SURFACE_SHADER_TYPE_STRING, label, **{term: operand(term, components) for term, components in terms.items() if term not in fixed}, **fixed)

    match terms.get("geometry_thin_walled"):
        case (SurfaceLane() as wall,):
            sheet, solid = surface("sheet", geometry_thin_walled=True), surface("solid", geometry_thin_walled=False)
            shader = network.node("mix", SURFACE_SHADER_TYPE_STRING, "wall", fg=sheet, bg=solid, mix=channel(wall))
        case (float() | int() as wall,):
            shader = surface("surface", geometry_thin_walled=wall > 0.5)
        case _:
            shader = surface("surface")
    material.setConnectedNode(SURFACE_SHADER_TYPE_STRING, shader)
    if height is not None:
        material.setConnectedNode(DISPLACEMENT_SHADER_TYPE_STRING, network.node("displacement", DISPLACEMENT_SHADER_TYPE_STRING, "relief", displacement=Stated(channel(height), unit="meter")))
    if visibility is not None:
        seen = channel(visibility)
        document.addOutput(document.createValidChildName("occlusion"), "float").setConnectedNode(seen if isinstance(seen, Node) else network.node("constant", "float", "visibility", value=seen))
    return document


def _scaled(component: float | SurfaceLane, gain: float, offset: float, /) -> float | SurfaceLane:
    match component:
        case SurfaceLane():
            return msgspec.structs.replace(component, low=component.low * gain + offset, high=component.high * gain + offset)
        case value:
            return value * gain + offset


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["OPENPBR", "OPENPBR_LENGTHS", "Direction", "SurfaceLane", "Texture", "surface_document"]

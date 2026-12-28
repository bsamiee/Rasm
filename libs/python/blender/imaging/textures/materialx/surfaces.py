"""State an OpenPBR surface over a tile or a mesh chart as a MaterialX document."""

from collections.abc import Mapping
from functools import cache
from types import MappingProxyType
from typing import Final

from MaterialX.PyMaterialXCore import createDocument, DISPLACEMENT_SHADER_TYPE_STRING, Document, Input, Node, SURFACE_SHADER_TYPE_STRING
import msgspec

from rasm.textures.errors import MaterialXError
from rasm.textures.materialx.documents import data_library, length_units
from rasm.textures.materialx.graph import component_count
from rasm.textures.materialx.networks import connect, Network, node_definition, Operand, stated_input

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
        """MaterialX type the channels read as."""
        return "float" if self.channels == 1 else f"{'color' if self.color else 'vector'}{self.channels}"


class SurfaceLane(msgspec.Struct, frozen=True):
    """One channel of an image, with the values its black and its white stand for."""

    texture: Texture
    index: int = 0
    low: float = 0.0
    high: float = 1.0


class Tile(msgspec.Struct, frozen=True):
    """A set repeating with the first UV chart, with the meters one tile covers across and down where they are known."""

    size: tuple[float, float] | None = None


class Chart(msgspec.Struct, frozen=True):
    """A bake lying once in the named UV chart of its object."""

    name: str


# --- [OPERATIONS] -----------------------------------------------------------------------


def surface_document(name: str, terms: Mapping[str, tuple[float | SurfaceLane, ...]], placement: Tile | Chart, /, *, height: float | SurfaceLane | None = None) -> Document:
    """Builds a document that shades one material with OpenPBR, its lengths given in meters.

    Args:
        name: Name of the material.
        terms: Components of OpenPBR inputs by input name, colors in linear Rec.709, normals and tangents as vectors in the tangent frame.
        placement: Repeat of the images, or the chart they were baked on.
        height: Relief of the outer surface.

    Returns:
        Document stating its color space, its units and where its images lie.

    Raises:
        MaterialXError: A term is no OpenPBR input, or has another number of components.
    """
    document = createDocument()
    document.setDataLibrary(data_library())
    document.setColorSpace("lin_rec709")
    material = document.addMaterialNode(document.createValidChildName(name))
    network = Network(document)
    definition = node_definition(document, OPENPBR, SURFACE_SHADER_TYPE_STRING, {})

    @cache
    def coordinates() -> Node:
        return network.node("geompropvalue", "vector2", "chart", geomprop=placement.name if isinstance(placement, Chart) else "")

    @cache
    def image(texture: Texture, /) -> Node:
        name, file = texture.path.rpartition(".")[0], {"file": texture.path}
        match placement:
            case Tile(size=None):
                node = network.node("image", texture.kind, name, **file)
            case Tile(size=(across, down)):
                node = network.node("tiledimage", texture.kind, name, **file, realworldimagesize=(across, down), realworldtilesize=(across, down))
                for key in ("realworldimagesize", "realworldtilesize"):
                    _measured(stated_input(node, key), "meter")
            case Chart():
                node = network.node("image", texture.kind, name, **file, texcoord=coordinates(), uaddressmode="clamp", vaddressmode="clamp")
        stated_input(node, "file").setColorSpace("srgb_texture" if texture.color else "raw")
        return node

    @cache
    def channel(lane: SurfaceLane, /) -> Node:
        source = image(lane.texture)
        held = source if lane.texture.channels == 1 else network.node("extract", "float", f"{source.getName()}_{lane.index}", **{"in": source}, index=lane.index)
        return held if (lane.low, lane.high) == (0.0, 1.0) else network.node("remap", "float", f"{held.getName()}_value", **{"in": held}, outlow=lane.low, outhigh=lane.high)

    def operand(components: tuple[float | SurfaceLane, ...], kind: str, term: str, /) -> Operand:
        """Reads whole images as they are, and joins components that lie apart."""
        if component_count(kind) != len(components):
            raise MaterialXError(term, kind, "component count", len(components))
        values = tuple(component for component in components if not isinstance(component, SurfaceLane))
        if len(values) == len(components):
            return values if len(values) > 1 else values[0]
        match components:
            case (SurfaceLane() as lane,):
                return channel(lane)
            case (SurfaceLane(texture=texture), *_) if components == tuple(SurfaceLane(texture, index) for index in range(len(components))):
                source = image(texture)
                return source if texture.kind == kind else network.node("convert", kind, term, **{"in": source})
            case _:
                parts = {f"in{index}": channel(component) if isinstance(component, SurfaceLane) else component for index, component in enumerate(components, 1)}
                return network.node(f"combine{len(components)}", kind, term, **parts)

    def bound(owner: Node, port: Input, components: tuple[float | SurfaceLane, ...], /) -> None:
        term, kind = port.getName(), port.getType()
        unit = OPENPBR_LENGTHS.get(term)
        match unit, port.getDefaultGeomPropString():
            case str(), _:
                _measured(connect(owner, port, operand(tuple(_scaled(component, 1.0 / length_units()[unit]) for component in components), kind, term)), unit)
            case _, "Nworld" | "Tworld":
                encoded = operand(tuple(_scaled(component, 0.5, 0.5) for component in components), kind, f"{term}_encoded")
                connect(owner, port, network.node("normalmap", kind, term, **{"in": encoded}))
            case _:
                connect(owner, port, operand(components, kind, term))

    def surface(label: str, /, **fixed: bool) -> Node:
        node = network.node(OPENPBR, SURFACE_SHADER_TYPE_STRING, label, **fixed)
        for port in definition.getActiveInputs():
            if (components := terms.get(port.getName())) is not None and port.getName() not in fixed:
                bound(node, port, components)
        return node

    if unknown := terms.keys() - {port.getName() for port in definition.getActiveInputs()}:
        raise MaterialXError(OPENPBR, "holds no input", tuple(sorted(unknown)))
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
        relief = network.node("displacement", DISPLACEMENT_SHADER_TYPE_STRING, "relief", displacement=channel(height) if isinstance(height, SurfaceLane) else height)
        _measured(stated_input(relief, "displacement"), "meter")
        material.setConnectedNode(DISPLACEMENT_SHADER_TYPE_STRING, relief)
    return document


def _scaled(component: float | SurfaceLane, gain: float, offset: float = 0.0, /) -> float | SurfaceLane:
    match component:
        case SurfaceLane():
            return msgspec.structs.replace(component, low=component.low * gain + offset, high=component.high * gain + offset)
        case value:
            return value * gain + offset


def _measured(port: Input, unit: str, /) -> None:
    port.setUnitType("distance")
    port.setUnit(unit)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["OPENPBR", "OPENPBR_LENGTHS", "Chart", "SurfaceLane", "Texture", "Tile", "surface_document"]

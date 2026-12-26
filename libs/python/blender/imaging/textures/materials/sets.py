"""Texture sets of baked materials, packed as other programs read them."""

from collections.abc import Mapping
from functools import cache, cached_property
from pathlib import Path
from typing import Self

from expression import Error, Ok
from MaterialX.PyMaterialXCore import (
    Color3,
    createDocument,
    DISPLACEMENT_SHADER_TYPE_STRING,
    FILENAME_TYPE_STRING,
    Node,
    STRING_TYPE_STRING,
    SURFACE_SHADER_TYPE_STRING,
    TypedValue_boolean,
    TypedValue_color3,
    TypedValue_float,
    TypedValue_integer,
    TypedValue_vector3,
    Value,
    Vector3,
)
from MaterialX.PyMaterialXFormat import writeToXmlString
import msgspec
import numpy
import OpenImageIO
import PyOpenColorIO

from rasm.rasters.color.processors import space_processor
from rasm.rasters.files.buffers import Depth
from rasm.rasters.files.formats import Storage
from rasm.rasters.files.images import ImageFile
from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.stores import committed
from rasm.textures.errors import MaterialXError
from rasm.textures.materials.listing import Plane
from rasm.textures.materials.maps import MaterialMaps
from rasm.textures.materialx.documents import materialx_library
from rasm.textures.materialx.graph import component_count

# --- [TYPES] ----------------------------------------------------------------------------


class Lane(msgspec.Struct, frozen=True):
    """One lane of a property by its exchange name, `inverted` where a file holds it from its other end."""

    name: str
    index: int
    inverted: bool

    @classmethod
    def of(cls, address: str, /) -> Self:
        """Reads an address such as `-geometry_normal.1`."""
        name, _, index = address.removeprefix("-").partition(".")
        return cls(name, int(index or 0), address.startswith("-"))


class PackedFile(msgspec.Struct, frozen=True, kw_only=True, forbid_unknown_fields=True, dict=True):
    """One texture with its ordered channel addresses, encoding and stored precision."""

    suffix: str
    channels: tuple[str, ...]
    color: bool = False
    depth: str = Depth.UINT8.name

    @cached_property
    def lanes(self) -> tuple[Lane, ...]:
        """Lane of each channel."""
        return tuple(map(Lane.of, self.channels))

    def filename(self, stem: str, /) -> str:
        """Names the texture relative to its MaterialX document."""
        return f"{stem}_{self.suffix}.png"

    def limits(self, maps: MaterialMaps, position: int, /) -> tuple[float, float]:
        """Values encoded at black and white, measured per lane for unbounded properties."""
        lane = self.lanes[position]
        channel = maps.listing.channels[lane.name]
        match channel.name, lane.index:
            case ("normal" | "coat_normal"), _:
                return -1.0, 1.0
            case ("scattering" | "subsurface_radius"), 3:
                return -1.0, 1.0
            case "scattering", _:
                return 0.0, 1.0
            case "direction", 0:
                return 0.0, 1.0
            case ("color" | "conductor"), 3:
                return 0.0, 1.0
            case _ if self.color and position < 3:
                return 0.0, 1.0
            case _:
                least, most = channel.least, channel.most
                if least is not None and most is not None and max(abs(least), abs(most)) < numpy.finfo(numpy.float32).max:
                    return least, most
                values = maps[lane.name][..., lane.index]
                return float(values.min()), float(values.max())


    def packed(self, maps: MaterialMaps, /, *, luminance: float | None = None) -> tuple[Plane, dict[str, str]]:
        """Linear pixels and decoding ranges before the file's color transform and quantization."""
        ranges = tuple(self.limits(maps, position) for position in range(len(self.lanes)))
        shared = {
            name for name in {lane.name for lane in self.lanes}
            if len({bounds for lane, bounds in zip(self.lanes, ranges, strict=True) if lane.name == name}) == 1
        }
        spans = {
            f"material:{lane.name}" if lane.name in shared else f"material:{lane.name}.{lane.index}": msgspec.json.encode(bounds).decode()
            for lane, bounds in zip(self.lanes, ranges, strict=True)
        }

        def encoded(lane: Lane, bounds: tuple[float, float], /) -> Plane:
            plane = maps[lane.name]
            values = plane[..., lane.index]
            if luminance is not None and lane.name == "emission_color" and lane.index < 3:
                values = values * (plane[..., 3] / (luminance or 1.0))
            least, most = bounds
            normalized = numpy.clip((values - least) / ((most - least) or 1.0), 0.0, 1.0)
            return numpy.broadcast_to(1.0 - normalized if lane.inverted else normalized, maps.extent)

        return numpy.stack(tuple(map(encoded, self.lanes, ranges)), axis=-1, dtype=numpy.float32), spans


class TextureProfile(msgspec.Struct, frozen=True, dict=True):
    """A reusable channel layout for baking, packing and shading a set of textures."""

    files: tuple[PackedFile, ...]

    @cached_property
    def properties(self) -> tuple[str, ...]:
        """Baked properties needed by this layout, in first-use order."""
        return tuple(dict.fromkeys(lane.name for file in self.files for lane in file.lanes))

    def written(self, maps: MaterialMaps, folder: Path, stem: str, /, *, periodic: bool = True, uv_map: str = "") -> Outcome[tuple[Path, ...]]:
        """Writes the profile's PNGs with decoding metadata, then the MaterialX document that shades with them."""
        missing = tuple(name for name in self.properties if maps.sampled(name) is None)
        if missing:
            return Error(Fault.of(Reason.ABSENT, stem, missing, member="baked properties"))
        config = PyOpenColorIO.Config.CreateFromBuiltinConfig("cg-config-latest")
        luminance = self._luminance(maps)
        metadata = maps.attributes()
        if luminance is not None:
            metadata[f"material:{maps.listing.channels['emission_color'].inputs[1]}"] = str(luminance)

        def written(file: PackedFile, /) -> Outcome[Path]:
            pixels, spans = file.packed(maps, luminance=luminance)
            rows, columns, lanes = pixels.shape
            header = OpenImageIO.ImageSpec(columns, rows, lanes, OpenImageIO.FLOAT)
            image = ImageFile(pixels=pixels, colorspace="lin_rec709" if file.color else PyOpenColorIO.ROLE_DATA, header=header)
            shown = space_processor(config, "lin_rec709", "srgb_tx").map(lambda cpu: image.transformed(cpu, "srgb_tx", straight=True)) if file.color else Ok(image)
            path = folder / file.filename(stem)
            return shown.bind(lambda held: held.written(path, Storage(depth=Depth[file.depth]), metadata | spans, config, straight=True))

        try:
            text = self.document(maps, stem, periodic=periodic, uv_map=uv_map)
        except MaterialXError as error:
            return Error(Fault.of(Reason.INVALID, stem, error))
        return accumulated(map(written, self.files)).bind(lambda paths: committed(folder / f"{stem}.mtlx", text.encode()).map(lambda path: (*paths, path)))

    def _luminance(self, maps: MaterialMaps, /) -> float | None:
        """Peak luminance carried by a color texture when the layout omits its fourth lane."""
        color = any(lane.name == "emission_color" and lane.index < 3 for file in self.files if file.color for lane in file.lanes[:3])
        separate = any(lane.name == "emission_color" and lane.index == 3 for file in self.files for lane in file.lanes)
        return float(maps["emission_color"][..., 3].max()) if color and not separate else None

    # --- [MATERIALX]

    def document(self, maps: MaterialMaps, stem: str, /, *, periodic: bool = True, uv_map: str = "") -> str:
        """Builds an OpenPBR document with uniform values, explicit coordinates and metric displacement."""
        graph = createDocument()
        library = materialx_library()
        graph.setDataLibrary(library)
        graph.setColorSpace("lin_rec709")
        definition = next(node for node in library.getMatchingNodeDefs("open_pbr_surface") if node.getDefaultVersion())
        surface = graph.addNodeInstance(definition, "surface")
        coordinates = graph.addNode("geompropvalue", "surface_uv", "vector2") if uv_map else None
        if coordinates is not None:
            coordinates.addInput("geomprop", STRING_TYPE_STRING).setValueString(uv_map)
        address = "periodic" if periodic else "clamp"
        places = {(lane.name, lane.index): (file, position, lane.inverted) for file in self.files for position, lane in enumerate(file.lanes)}
        for source, destination in (("color", "geometry_opacity"), ("conductor", "base_metalness")):
            if (source, 3) in places:
                places.setdefault((destination, 0), places[source, 3])

        luminance = self._luminance(maps)
        radius = maps.sampled("subsurface_radius_scale")
        reach = float(radius[..., :3].max()) if radius is not None else 0.0

        def literal(node: Node, port: str, value: Value, /) -> None:
            node.addInput(port, value.getTypeString()).setValueString(value.getValueString())

        @cache
        def texture(file: PackedFile, /) -> Node:
            count = len(file.channels)
            kind = TypedValue_float.TYPE if count == 1 else f"{'color' if file.color else 'vector'}{count}"
            image = graph.addNode("image", graph.createValidChildName(file.suffix), kind)
            source = image.addInput("file", FILENAME_TYPE_STRING)
            source.setValueString(file.filename(stem))
            source.setColorSpace("srgb_texture" if file.color else "raw")
            image.addInput("uaddressmode", STRING_TYPE_STRING).setValueString(address)
            image.addInput("vaddressmode", STRING_TYPE_STRING).setValueString(address)
            if coordinates is not None:
                image.setConnectedNode("texcoord", coordinates)
            return image

        @cache
        def bounds(file: PackedFile, position: int, /) -> tuple[float, float]:
            lane = file.lanes[position]
            channel = maps.listing.channels[lane.name]
            if channel.name in {"normal", "coat_normal"}:
                return 0.0, 1.0
            low, high = file.limits(maps, position)
            return (low / reach, high / reach) if channel.name == "subsurface_radius" and lane.index < 3 and reach else (low, high)

        def scalar(name: str, index: int, /) -> Node:
            file, position, inverted = places[name, index]
            source = texture(file)
            if len(file.channels) > 1:
                lane = graph.addNode("extract", graph.createValidChildName(f"{file.suffix}_{position}"), TypedValue_float.TYPE)
                lane.setConnectedNode("in", source)
                literal(lane, "index", TypedValue_integer.createValue(position))
                source = lane
            low, high = bounds(file, position)
            if not inverted and (low, high) == (0.0, 1.0):
                return source
            decoded = graph.addNode("remap", graph.createValidChildName(f"{source.getName()}_value"), TypedValue_float.TYPE)
            decoded.setConnectedNode("in", source)
            literal(decoded, "outlow", TypedValue_float.createValue(high if inverted else low))
            literal(decoded, "outhigh", TypedValue_float.createValue(low if inverted else high))
            return decoded

        def supplied(name: str, offset: int, kind: str, /) -> Node:
            width = component_count(kind)
            if width == 1:
                return scalar(name, offset)
            file = places[name, offset][0]
            if all(places[name, offset + index] == (file, index, False) and bounds(file, index) == (0.0, 1.0) for index in range(width)):
                source = texture(file)
                if source.getType() == kind:
                    return source
                value = graph.addNode("convert", graph.createValidChildName(name), kind)
                value.setConnectedNode("in", source)
                return value
            value = graph.addNode(f"combine{width}", graph.createValidChildName(name), kind)
            for index in range(width):
                value.setConnectedNode(f"in{index + 1}", scalar(name, offset + index))
            return value

        ports = {port.getName(): port.getType() for port in definition.getActiveInputs()}
        projections = {"base_color": "color", "specular_roughness": "resolved_roughness", "coat_roughness": "coat_resolved_roughness"}
        projected = {name: derived for name, derived in projections.items() if (derived, 0) in places}
        thin: Node | None = None
        for channel in maps.listing.properties:
            name = projected.get(channel.exchange, channel.exchange)
            terms = channel.inputs[:1] if name != channel.exchange else channel.inputs
            for index, term in enumerate(terms):
                kind = ports[term]
                offset, width = 3 * index, component_count(kind)
                connected = all((name, offset + lane) in places for lane in range(width))
                plane = maps.sampled(name)
                if term == "geometry_thin_walled" and connected and plane is not None and plane.shape[:2] != (1, 1):
                    thin = scalar(name, offset)
                elif term == "emission_luminance" and luminance is not None:
                    literal(surface, term, TypedValue_float.createValue(luminance))
                elif channel.name in {"normal", "coat_normal"} and (connected or plane is not None and plane.shape[:2] == (1, 1)):
                    normal = graph.addNode("normalmap", graph.createValidChildName(f"{name}_frame"), kind)
                    if connected:
                        normal.setConnectedNode("in", supplied(name, offset, kind))
                    else:
                        literal(normal, "in", TypedValue_vector3.createValue(Vector3(*((maps[name][0, 0, :3] + 1.0) * 0.5).tolist())))
                    surface.setConnectedNode(term, normal)
                elif connected and kind != TypedValue_boolean.TYPE:
                    surface.setConnectedNode(term, supplied(name, offset, kind))
                elif plane is not None and plane.shape[:2] == (1, 1):
                    values = plane[0, 0, offset : offset + width]
                    match kind:
                        case TypedValue_boolean.TYPE:
                            literal(surface, term, TypedValue_boolean.createValue(bool(values.item() > 0.5)))
                        case TypedValue_float.TYPE:
                            literal(surface, term, TypedValue_float.createValue(values.item()))
                        case TypedValue_color3.TYPE:
                            color = values / reach if term == "subsurface_radius_scale" and reach else values
                            literal(surface, term, TypedValue_color3.createValue(Color3(*color.tolist())))
                        case TypedValue_vector3.TYPE:
                            literal(surface, term, TypedValue_vector3.createValue(Vector3(*values.tolist())))
                        case _:
                            raise MaterialXError(term, "unsupported uniform input type", kind)
        if surface.getInput("subsurface_radius_scale") is not None:
            literal(surface, "subsurface_radius", TypedValue_float.createValue(reach))
        for name, unit in (("transmission_depth", "meter"), ("subsurface_radius", "meter"), ("thin_film_thickness", "micron")):
            if (distance := surface.getInput(name)) is not None:
                distance.setUnitType("distance")
                distance.setUnit(unit)
        if thin is not None:
            sheet = graph.addNodeInstance(definition, graph.createValidChildName("sheet"))
            sheet.copyContentFrom(surface)
            literal(surface, "geometry_thin_walled", TypedValue_boolean.createValue(False))
            literal(sheet, "geometry_thin_walled", TypedValue_boolean.createValue(True))
            mixed = graph.addNode("mix", graph.createValidChildName("wall"), SURFACE_SHADER_TYPE_STRING)
            mixed.setConnectedNode("fg", sheet)
            mixed.setConnectedNode("bg", surface)
            mixed.setConnectedNode("mix", thin)
            surface = mixed
        material = graph.addMaterialNode(graph.createValidChildName(f"material_{stem}"), surface)
        if (source := next((name for name in ("coat_height", "height") if (name, 0) in places), None)) is not None:
            relief = graph.addNode("displacement", "relief", DISPLACEMENT_SHADER_TYPE_STRING)
            height = relief.addInput("displacement", TypedValue_float.TYPE)
            height.setUnitType("distance")
            height.setUnit("meter")
            height.setConnectedNode(scalar(source, 0))
            material.setConnectedNode(DISPLACEMENT_SHADER_TYPE_STRING, relief)
        return writeToXmlString(graph)


# --- [OPERATIONS] -----------------------------------------------------------------------


@cache
def profiles() -> Mapping[str, TextureProfile]:
    """Reads the named texture layouts distributed with the library."""
    layouts = msgspec.json.decode(Path(__file__).with_name("profiles.json").read_bytes(), type=dict[str, tuple[PackedFile, ...]])
    return {name: TextureProfile(files) for name, files in layouts.items()}


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Lane", "PackedFile", "TextureProfile", "profiles"]

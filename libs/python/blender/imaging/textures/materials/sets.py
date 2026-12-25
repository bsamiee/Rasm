"""Texture sets of baked materials, packed as other programs read them."""

from collections.abc import Iterable, Mapping
from functools import cache
from html import escape
from itertools import chain
from pathlib import Path
import re
from textwrap import indent
from typing import Final, Self

from expression import Ok
import msgspec
import numpy
from numpy.typing import NDArray
import OpenImageIO
import PyOpenColorIO

from rasm.rasters.color.processors import space_processor
from rasm.rasters.files.formats import Depth, Storage
from rasm.rasters.files.images import ImageFile
from rasm.records.faults import accumulated, Outcome
from rasm.records.stores import committed
from rasm.textures.materials.listing import found
from rasm.textures.materials.maps import MaterialMaps

# --- [VALUES] ---------------------------------------------------------------------------

_TERMS: Final[Mapping[str, str]] = {"color": "base_color", "resolved_roughness": "specular_roughness"}
_BOOLEAN: Final[Mapping[str, str]] = {"geometry_thin_walled": "boolean"}
_KINDS: Final[Mapping[tuple[bool, int], str]] = {(color, lanes): "float" if lanes == 1 else f"{'color' if color else 'vector'}{lanes}" for color in (True, False) for lanes in (1, 3, 4)}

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


class _Node(msgspec.Struct, frozen=True):
    """One node of a MaterialX document with the element that states it."""

    name: str
    kind: str
    text: str


class PackedFile(msgspec.Struct, frozen=True, kw_only=True, forbid_unknown_fields=True):
    """One file of a set: per channel the exchange name of a property with its lane, a leading minus taking the value from its other end."""

    suffix: str
    channels: tuple[str, ...]
    color: bool = False
    depth: str = Depth.UINT8.name

    @property
    def lanes(self) -> tuple[Lane, ...]:
        """Lane of each channel."""
        return tuple(map(Lane.of, self.channels))

    def packed(self, maps: MaterialMaps, /) -> NDArray[numpy.float32]:
        """Stacks the channels as shares of their limits, colors as they are and an unlimited one over the span it takes."""

        def share(lane: Lane, /) -> NDArray[numpy.float32]:
            least, most = (0.0, 1.0) if self.color else limits(maps, lane.name)
            held = numpy.clip((maps[lane.name][..., lane.index] - least) / ((most - least) or 1.0), 0.0, 1.0)
            return 1.0 - held if lane.inverted else held

        return numpy.dstack(numpy.broadcast_arrays(*map(share, self.lanes))).astype(numpy.float32)


# --- [OPERATIONS] -----------------------------------------------------------------------


@cache
def profiles() -> Mapping[str, tuple[PackedFile, ...]]:
    """Reads the files each program expects, by its name."""
    return msgspec.json.decode(Path(__file__).with_name("profiles.json").read_bytes(), type=dict[str, tuple[PackedFile, ...]])


def properties(profile: str, /) -> tuple[str, ...]:
    """Names the properties a profile reads, for the `channels` of a bake."""
    return tuple(dict.fromkeys(lane.name for file in found(profiles(), profile, "profiles") for lane in file.lanes))


def limits(maps: MaterialMaps, name: str, /) -> tuple[float, float]:
    """Returns what black and white of a property stand for: its listed limits, or the least and most it takes where it has none, as a height in meters."""
    channel, open_end = maps.listing.channels[name], float(numpy.finfo(numpy.float32).max)
    match channel.least, channel.most:
        case float() | int() as least, float() | int() as most if max(abs(least), abs(most)) < open_end:
            return least, most
        case _:
            return float(maps[name].min()), float(maps[name].max())


def exported(maps: MaterialMaps, folder: Path, stem: str, profile: str, /) -> Outcome[tuple[Path, ...]]:
    """Writes the files of a profile, colors in sRGB and data as stored, each header stating what black and white of its properties stand for, and a MaterialX document that shades with them.

    Returns:
        Written paths in the order of the profile, the document last, or every fault of the writers.
    """
    config = PyOpenColorIO.Config.CreateFromBuiltinConfig("cg-config-latest")

    def written(file: PackedFile, /) -> Outcome[Path]:
        pixels = file.packed(maps)
        rows, columns, lanes = pixels.shape
        header = OpenImageIO.ImageSpec(columns, rows, lanes, OpenImageIO.FLOAT)
        spans = {} if file.color else {f"material:{name}": msgspec.json.encode(limits(maps, name)).decode() for name in dict.fromkeys(lane.name for lane in file.lanes)}
        image = ImageFile(pixels=pixels, colorspace="lin_rec709" if file.color else PyOpenColorIO.ROLE_DATA, header=header)
        shown = space_processor(config, "lin_rec709", "srgb_tx").map(lambda cpu: image.transformed(cpu, "srgb_tx", straight=True)) if file.color else Ok(image)
        path = folder / f"{stem}_{file.suffix}.png"
        return shown.bind(lambda held: held.written(path, Storage(depth=Depth[file.depth]), spans, config, straight=True))

    files = found(profiles(), profile, "profiles")
    return accumulated((*map(written, files), committed(folder / f"{stem}.mtlx", document(maps, stem, files).encode())))


def document(maps: MaterialMaps, stem: str, files: tuple[PackedFile, ...], /) -> str:
    """States a set as a MaterialX document: OpenPBR over the files, the uniform properties of the maps as values, and height in meters as displacement."""
    places = {(lane.name, lane.index): (file, position, lane.inverted) for file in files for position, lane in enumerate(file.lanes)}
    terms = frozenset(term for channel in maps.listing.channels.values() for term in channel.inputs)

    def scalar(name: str, index: int, /) -> tuple[_Node, ...]:
        file, position, inverted = places[name, index]
        picture = f"{stem}_{file.suffix}.png"
        whole = (_node("image", file.suffix, _KINDS[file.color, len(file.lanes)], file=("filename", picture, "srgb_texture") if file.color else ("filename", picture)),)
        lane = whole if len(file.lanes) == 1 else (*whole, _node("extract", f"{file.suffix}_{position}", "float", **{"in": whole[0], "index": ("integer", str(position))}))
        return (*lane, _node("invert", f"{lane[-1].name}_inverted", "float", **{"in": lane[-1]})) if inverted else lane

    def vector(name: str, kind: str, /) -> tuple[_Node, ...]:
        lanes = tuple(scalar(name, index) for index in range(3))
        return (*chain.from_iterable(lanes), _node("combine3", name, kind, **{f"in{index}": lane[-1] for index, lane in enumerate(lanes, 1)}))

    def supplied(name: str, /) -> tuple[_Node, ...]:
        channel = maps.listing.channels[name]
        if channel.lanes == 1:
            return scalar(name, 0)
        lanes = vector(name, "color3" if channel.color else "vector3")
        return lanes if channel.color else (*lanes, _node("normalmap", f"{name}_frame", "vector3", **{"in": lanes[-1]}))

    held = {_TERMS.get(name, name): name for name, _ in places}
    connected = {term: supplied(name) for term, name in held.items() if term in terms}
    stated = {
        term: (_BOOLEAN.get(term, "float"), str(values.item() > 0.5).lower() if term in _BOOLEAN else repr(values.item())) if values.size == 1 else ("color3", ", ".join(map(repr, values.tolist())))
        for name, plane in maps.values.items()
        if plane.shape[:2] == (1, 1) and (channel := maps.listing.channels[name]).inputs
        for term, values in zip(channel.inputs, (plane[0, 0, :3], plane[0, 0, 3:]), strict=False)
        if term not in connected and term.removesuffix("weight") + "color" not in connected and (values.size == 1 or channel.color)
    }
    glow = {"emission_luminance": ("float", repr(float(maps["emission_color"][..., 3].max())))} if "emission_color" in connected else {}
    surface = _node("open_pbr_surface", "surface", "surfaceshader", **{**stated, **glow, **{term: nodes[-1] for term, nodes in connected.items()}})
    least, most = limits(maps, "height")
    raised = (
        (*scalar("height", 0), _node("remap", "height_m", "float", **{"in": scalar("height", 0)[-1], "outlow": ("float", repr(least)), "outhigh": ("float", repr(most))}))
        if ("height", 0) in places
        else ()
    )
    relief = (*raised, _node("displacement", "relief", "displacementshader", displacement=raised[-1])) if raised else ()
    material = _node("surfacematerial", re.sub(r"\W", "_", stem), "material", surfaceshader=surface, **({"displacementshader": relief[-1]} if relief else {}))
    nodes = dict.fromkeys((*chain.from_iterable(connected.values()), surface, *relief, material))
    return f'<?xml version="1.0"?>\n{_element("materialx", {"version": "1.39", "colorspace": "lin_rec709"}, (node.text for node in nodes))}\n'


def _node(category: str, name: str, kind: str, /, **inputs: _Node | tuple[str, str] | tuple[str, str, str]) -> _Node:
    """Builds a node whose inputs read another node, or hold a type, a value and, for a file, its color space."""

    def stated(source: _Node | tuple[str, str] | tuple[str, str, str], /) -> Mapping[str, str]:
        match source:
            case _Node():
                return {"type": source.kind, "nodename": source.name}
            case _:
                return dict(zip(("type", "value", "colorspace"), source, strict=False))

    return _Node(name, kind, _element(category, {"name": name, "type": kind}, (_element("input", {"name": port, **stated(source)}) for port, source in inputs.items())))


def _element(tag: str, attributes: Mapping[str, str], children: Iterable[str] = (), /) -> str:
    head, body = " ".join((tag, *(f'{name}="{escape(value)}"' for name, value in attributes.items()))), "\n".join(children)
    return f"<{head}>\n{indent(body, '  ')}\n</{tag}>" if body else f"<{head} />"


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Lane", "PackedFile", "document", "exported", "limits", "profiles", "properties"]

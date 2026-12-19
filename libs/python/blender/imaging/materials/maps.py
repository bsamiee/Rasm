"""Unlit physical fields from a common footprint."""

from collections.abc import Mapping
from pathlib import Path
from types import MappingProxyType
from typing import Final, Self

from expression import Error, Ok
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.records.faults import accumulated, Fault, Outcome, Reason

from ..files.formats import Storage
from ..files.multilayer import Layer, Multilayer, Pass, PassRole

type Plane = NDArray[numpy.float32]

_BASE: Final = Pass(layer="BaseColor", channels=("R", "G", "B", "opacity"), role=PassRole.COLOR)
_PROPERTIES, _DIRECTION, _FEATURES, _COATING = (Pass(layer=name, channels=tuple("XYZW"), role=PassRole.DATA) for name in ("Properties", "Direction", "Features", "Coating"))


class MaterialMaps(msgspec.Struct, frozen=True, eq=False):
    """Registered top-first float planes, each with four channels.

    Base contains straight linear Rec.709 RGB and optical opacity. Properties
    stores height in meters, roughness, metalness and chart coverage. Direction
    stores the axial cosine and sine moments, signed anisotropy and fuzz.
    Features retains the four marks of the originating material. Coating stores
    coat weight, roughness, absolute height in meters and substrate dielectric F0.
    """

    base: Plane
    properties: Plane
    direction: Plane
    features: Plane
    coating: Plane | None = None

    @classmethod
    def read(cls, path: Path, /) -> Outcome[Self]:
        """Reads named EXR layers or separate named parts on a shared display window."""

        def decoded(file: Multilayer) -> Outcome[Self]:
            def label(layer: Layer) -> str:
                return layer.name or file.parts[layer.part].get_string_attribute("oiio:subimagename")

            layers = tuple((label(layer), layer) for layer in file.layers)
            names = {name for name, _ in layers}
            base = _BASE.layer if _BASE.layer in names else ""

            def plane(field: Pass, /) -> Outcome[tuple[tuple[int, str], ...]]:
                key = base if field is _BASE else field.layer
                matches = tuple(layer for name, layer in layers if name == key)
                if len(matches) != 1:
                    return Error(Fault.of(Reason.UNMET, path, tuple(layer.part for layer in matches), member=f"one {field.layer} layer"))
                (layer,) = matches
                return Ok(tuple((layer.part, layer.qualified(name)) for name in field.channels))

            required = (_BASE, _PROPERTIES, _DIRECTION, _FEATURES)
            fields = (*required, _COATING) if _COATING.layer in names else required
            return accumulated(map(plane, fields)).bind(file.display_planes).map(lambda planes: cls(*planes))

        return Multilayer.read(path).bind(decoded)

    def written(self, path: Path, /, *, metadata: Mapping[str, str] = MappingProxyType({})) -> Outcome[Path]:
        """Publishes a lossless multipart EXR, with no alpha association or display transform."""
        values = {field: data for field, data in zip((_BASE, _PROPERTIES, _DIRECTION, _FEATURES, _COATING), msgspec.structs.astuple(self), strict=True) if data is not None}
        height, width, _ = self.base.shape
        return Multilayer.written(path, tuple((field,) for field in values), Storage(), (width, height), metadata, lambda field: Ok(values[field]))

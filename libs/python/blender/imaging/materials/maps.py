"""Unlit physical fields from a common footprint."""

from collections.abc import Mapping
from itertools import groupby
import math
from pathlib import Path
from types import MappingProxyType
from typing import Final, Self

from expression import Error, Ok
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray
from scipy.ndimage import distance_transform_edt

from rasm.imaging.files.formats import Storage
from rasm.imaging.files.multilayer import Layer, Multilayer, Pass, PassRole
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason

# --- [TYPES] ----------------------------------------------------------------------------

type Plane = NDArray[numpy.float32]

_BASE: Final = Pass(layer="BaseColor", channels=("R", "G", "B", "opacity"), role=PassRole.COLOR)

# --- [MODELS] ---------------------------------------------------------------------------


class MaterialMaps(msgspec.Struct, frozen=True, eq=False, rename="pascal"):
    """Registered top-first float planes, each with four channels.

    Base holds straight linear Rec.709 RGB and opacity. Properties holds height in meters,
    roughness, metalness and chart coverage. Direction holds axial cosine and sine moments,
    signed anisotropy and fuzz. Features includes optical film thickness in micrometers.
    Coating holds optical weight, roughness, mean top height in meters and substrate F0.
    Clear coat scales that height independently of local coverage. Coat transmission
    holds linear Rec.709 round-trip tint and thickness in meters over the coated area.
    """

    base: Plane = msgspec.field(name=_BASE.layer)
    properties: Plane
    direction: Plane
    features: Plane
    coating: Plane | None = None
    coat_transmission: Plane | None = None
    clear_coat: float = msgspec.field(name="material:clear_coat", default=1.0)

    @property
    def planes(self) -> dict[str, Plane]:
        """Present image planes by shader binding name."""
        return {name: value for name, value in msgspec.structs.asdict(self).items() if isinstance(value, numpy.ndarray)}

    @classmethod
    def read(cls, path: Path, /) -> Outcome[Self]:
        """Reads named EXR layers or separate named parts on a shared display window."""

        def decoded(file: Multilayer) -> Outcome[Self]:
            def label(layer: Layer) -> str:
                spec = file.parts[layer.part]
                return layer.name or spec.get_string_attribute("oiio:subimagename") or spec.get_string_attribute("name")

            layers = {name: tuple(group) for name, group in groupby(sorted(file.layers, key=label), label)}

            def plane(field: Pass, /) -> Outcome[tuple[tuple[int, str], ...]]:
                match layers.get(field.layer, layers.get("", ()) if field.role is PassRole.COLOR else ()):
                    case (layer,):
                        return Ok(tuple((layer.part, layer.qualified(name)) for name in field.channels))
                    case matches:
                        return Error(Fault.of(Reason.UNMET, path, tuple(layer.part for layer in matches), member=f"one {field.layer} layer"))

            fields = {info.name: field for info, field in _PASSES if info.required or field.layer in layers}
            amount = file.parts[0].get_string_attribute(_COAT.encode_name, str(_COAT.default))
            return combined(
                lambda weight, planes: cls(clear_coat=weight, **dict(zip(fields, planes, strict=True))),
                catch(float, exception=ValueError)(amount).map_error(lambda error: Fault.of(Reason.INVALID, path, error, member=_COAT.encode_name)),
                accumulated(map(plane, fields.values())).bind(file.display_planes),
            )

        return Multilayer.read(path).bind(decoded)

    def extended(self, texels: float = math.inf, /) -> Self:
        """Fills uncovered texels within a distance from their nearest covered texel, retaining chart coverage."""
        covered = self.properties[..., 3] > 0.0
        match texels:
            case _ if texels <= 0 or covered.all() or not covered.any():
                return self
            case math.inf:
                rows, columns = distance_transform_edt(~covered, return_distances=False, return_indices=True)
            case _:
                distance, nearest = distance_transform_edt(~covered, return_indices=True)
                within = distance <= texels
                rows, columns = (numpy.where(within, index, axis) for index, axis in zip(nearest, numpy.indices(covered.shape, dtype=nearest.dtype, sparse=True), strict=True))
        filled = msgspec.structs.replace(self, **{name: plane[rows, columns] for name, plane in self.planes.items()})
        filled.properties[..., 3] = self.properties[..., 3]
        return filled

    def written(self, path: Path, /, *, metadata: Mapping[str, str] = MappingProxyType({})) -> Outcome[Path]:
        """Publishes a lossless multipart EXR, with no alpha association or display transform."""
        planes = self.planes
        values = {field: planes[info.name] for info, field in _PASSES if info.name in planes}
        height, width, _ = self.base.shape
        return Multilayer.written(path, tuple((field,) for field in values), Storage(), (width, height), {**metadata, _COAT.encode_name: str(self.clear_coat)}, lambda field: Ok(values[field]))


# --- [TABLES] ---------------------------------------------------------------------------

_COAT: Final = next(field for field in msgspec.structs.fields(MaterialMaps) if field.type is float)
_PASSES: Final = tuple(
    (field, _BASE if field.encode_name == _BASE.layer else Pass(layer=field.encode_name, channels=tuple("XYZW"), role=PassRole.DATA))
    for field in msgspec.structs.fields(MaterialMaps)
    if field != _COAT
)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["MaterialMaps", "Plane"]

"""Unlit physical fields from a common footprint."""

from collections import defaultdict
from collections.abc import Mapping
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

from rasm.rasters.files.formats import Storage
from rasm.rasters.files.multilayer import Layer, Multilayer, Pass, PassRole
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason

# --- [VALUES] ---------------------------------------------------------------------------

_BASE: Final = Pass(layer="BaseColor", channels=("R", "G", "B", "opacity"), role=PassRole.COLOR)

# --- [TYPES] ----------------------------------------------------------------------------

type Plane = NDArray[numpy.float32]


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

            layers: defaultdict[str, list[Layer]] = defaultdict(list)
            for layer in file.layers:
                layers[label(layer)].append(layer)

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

    def extended(self, texels: float = math.inf, /, *, periodic: tuple[bool, bool] = (False, False)) -> Self:
        """Extends covered texels by distance, with optional row and column wrapping."""
        covered = self.properties[..., 3] > 0.0
        if texels <= 0 or covered.all() or not covered.any():
            return self
        padding = tuple(min(size // 2, math.ceil(texels)) if wrap and math.isfinite(texels) else size // 2 * wrap for size, wrap in zip(covered.shape, periodic, strict=True))
        window = tuple(slice(pad, pad + size) for pad, size in zip(padding, covered.shape, strict=True))
        outside = numpy.pad(~covered, tuple((pad, pad) for pad in padding), mode="wrap") if any(padding) else ~covered
        nearest = distance_transform_edt(outside, return_distances=False, return_indices=True)
        rows, columns = (indices[window] - pad for indices, pad in zip(nearest, padding, strict=True))
        if texels != math.inf:
            row, column = numpy.indices(covered.shape, dtype=nearest.dtype, sparse=True)
            within = numpy.hypot(rows - row, columns - column) <= texels
            rows, columns = numpy.where(within, rows, row), numpy.where(within, columns, column)
        indices = rows % covered.shape[0], columns % covered.shape[1]
        planes = {name: plane[indices] for name, plane in self.planes.items()}
        planes["properties"][..., 3] = self.properties[..., 3]
        return msgspec.structs.replace(self, **planes)

    def written(self, path: Path, /, *, metadata: Mapping[str, str] = MappingProxyType({})) -> Outcome[Path]:
        """Publishes a lossless multipart EXR, with no alpha association or display transform."""
        planes = self.planes
        values = {field: planes[info.name] for info, field in _PASSES if info.name in planes}
        height, width, _ = self.base.shape
        return Multilayer.written(path, tuple((field,) for field in values), Storage(), (width, height), {**metadata, _COAT.encode_name: str(self.clear_coat)}, lambda field: Ok(values[field]))


_COAT: Final = next(field for field in msgspec.structs.fields(MaterialMaps) if field.type is float)
_PASSES: Final = tuple(
    (field, _BASE if field.encode_name == _BASE.layer else Pass(layer=field.encode_name, channels=tuple("XYZW"), role=PassRole.DATA))
    for field in msgspec.structs.fields(MaterialMaps)
    if field != _COAT
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["MaterialMaps", "Plane"]

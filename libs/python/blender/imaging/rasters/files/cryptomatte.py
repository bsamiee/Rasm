"""Cryptomatte manifests, their ranks per view, and the coverage of the objects they name."""

from collections import defaultdict
from collections.abc import Collection, Iterable, Mapping
from copy import replace
from functools import partial
import itertools
import math
from types import MappingProxyType
from typing import Annotated, Self

from expression import Error, Ok, Option, Some
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray
import OpenImageIO
from scipy.ndimage import find_objects

from rasm.rasters.files.buffers import map_row_bands
from rasm.rasters.files.multilayer import Layer, Multilayer
from rasm.records.faults import accumulated, completed, Fault, Outcome, Reason
from rasm.records.structs import ArrayRecord

# --- [TYPES] ----------------------------------------------------------------------------


class ObjectMatte(ArrayRecord, frozen=True, kw_only=True, eq=False):
    """Coverage of one object over the rectangle of pixels it touches, `origin` its left column and top row."""

    name: str
    origin: tuple[int, int]
    coverage: NDArray[numpy.float32]


class Ranks(ArrayRecord, frozen=True, kw_only=True, eq=False):
    """Decoded object indices into `names`, or -1, and coverage of each pixel, one plane per rank along the last axis."""

    names: tuple[str, ...]
    objects: NDArray[numpy.int32]
    weights: NDArray[numpy.float32]

    @classmethod
    def of(cls, ids: Mapping[str, int], shape: tuple[int, int, int], planes: Iterable[Outcome[NDArray[numpy.float32]]]) -> Outcome[Self]:
        """Matches the ID codes of RGBA rank pairs with a manifest, holding one of the pairs at a time. `shape` is rows, columns and ranks."""
        order = sorted(ids, key=ids.__getitem__)
        known = numpy.fromiter((ids[name] for name in order), dtype=numpy.uint32, count=len(order))
        objects, weights = numpy.empty(shape, numpy.int32), numpy.empty(shape, numpy.float32)

        def match(first: int, plane: NDArray[numpy.float32], rows: "slice[int, int, None]") -> None:
            codes = numpy.ascontiguousarray(plane[rows]).view(numpy.uint32)[..., 0::2]
            nearest = numpy.minimum(numpy.searchsorted(known, codes), max(len(known) - 1, 0))
            objects[rows][..., first : first + 2] = numpy.where(known[nearest] == codes, nearest, -1) if len(known) else -1
            weights[rows][..., first : first + 2] = plane[rows][..., 1::2]

        matched = (plane.map(lambda held, first=first: map_row_bands(partial(match, first, held), shape[0], 4 * shape[1])) for first, plane in zip(itertools.count(step=2), planes))
        return completed(matched).map(lambda _: cls(names=tuple(order), objects=objects, weights=weights))

    def coverage(self, names: Collection[str]) -> NDArray[numpy.float32]:
        """Returns the summed `(height, width)` coverage of named objects, unknown names adding nothing."""
        chosen = numpy.fromiter((name in names for name in self.names), dtype=numpy.bool, count=len(self.names))
        return numpy.asarray(self.weights.sum(axis=-1, where=numpy.append(chosen, False)[self.objects]), dtype=numpy.float32)

    def areas(self) -> dict[str, float]:
        """Returns the share of the frame each object covers, zero for those outside it."""
        held = self.objects >= 0
        totals = numpy.bincount(self.objects[held], weights=self.weights[held], minlength=len(self.names)) / math.prod(self.objects.shape[:2])
        return dict(zip(self.names, totals.tolist(), strict=True))

    def shown(self) -> tuple[ObjectMatte, ...]:
        """Returns the objects covering any pixel, in name order, each over its own rectangle."""
        labels = numpy.where(self.weights > 0.0, self.objects + 1, 0)
        boxes = [find_objects(labels[..., rank], len(self.names)) for rank in range(labels.shape[-1])]

        def cut(index: int, name: str) -> ObjectMatte | None:
            match [box for ranked in boxes if (box := ranked[index]) is not None]:
                case []:
                    return None
                case found:
                    rows, columns = (slice(min(box[axis].start for box in found), max(box[axis].stop for box in found)) for axis in (0, 1))
                    coverage = self.weights[rows, columns].sum(axis=-1, where=self.objects[rows, columns] == index)
                    return ObjectMatte(name=name, origin=(columns.start, rows.start), coverage=numpy.asarray(coverage, dtype=numpy.float32))

        return tuple(matte for name, index in sorted(zip(self.names, itertools.count())) if (matte := cut(index, name)) is not None)


class Matte(msgspec.Struct, frozen=True, kw_only=True):
    """One view's Cryptomatte layer with hash per ID and rank layers in order, each holding its RGBA channel names."""

    name: str
    ids: Mapping[str, int]
    ranks: Annotated[tuple[Layer, ...], msgspec.Meta(min_length=1)]
    file: Multilayer

    @property
    def view(self) -> Option[str]:
        """Native view of the held parts, absent for the default view."""
        return Some(next(iter(self.file.parts.values())).get_string_attribute("view")).filter(bool)

    @classmethod
    def found(cls, file: Multilayer, *, header: OpenImageIO.ImageSpec) -> Outcome[tuple[Self, ...]]:
        """Decodes `header` Cryptomatte declarations into actual rank groups, partitioned by native part view.

        Returns:
            Mattes in declaration and view order, `UNREADABLE` fault per undecodable manifest, or `OUTSIDE` for single-part multiview channels the native binding cannot separate.
        """
        declarations = {attribute.name: value for attribute in header.extra_attribs if isinstance(value := attribute.value, str)}
        jobs = tuple(
            (name, manifest)
            for key, name in declarations.items()
            if key.startswith("cryptomatte/") and key.endswith("/name") and (manifest := declarations.get(f"{key.removesuffix('/name')}/manifest")) is not None
        )
        match jobs:
            case ():
                return Ok(())
            case _:
                refused = (
                    Error(Fault.of(Reason.OUTSIDE, f"{file.path}:{index}", multiview, member="per-part view metadata"))
                    for index, spec in file.parts.items()
                    if (multiview := spec.getattribute("multiView")) is not None
                )
                views: dict[int, str] = {}
                parts: defaultdict[str, dict[int, OpenImageIO.ImageSpec]] = defaultdict(dict)
                for index, spec in file.parts.items():
                    view = spec.get_string_attribute("view")
                    views[index] = view
                    parts[view][index] = spec
                files = {view: replace(file, parts=MappingProxyType(specs)) for view, specs in parts.items()}

                families: defaultdict[str, defaultdict[str, list[Layer]]] = defaultdict(partial(defaultdict, list))
                components = "rgba"
                for layer in sorted(file.layers, key=lambda owner: owner.name):
                    prefix, suffix = layer.name[:-2], layer.name[-2:]
                    if len(suffix) == 2 and suffix.isascii() and suffix.isdecimal():
                        folded = {channel.casefold(): channel for channel in layer.channels}
                        if all(key in folded for key in components):
                            families[prefix][views[layer.part]].append(replace(layer, channels=tuple(folded[key] for key in components)))
                entries = catch(msgspec.json.Decoder(dict[str, Annotated[str, msgspec.Meta(pattern=r"\A[0-9a-fA-F]{8}\Z")]]).decode, exception=msgspec.DecodeError)

                def decoded(name: str, manifest: str) -> Outcome[tuple[Self, ...]]:
                    return (
                        entries(manifest)
                        .map_error(partial(Fault.of, Reason.UNREADABLE, file.path))
                        .map(lambda codes: MappingProxyType({entity: code ^ (code >> 23 & 0xFF in {0, 0xFF}) << 23 for entity, digits in codes.items() for code in (int(digits, 16),)}))
                        .map(lambda ids: tuple(cls(name=name, ids=ids, ranks=tuple(ranks), file=files[view]) for view, ranks in families[name].items()))
                    )

                return accumulated((*refused, *itertools.starmap(decoded, jobs))).map(lambda groups: tuple(itertools.chain.from_iterable(groups)))

    def read(self) -> Outcome["Ranks"]:
        """Decodes every rank once.

        Returns:
            Ranks answering for any object, or `UNREADABLE` fault.
        """
        spec = self.file.parts[self.ranks[0].part]
        return Ranks.of(self.ids, (spec.height, spec.width, 2 * len(self.ranks)), (self.file.plane(rank, rank.channels) for rank in self.ranks))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Matte", "ObjectMatte", "Ranks"]

"""Cryptomatte manifest decoding, per-view rank grouping, coverage sampling, and matte fills."""

from collections import defaultdict
from collections.abc import Callable, Mapping
from copy import replace
from functools import partial
import itertools
from types import MappingProxyType
from typing import Annotated, Self

from expression import Error, Ok, Option, Some
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray
import OpenImageIO

from rasm.rasters.files.multilayer import Layer, Multilayer
from rasm.records.faults import accumulated, Fault, Outcome, Reason

# --- [TYPES] ----------------------------------------------------------------------------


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

    def coverage(self, names: frozenset[str]) -> Outcome[NDArray[numpy.float32]]:
        """Sums coverage of named IDs, unknown names adding nothing.

        Returns:
            `(height, width)` coverage, or `UNREADABLE` fault.
        """
        return self.sampler().map(lambda sample: sample(names))

    def sampler(self) -> Outcome[Callable[[frozenset[str]], NDArray[numpy.float32]]]:
        """Decodes float32 Cryptomatte ranks once and returns a reusable coverage function."""

        def sample(codes: NDArray[numpy.uint32], weights: NDArray[numpy.float32], names: frozenset[str], /) -> NDArray[numpy.float32]:
            targets = numpy.fromiter(map(self.ids.__getitem__, names & self.ids.keys()), dtype=numpy.uint32)
            return numpy.asarray(weights.sum(axis=-1, where=numpy.isin(codes, targets)), dtype=numpy.float32)

        return self._planes().map(lambda held: partial(sample, *held))

    def areas(self) -> Outcome[dict[str, float]]:
        """Measures frame share each manifest name covers.

        Returns:
            Share per name, 0 for names no pixel holds, or `UNREADABLE` fault.
        """

        def summed(planes: tuple[NDArray[numpy.uint32], NDArray[numpy.float32]]) -> dict[str, float]:
            codes, inverse = numpy.unique(planes[0], return_inverse=True)
            found = dict(zip(codes.tolist(), (numpy.bincount(inverse.reshape(-1), weights=planes[1].reshape(-1)) / numpy.prod(planes[0].shape[:2])).tolist()))
            return {entity: found.get(code, 0.0) for entity, code in self.ids.items()}

        return self._planes().map(summed)

    def filled(self, names: frozenset[str], color: NDArray[numpy.float64]) -> Outcome[NDArray[numpy.float32]]:
        """Fills named ID coverage with a `(3,)` color as associated RGBA.

        Returns:
            `(height, width, 4)` plane with coverage alpha, or `UNREADABLE` fault.
        """
        tint = numpy.append(color, 1.0).astype(numpy.float32)
        return self.coverage(names).map(lambda covered: covered[..., None] * tint)

    def _planes(self) -> Outcome[tuple[NDArray[numpy.uint32], NDArray[numpy.float32]]]:
        """ID codes and coverage weights of every rank pair, stacked along the last axis, `(height, width, 2 * ranks)`."""
        return (
            self.file
            .planes((rank, rank.channels) for rank in self.ranks)
            .map(lambda ranked: ranked[0] if len(ranked) == 1 else numpy.concatenate(ranked, axis=-1))
            .map(lambda stacked: (stacked.view(numpy.uint32)[..., 0::2], stacked[..., 1::2]))
        )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Matte"]

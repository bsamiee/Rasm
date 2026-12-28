"""Surfaces a folder of maps holds, measured in meters."""

import copy
from functools import partial
import math
from typing import Final

from expression import Ok
import msgspec

from rasm.mahak.rendering.drawings import Drawing, Mapped
from rasm.mahak.rubric.media import Medium
from rasm.mahak.subjects.captures import Capture, pictures, STILLS, told
from rasm.mahak.subjects.sources import Lookup, Place, Provenance, Route, Subject
from rasm.mahak.views.frames import Conditions, Factor
from rasm.records.faults import accumulated, combined, Outcome
from rasm.records.fields import NonNegative, Positive
from rasm.records.files import RecordFile
from rasm.records.hashes import content_hash, file_hash
from rasm.records.names import words
from rasm.records.structs import layered
from rasm.textures.materials.texture_sets import HeightRange, texture_files, TextureSet

# --- [VALUES] ---------------------------------------------------------------------------

SUPPLIED: Final = "source.json"

# --- [TYPES] ----------------------------------------------------------------------------


class Supplied(msgspec.Struct, frozen=True):
    """What a supplier states of a set in the `source.json` beside its maps, in meters."""

    size_m: tuple[Positive, Positive] | None = None
    width_m: Positive | None = None
    height_scale_m: NonNegative | None = None
    provenance: Provenance = Provenance()
    reference: str = ""


# --- [OPERATIONS] -----------------------------------------------------------------------


def mapped(lookup: Lookup, place: Place, /) -> tuple[Outcome[Subject], ...]:
    """Recognizes relief or color beside another map. An explicit photograph or render takes precedence over file names."""
    files = tuple(file for file in pictures(place.files) if place.path.is_dir() and file.suffix.lower() in STILLS and {"preview", "sphere"}.isdisjoint(words(file.stem.casefold())))

    def read(known: Capture, /) -> Outcome[Subject]:
        stated = RecordFile(path=place.path / SUPPLIED, decoder=msgspec.json.Decoder(Supplied)).found().map(lambda found: found.default_value(Supplied()))
        return combined(stated, TextureSet.read(files)).bind(partial(measured, layered(known, Conditions(width=lookup.width))))

    def measured(known: Capture, supplied: Supplied, textures: TextureSet, /) -> Outcome[Subject]:
        """Takes the meters a person knows, else those of the supplier or the files, else one across. A known width scales the supplier's relief with it."""
        name, (columns, rows) = f"{place.path.parent.name}/{place.path.name}", textures.extents[next(iter(textures.files))]
        lone = None if supplied.width_m is None else (supplied.width_m, supplied.width_m * rows / columns)
        own, asked = supplied.size_m or lone or textures.size, known.width_for(columns)
        usual, guessed = asked or 1.0, frozenset((Factor.WIDTH,) if asked is None and own is None else ())
        wide, high = own or (usual, usual * rows / columns)
        across = asked or wide
        sized = copy.replace(textures, size=(across, high * across / wide))
        said = f"{across:g} m across" if math.isclose(across, wide, rel_tol=0.01) else f"{across:g} m stated, {wide:g} m by its supplier"
        origin = layered(lookup.provenance, known.provenance, supplied.provenance, Provenance(route=Route.MAPS, specimen=place.path.name, input=name))
        settings = {**origin.settings, "width": f"{said} (estimated)" if guessed else said}

        def subject(found: HeightRange, hashes: tuple[bytes, ...], /) -> Subject:
            depth = found.depth if supplied.height_scale_m is None else supplied.height_scale_m * across / wide
            relief = 0.0 if found.agreement is not None and found.agreement < 0.5 else depth
            drawing = Mapped(
                name=content_hash(Drawing, sized.size, relief, sorted((digest, file.channels, file.color) for file, digest in zip(sized.files.values(), hashes, strict=True))).hex(),
                provenance=copy.replace(origin, route=Route.MAPS if origin.route.recorded else origin.route, settings=settings),
                bounds=sized.size,
                textures=sized,
                relief=relief,
                texel=sized.texel or 0.0,
                estimated=guessed,
            )
            return Subject(name=name, word=place.word, source=drawing, medium=Medium.MATERIAL, reference=supplied.reference, folder=place.path)

        return combined(sized.relief(), accumulated(map(file_hash, sized.files))).map(subject)

    known, named = told(place.said), texture_files(files) if files else Ok({})
    maps = tuple(filter(None, named.default_value({}).values()))
    tells = named.is_error() or any(file.holds("slope") or file.holds("height") for file in maps) or (len(maps) > 1 and any(file.holds("base_color") for file in maps))
    pictured = known.map(lambda held: layered(lookup.provenance, held.provenance).route in {Route.PHOTOGRAPH, Route.RENDER}).default_value(value=True)
    return () if pictured or not tells else (named.bind(lambda _: known.bind(read)),)

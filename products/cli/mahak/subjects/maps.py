"""Texture map sets recognized from a folder of image channels and optional `source.json`."""

import copy
from functools import partial
import math
from typing import Final

from expression import Error, Ok
import msgspec

from rasm.mahak.rendering.drawings import Drawing, MapSetDrawing
from rasm.mahak.rubric.media import Medium
from rasm.mahak.subjects.captures import Capture, media_files, parse_specifiers, STILL_SUFFIXES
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

SOURCE_MANIFEST: Final = "source.json"

# --- [TYPES] ----------------------------------------------------------------------------


class _MapSource(msgspec.Struct, frozen=True):
    size_m: tuple[Positive, Positive] | None = None
    width_m: Positive | None = None
    height_scale_m: NonNegative | None = None
    provenance: Provenance = Provenance()
    reference: str = ""


# --- [OPERATIONS] -----------------------------------------------------------------------


def recognize_maps(lookup: Lookup, place: Place, /) -> tuple[Outcome[Subject], ...]:
    """Recognizes a texture map directory unless explicitly overridden as a photograph or render."""
    if not place.path.is_dir():
        return ()
    files = tuple(file for file in media_files(place.files) if file.suffix.lower() in STILL_SUFFIXES and {"preview", "sphere"}.isdisjoint(words(file.stem.casefold())))

    def load_set(known: Capture, /) -> Outcome[Subject]:
        stated = RecordFile(path=place.path / SOURCE_MANIFEST, decoder=msgspec.json.Decoder(_MapSource)).found().map(lambda found: found.default_value(_MapSource()))
        return combined(stated, TextureSet.read(files)).bind(partial(subject, layered(known, Conditions(width=lookup.width))))

    def subject(known: Capture, supplied: _MapSource, textures: TextureSet, /) -> Outcome[Subject]:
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

        def finish(found: HeightRange, hashes: tuple[bytes, ...], /) -> Subject:
            depth = found.depth if supplied.height_scale_m is None else supplied.height_scale_m * across / wide
            relief = 0.0 if found.agreement is not None and found.agreement < 0.5 else depth
            drawing = MapSetDrawing(
                name=content_hash(Drawing, sized.size, relief, sorted((digest, file.channels, file.color) for file, digest in zip(sized.files.values(), hashes, strict=True))).hex(),
                provenance=copy.replace(origin, route=Route.MAPS if origin.route.recorded else origin.route, settings=settings),
                bounds=sized.size,
                textures=sized,
                relief=relief,
                texel=sized.texel or 0.0,
                estimated=guessed,
            )
            return Subject(name=name, word=place.word, source=drawing, medium=Medium.MATERIAL, reference=supplied.reference, folder=place.path)

        return combined(sized.relief(), accumulated(map(file_hash, sized.files))).map(finish)

    known = parse_specifiers(place.said)
    if not files or isinstance(known, Error) or layered(lookup.provenance, known.ok.provenance).route in {Route.PHOTOGRAPH, Route.RENDER}:
        return ()
    match texture_files(files):
        case Error() as refused:
            return (refused,)
        case Ok(found):
            maps = tuple(filter(None, found.values()))
            relief = any(file.holds("slope") or file.holds("height") for file in maps)
            color = len(maps) > 1 and any(file.holds("base_color") for file in maps)
            return (load_set(known.ok),) if relief or color else ()

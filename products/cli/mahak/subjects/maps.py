"""Surfaces a folder of maps holds, measured in meters."""

from collections.abc import Mapping
import copy
from functools import partial
import math
from pathlib import Path

from expression import Error, Ok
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
from rasm.textures.materials.texture_sets import HeightRange, texture_files, TextureFile, TextureSet

# --- [TYPES] ----------------------------------------------------------------------------


class _Supplied(msgspec.Struct, frozen=True):
    """What a supplier states of a set in the `source.json` beside its maps."""

    size_m: tuple[Positive, Positive] | None = None
    width_m: Positive | None = None
    height_scale_m: NonNegative | None = None
    provenance: Provenance = Provenance()
    reference: str = ""

    def size(self, shape: float, /) -> tuple[float, float] | None:
        """Meters the maps span across and down, a width alone at the rows over columns of their pixels."""
        return self.size_m or (None if self.width_m is None else (self.width_m, self.width_m * shape))


class Maps(msgspec.Struct, frozen=True, kw_only=True):
    """A surface a folder of maps holds, with its relief in meters where its supplier states one."""

    textures: TextureSet
    relief: float | None
    provenance: Provenance
    estimated: frozenset[Factor] = frozenset()

    @classmethod
    def of(cls, folder: Path, known: Conditions, supplied: _Supplied, textures: TextureSet, /) -> "Maps":
        """Settles the meters some maps span: as a person knows them, else as their supplier or the files themselves do, and else a meter across.

        Returns:
            Maps, a width a person knows carrying the relief of the supplier with it and leaving both numbers in the settings.
        """
        columns, rows = textures.extents[next(iter(textures.files))]
        shape = rows / columns
        own = supplied.size(shape) or textures.size
        settled = known.over(Conditions(width=own and own[0])).over(Conditions(width=1.0, estimated=frozenset({Factor.WIDTH})))
        across = settled.across(columns) or 1.0
        wide, high = own or (across, across * shape)
        share = across / wide
        texts = (
            (Factor.WIDTH in settled.estimated, "of unknown width"),
            (not math.isclose(share, 1.0, rel_tol=0.01), f"{across:g} m stated, {wide:g} m by its supplier"),
            (True, f"{across:g} m across"),
        )
        origin = layered(supplied.provenance, Provenance(route=Route.MAPS, specimen=folder.name, input=f"{folder.parent.name}/{folder.name}"))
        return cls(
            textures=copy.replace(textures, size=(across, high * share)),
            relief=None if supplied.height_scale_m is None else supplied.height_scale_m * share,
            provenance=copy.replace(origin, route=Route.MAPS if origin.route.recorded else origin.route, settings={**origin.settings, "width": next(text for applies, text in texts if applies)}),
            estimated=settled.estimated,
        )

    def described(self, _medium: Medium | None, /) -> str:
        """The maps it holds, the meters they span and the files no map was read from."""
        unread = (f"without {', '.join(file.name for file in files)}, which names no map" for files in (self.textures.unmatched,) if files)
        return ", ".join((f"maps of {', '.join(file.suffix.replace('_', ' ') for file in self.textures.files.values())}", self.provenance.settings["width"], *unread))

    def shown(self, _subject: str, _form: object, /) -> Outcome[Mapping[str, Drawing]]:
        """Measures the set. Heights its normal map contradicts stand for nothing."""

        def drawn(found: HeightRange, hashes: tuple[bytes, ...], /) -> Mapping[str, Drawing]:
            depth = found.depth if self.relief is None else self.relief
            relief = depth if found.agreement is None or found.agreement >= 0.5 else 0.0
            name = content_hash(Drawing, self.textures.size, relief, tuple(zip((file.name for file in self.textures.files), hashes, strict=True))).hex()
            return {"": Mapped(name=name, provenance=self.provenance, bounds=self.textures.size, textures=self.textures, relief=relief, estimated=self.estimated)}

        return combined(self.textures.relief(), accumulated(map(file_hash, self.textures.files))).map(drawn)


# --- [OPERATIONS] -----------------------------------------------------------------------


def mapped(lookup: Lookup, place: Place, /) -> tuple[Outcome[Subject], ...]:
    """Recognizes a folder of pictures whose names tell the maps of one surface: its relief, or a color beside another map, unless a person says it holds photographs or renders. A library whose words for maps are missing is a fault."""
    files = tuple(file for file in pictures(place.files) if place.path.is_dir() and file.suffix.lower() in STILLS and "preview" not in words(file.stem.casefold()))

    def read(known: Capture, /) -> Outcome[Subject]:
        stated = RecordFile(path=place.path / "source.json", decoder=msgspec.json.Decoder(_Supplied)).found().map(lambda found: found.default_value(_Supplied()))
        return combined(stated, TextureSet.read(files)).map(partial(subject, known.over(Conditions(width=lookup.width))))

    def subject(known: Capture, supplied: _Supplied, textures: TextureSet, /) -> Subject:
        return place.subject(Maps.of(place.path, known, supplied, textures), medium=Medium.MATERIAL, reference=supplied.reference)

    match told(place.said), texture_files(files) if files else Ok({}):
        case Ok(Capture(provenance=Provenance(route=Route.PHOTOGRAPH | Route.RENDER))), _:
            return ()
        case Ok(known), Ok(named) if _surface(tuple(filter(None, named.values()))):
            return (read(known),)
        case Ok(), Error() as refused:
            return (refused,)
        case _:
            return ()


def _surface(maps: tuple[TextureFile, ...], /) -> bool:
    """Whether some maps tell a surface: its relief, or its color beside another."""
    return any(file.holds("slope") or file.holds("height") for file in maps) or (len(maps) > 1 and any(file.holds("base_color") for file in maps))

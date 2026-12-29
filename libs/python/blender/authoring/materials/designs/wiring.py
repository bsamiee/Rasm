"""What the stages, fields and laid chains of a design hand to each other, read alike from its text and from the nodes of a tree."""

from collections.abc import Callable, Hashable, Iterable, Iterator, Mapping
import dataclasses
from functools import cached_property, partial
from itertools import count
from types import MappingProxyType
from typing import Final

from expression.extra.result import catch
import msgspec

from rasm.materials.designs.controls import plain
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.iterables import grouped, reachable
from rasm.records.names import words
from rasm.textures.materials.designs import Design, Step
from rasm.textures.materials.listing import ControlValue, joined, Listing, Role, SlotKind, stated

# --- [VALUES] ---------------------------------------------------------------------------

CONSTANT: Final = "field_value"
"""The field that gives one value everywhere, which a laid chain can hold in place of its own."""

# --- [TYPES] ----------------------------------------------------------------------------


class Laying(msgspec.Struct, frozen=True, kw_only=True):
    """A chain laid as one step, `times` over, its field `counter` holding the number of the pass. `values` stand in place of its constant fields."""

    chain: str
    role: Role | None = None
    values: Mapping[str, ControlValue] = MappingProxyType({})
    times: int = 1
    counter: str = ""


class Wiring[K: Hashable](msgspec.Struct, frozen=True, kw_only=True, eq=False, dict=True):
    """The steps and fields of one design, or of one chain of it, each at a key: its place in the text, or its node.

    - `roles`: What each does to the surface, none for one the listing lacks
    - `names`: What the others call it, blank for one nobody names
    - `sources`: What each takes in, by the path it takes it at, `on` and `with` for the surfaces a stage stands on and joins
    - `paused`: Controls that keep their field for later and hold their own value
    - `surface`: The last step, `relief` the one somebody chose to measure the relief on
    """

    roles: Mapping[K, Role | None]
    names: Mapping[K, str]
    sources: Mapping[K, Mapping[str, K]]
    paused: frozenset[tuple[K, str]]
    surface: K | None
    relief: K | None

    def is_field(self, key: K, /) -> bool:
        """Whether controls follow it, where any other forms the surface."""
        return self.roles[key] is Role.FIELD

    @property
    def role(self) -> Role:
        """A chain of wear stages can itself be laid as wear."""
        return Role.WEAR if all(self.roles[step] is Role.WEAR for step in self.steps) else Role.SUBSTANCE

    @cached_property
    def steps(self) -> tuple[K, ...]:
        """Steps of the surface, each after those it stands on, and what one joins just before it."""

        def before(key: K, behind: frozenset[K], /) -> Iterator[K]:
            for name in ("on", "with"):
                if (source := self.sources[key].get(name)) is not None and source not in behind:
                    yield from before(source, behind | {source})
            yield key

        return () if self.surface is None else tuple(dict.fromkeys(before(self.surface, frozenset({self.surface}))))

    @cached_property
    def formation(self) -> int:
        """Steps whose relief is measured, up to the last on the way to the surface that is no wear where nobody chose."""
        main = reachable(() if self.surface is None else (self.surface,), lambda key: (self.sources[key]["on"],) if "on" in self.sources[key] else ())
        last = self.relief if self.relief in self.steps else next((key for key in main if self.roles[key] is not Role.WEAR), None)
        return 0 if last is None else self.steps.index(last) + 1

    def followed(self, steps: Iterable[K], /) -> frozenset[K]:
        """Fields some steps follow, through the fields those read."""
        return frozenset(filter(self.is_field, reachable(steps, lambda key: filter(self.is_field, self.sources[key].values()))))

    @cached_property
    def fields(self) -> tuple[K, ...]:
        """Fields the surface follows, with those named for others to set."""
        followed = self.followed(self.steps)
        return tuple(key for key in self.roles if self.is_field(key) and (key in followed or self.names[key]))

    @cached_property
    def readers(self) -> Mapping[K, tuple[tuple[K, str], ...]]:
        """What takes each step and field in, and the path it does so at."""
        held = grouped((source, (key, path)) for key in (*self.fields, *self.steps) for path, source in self.sources[key].items())
        return {key: held.get(key, ()) for key in self.roles}

    def matched[H: Hashable](self, live: "Wiring[H]", alike: Callable[[K, H], bool], /) -> dict[K, H]:
        """Finds the live counterpart of each step and field: by name, then by what reads it, then the first free one that is alike."""
        used = tuple(dict.fromkeys((*live.fields, *live.steps)))
        named = {(live.is_field(key), live.names[key]): key for key in used}
        found = {key: named[self.is_field(key), name] for key, name in self.names.items() if name and (self.is_field(key), name) in named}

        def reading(key: K, seen: frozenset[K] = frozenset(), /) -> H | None:
            for reader, path in self.readers[key]:
                if reader not in seen and (held := found[reader] if reader in found else reading(reader, seen | {key})) is not None and path in live.sources[held]:
                    return live.sources[held][path]
            return None

        for candidates in (lambda key: (reading(key),), lambda _key: used):
            for key in (key for key in self.roles if key not in found):
                held = next((held for held in candidates(key) if held is not None and held not in found.values() and alike(key, held)), None)
                if held is not None:
                    found[key] = held
        return found


class Text(msgspec.Struct, frozen=True, eq=False):
    """The text of a design, or of one chain of it, with what stands at each place. `borrowed` names the fields a chain leaves to the design that lays it."""

    wiring: Wiring[str]
    holds: Mapping[str, Step | Laying]
    borrowed: tuple[str, ...] = ()

    def fits(self, place: str, node: object, /) -> bool:
        """Whether a node of a tree is of the kind that stands at a place: the same stage, or a laid design."""
        held, stage = self.holds[place], getattr(node, "stage", None)
        return stage == held.stage.name if isinstance(held, Step) else stage is None

    @staticmethod
    def read(design: Design, /) -> Outcome[Mapping[str, "Text"]]:
        """Reads a design under a blank name after every chain it lays, or answers a fault naming the stage, field or chain that nothing defines."""
        listing, document = design.library.listing, design.document

        def whole() -> Mapping[str, Text]:
            chains, shared, definitions = dict[str, Text](), _record(document.get("fields")), {**listing.chains, **_record(document.get("chains"))}
            fields = dict.fromkeys((*shared, *(name for held in definitions.values() for name in _record(_record(held).get("fields")))))
            called = distinct_names(zip(fields, fields), most=63)
            main = _Reader(listing, definitions, chains, shared, shared, called).read(document.get("formed"), document.get("weathered"))
            return {**chains, "": main}

        return catch(whole, exception=LookupError)().map_error(partial(Fault.of, Reason.INVALID, "material design"))

    @staticmethod
    def of_stage(listing: Listing, document: Mapping[str, object], /) -> "Text":
        """Reads one stage with the fields it states in line."""
        return _Reader(listing, {}, {}, {}, {}, {}).read([document], None)


@dataclasses.dataclass(slots=True, eq=False)
class _Reader:
    """Walks the rows of a design or a chain. `shared` holds the fields of the whole design, `fields` those the chain states itself, and `called` the name each has on a node, whose label and sockets Blender cuts at 63 bytes."""

    listing: Listing
    definitions: Mapping[str, object]
    chains: dict[str, Text]
    shared: Mapping[str, object]
    fields: Mapping[str, object]
    called: Mapping[str, str]
    prefix: str = ""
    titled: Mapping[str, str] = MappingProxyType({})
    holds: dict[str, Step | Laying] = dataclasses.field(default_factory=dict)
    names: dict[str, str] = dataclasses.field(default_factory=dict)
    sources: dict[str, dict[str, str]] = dataclasses.field(default_factory=dict)
    paused: set[tuple[str, str]] = dataclasses.field(default_factory=set)

    def read(self, first: object, second: object, /) -> Text:
        """Reads the stages before and after the wear, and the fields beside them."""
        start = f"{self.prefix}stages" if self.prefix else "formed"
        self.titled = {**_surfaces(first, start), **_surfaces(second, "weathered")}
        for name in self.fields:
            self.field(name, "")
        relief = self.surface(first, start, None)
        surface = self.surface(second, "weathered", relief)
        borrowed = tuple(place.removeprefix("fields.") for place, name in self.names.items() if self.prefix and name and place.startswith("fields."))
        roles = {place: held.stage.role if isinstance(held, Step) else held.role for place, held in self.holds.items()}
        return Text(Wiring(roles=roles, names=self.names, sources=self.sources, paused=frozenset(self.paused), surface=surface, relief=None if self.prefix else relief), self.holds, borrowed)

    def chain(self, name: str, /) -> Text:
        """Reads a chain once."""
        if name not in self.chains:
            definition = self.definitions[name]
            held = {"stages": definition} if isinstance(definition, list) else _record(definition)
            self.chains[name] = _Reader(self.listing, self.definitions, self.chains, self.shared, _record(held.get("fields")), self.called, f"chains.{name}.").read(held.get("stages"), None)
        return self.chains[name]

    def surface(self, held: object, place: str, before: str | None, /) -> str | None:
        """Place of a surface: that of the stage a name stands for, or of the last one of some, each on the one before unless it says otherwise."""
        if isinstance(held, str):
            return self.titled[held]
        for at, row in _rows(held, place):
            before = self.stage(row, at, before)
        return before

    def stage(self, row: Mapping[str, object], place: str, before: str | None, /) -> str:
        """Reads one stage or laid chain after what it stands on and joins."""
        taken = {name: source for name, usual in (("on", before), ("with", None)) if (source := self.surface(row[name], f"{place}.{name}", None) if name in row else usual) is not None}
        if "chain" not in row:
            return self.described(row, place, str(row.get("name", "")), taken)
        name, repeat = str(row["chain"]), _record(row.get("repeat"))
        laid, handed, values = self.chain(name), _record(row.get("fields")), dict[str, ControlValue]()
        for socket, field in {**{held: held for held in laid.borrowed}, **handed}.items():
            own, given = laid.holds.get(f"chains.{name}.fields.{socket}"), _record(field)
            constant = isinstance(own, Step) and own.stage.name == CONSTANT == given.get("stage")
            held = Step(place=place, stage=self.listing.stages[CONSTANT], document=given).values.get("value") if constant else None
            if held is None:
                taken[self.called[socket]] = self.field(field, f"{place}.fields.{socket}")
            else:
                values[self.called[socket]] = plain(held)
        times, counter = msgspec.convert(repeat.get("times", 1), int, strict=False), str(repeat.get("field", ""))
        return self.put(place, str(row.get("name", "")), Laying(chain=name, role=laid.wiring.role, values=values, times=times, counter=self.called.get(counter, counter)), taken)

    def field(self, held: object, place: str, /) -> str:
        """Place of a field, one stated in line or by its name."""
        if not isinstance(held, str):
            return self.described(_record(held), place, "", {})
        own = held in self.fields
        at = f"{self.prefix if own else ''}fields.{held}"
        return at if at in self.holds else self.described(_record((self.fields if own else self.shared)[held]), at, self.called[held], {})

    def described(self, row: Mapping[str, object], place: str, name: str, taken: dict[str, str], /) -> str:
        """Reads a stage or a field with every field it follows and reads, and every surface it names."""
        step = Step(place=place, stage=self.listing.stages[str(row["stage"])], document=row)
        self.put(place, name, step, taken)
        for path, slot in step.slots.items():
            held = stated(row, path)
            if slot.kind is SlotKind.FIELD and held:
                taken[path] = self.field(held, f"{place}.{path}")
            elif slot.kind is SlotKind.SURFACE and held:
                taken[path] = self.titled[str(held)]
            elif slot.kind is SlotKind.GUIDE and isinstance(held, str) and held:
                taken[path] = self.field(held, f"{place}.{path}.field")
        for path, answer in followers(row):
            taken[path] = self.field(answer["field"], f"{place}.{path}.field")
            if answer.get("follows") is False:
                self.paused.add((place, path))
        return place

    def put(self, place: str, name: str, held: Step | Laying, taken: dict[str, str], /) -> str:
        """Notes what stands at a place."""
        self.holds[place], self.names[place], self.sources[place] = held, name, taken
        return place


# --- [OPERATIONS] -----------------------------------------------------------------------


def followers(document: Mapping[str, object], path: str = "", /) -> Iterator[tuple[str, Mapping[str, object]]]:
    """Yields every control and guide of a record that follows a field, by its path with its answer."""
    for name, held in document.items():
        for place, row in _rows(held, joined(path, name)):
            if row.get("field"):
                yield place, row
            elif "stage" not in row:
                yield from followers(row, place)


def distinct_names[T](rows: Iterable[tuple[T, str]], /, *, most: int) -> Mapping[T, str]:
    """Names a design accepts, without dots and brackets, a repeated one told apart by a number, none longer than the bytes Blender holds of it."""
    taken = set[str]()

    def named(text: str, /) -> str:
        stem = text.translate(str.maketrans(".[]", "___")).strip() or "_"
        ends = ("" if index == 1 else f"_{index}" for index in count(1))
        name = next(name for end in ends if (name := stem.encode()[: most - len(end)].decode(errors="ignore") + end) not in taken)
        taken.add(name)
        return name

    return {item: named(text) for item, text in rows}


def name_key(text: str, /) -> str:
    """Turns a name into a key."""
    return "_".join(words(text)).lower()


def _surfaces(held: object, place: str, /) -> dict[str, str]:
    """Places of every named stage of some, those they join included, as a field can name one that follows it in the text."""
    rows = _rows(held, place)
    inner = (_surfaces(row.get(name), f"{at}.{name}") for at, row in rows for name in ("on", "with"))
    return {**{name: at for found in inner for name, at in found.items()}, **{str(row["name"]): at for at, row in rows if "name" in row}}


def _rows(held: object, place: str, /) -> tuple[tuple[str, Mapping[str, object]], ...]:
    """Records of a list, or one alone, with their places."""
    return tuple((f"{place}[{index}]", _record(row)) for index, row in enumerate(held)) if isinstance(held, list) else ((place, _record(held)),) if isinstance(held, Mapping) else ()


def _record(held: object, /) -> Mapping[str, object]:
    return msgspec.convert(held, dict[str, object]) if isinstance(held, Mapping) else {}


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()

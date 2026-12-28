"""The text of a design as the stages, fields and chains it states, and what each hands to the next."""

from collections.abc import Callable, Generator, Iterable, Iterator, Mapping
from functools import cached_property, partial
from itertools import count
from typing import Self

from expression.extra.result import catch
import msgspec

from rasm.materials.designs.controls import document_sizes, outline, stated
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.records.names import words
from rasm.textures.materials.designs import Design, Step
from rasm.textures.materials.listing import Listing, Role

# --- [TYPES] ----------------------------------------------------------------------------


class Laying(msgspec.Struct, frozen=True, kw_only=True):
    """A chain laid in a run of stages, `times` over, its field `counter` holding the number of the pass."""

    chain: str
    times: int = 1
    counter: str = ""


class Element(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """A stage, a field or a laid chain at its place in the text."""

    place: str
    name: str
    holds: Step | Laying

    @property
    def is_field(self) -> bool:
        """Whether controls follow it, where a stage or a chain forms the surface."""
        return isinstance(self.holds, Step) and self.holds.stage.role is Role.FIELD


class Joint(msgspec.Struct, frozen=True, kw_only=True):
    """What one element hands to a socket of another, both by place. A paused one leaves the control at its own value."""

    source: str
    target: str
    socket: str
    paused: bool = False


class Run(msgspec.Struct, frozen=True, kw_only=True, eq=False, dict=True):
    """Everything a design, or one chain of it, states.

    `surface` is the place of the last stage, and `relief` that of the last one before the wear, which a
    chain leaves unstated. `borrowed` names the fields a chain follows and leaves to the design that lays it.
    """

    elements: Mapping[str, Element]
    joints: tuple[Joint, ...]
    surface: str | None
    relief: str | None
    borrowed: tuple[str, ...] = ()

    @cached_property
    def main(self) -> tuple[Element, ...]:
        """Stages and chains that follow each other to the finished surface."""
        before = {joint.target: joint.source for joint in self.joints if joint.socket == "on"}

        def back(place: str | None, /) -> Iterator[Element]:
            while place is not None:
                yield self.elements[place]
                place = before.get(place)

        return tuple(back(self.surface))[::-1]


class Text(msgspec.Struct, frozen=True, eq=False):
    """What a design states: its own run, and one for each chain it lays, after those that chain lays itself."""

    run: Run
    chains: Mapping[str, Run]

    @classmethod
    def read(cls, design: Design, /) -> Outcome[Self]:
        """Reads a design, or answers a fault naming the stage, field or chain that nothing defines."""
        document, listing = design.document, design.library.listing
        shared, own = (_named(document.get(part)) for part in ("fields", "chains"))
        chains = dict[str, Run]()

        def laid(name: str, /) -> Run:
            if name not in chains:
                definition = {**listing.chains, **own}[name]
                stages, fields = (definition, {}) if isinstance(definition, list) else (stated(definition, "stages"), _named(stated(definition, "fields")))
                reader = _Reader(listing=listing, laid=laid, shared=shared, fields=fields, prefix=f"chains.{name}.")
                chains[name] = _run(reader, stages, None)
            return chains[name]

        def whole() -> Self:
            run = _run(_Reader(listing=listing, laid=laid, shared=shared, fields=shared), document.get("formed"), document.get("weathered"))
            return cls(run=run, chains=chains)

        return catch(whole, exception=LookupError)().map_error(partial(Fault.of, Reason.INVALID, "material design"))


class _Reader(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Walks the rows of one run. `shared` holds the fields of the whole design, and `fields` those the run states itself."""

    listing: Listing
    laid: Callable[[str], Run]
    shared: Mapping[str, object]
    fields: Mapping[str, object]
    prefix: str = ""

    # --- [SURFACES]

    def stages(self, rows: object, place: str, start: str | None, names: dict[str, str], /) -> Generator[Element | Joint, None, str | None]:
        """Yields the elements of a list of stages, each on the one before unless it says otherwise, and returns the last."""
        last = start
        for index, row in enumerate(rows if isinstance(rows, list) else ()):
            last = yield from self._stage(_named(row), f"{place}[{index}]", last, names)
        return last

    def _stage(self, row: Mapping[str, object], place: str, before: str | None, names: dict[str, str], /) -> Generator[Element | Joint, None, str]:
        name = str(row.get("name", ""))
        for socket, usual in (("on", before), ("with", None)):
            source = (yield from self._surface(row[socket], f"{place}.{socket}", names)) if socket in row else usual
            if source is not None:
                yield Joint(source=source, target=place, socket=socket)
        if "chain" in row:
            yield Element(place=place, name=name, holds=(yield from self._laying(row, place, names)))
        else:
            yield from self._described(row, place, name, names)
        names[name] = place
        return place

    def _surface(self, held: object, place: str, names: dict[str, str], /) -> Generator[Element | Joint, None, str | None]:
        match held:
            case str():
                return names[held]
            case list():
                return (yield from self.stages(held, place, None, names))
            case _:
                return (yield from self.stages([held], place, None, names))

    def _laying(self, row: Mapping[str, object], place: str, names: dict[str, str], /) -> Generator[Element | Joint, None, Laying]:
        name, repeat = str(row["chain"]), _named(row.get("repeat"))
        handed = {**{held: held for held in self.laid(name).borrowed}, **_named(row.get("fields"))}
        for socket, field in handed.items():
            yield Joint(source=(yield from self._field(field, f"{place}.fields.{socket}", names)), target=place, socket=socket)
        return Laying(chain=name, times=msgspec.convert(repeat.get("times", 1), int, strict=False), counter=str(repeat.get("field", "")))

    # --- [FIELDS]

    def named(self, names: dict[str, str], /) -> Generator[Element | Joint]:
        """Yields the fields the run states by name."""
        for name, row in self.fields.items():
            yield from self._described(_named(row), f"{self.prefix}fields.{name}", name, names)

    def _field(self, held: object, place: str, names: dict[str, str], /) -> Generator[Element | Joint, None, str]:
        """Returns the place of a field, yielding one stated in line and one the run takes from the whole design."""
        match held:
            case str() if held in self.fields:
                return f"{self.prefix}fields.{held}"
            case str():
                found = f"fields.{held}"
                yield from self._described(_named(self.shared[held]), found, held, names)
                return found
            case _:
                yield from self._described(_named(held), place, "", names)
                return place

    def _described(self, row: Mapping[str, object], place: str, name: str, names: dict[str, str], /) -> Generator[Element | Joint]:
        """Yields a stage or a field with every field it reads and every surface it names."""
        stage = self.listing.stages[str(row["stage"])]
        held = outline(stage, self.listing, document_sizes(stage, self.listing, row))
        for path in held.fields:
            if field := stated(row, path):
                yield Joint(source=(yield from self._field(field, f"{place}.{path}", names)), target=place, socket=path)
        for path in held.surfaces:
            if surface := stated(row, path):
                yield Joint(source=names[str(surface)], target=place, socket=path)
        lanes = (f"{path}[{index}]" for path, control in held.controls.items() if isinstance(whole := stated(row, path), list) for index in range(min(control.lanes, len(whole))))
        for path in (*held.controls, *lanes, *held.guides):
            answer = stated(row, path)
            field = answer.get("field") if isinstance(answer, Mapping) else answer if path in held.guides else None
            if field:
                paused = isinstance(answer, Mapping) and answer.get("follows") is False
                yield Joint(source=(yield from self._field(field, f"{place}.{path}.field", names)), target=place, socket=path, paused=paused)
        yield Element(place=place, name=name, holds=Step(place=place, stage=stage, document=row))


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [NAMES]


def distinct_names[T](rows: Iterable[tuple[T, str]], /) -> Mapping[T, str]:
    """Names a design accepts, without dots and brackets, a repeated one told apart by a number."""
    taken = set[str]()

    def named(text: str, /) -> str:
        stem = text.translate(str.maketrans(".[]", "___")).strip() or "_"
        name = next(name for index in count(1) if (name := stem if index == 1 else f"{stem}_{index}") not in taken)
        taken.add(name)
        return name

    return {item: named(text) for item, text in rows}


def name_key(text: str, /) -> Identifier:
    """Turns a name into a key."""
    stem = "_".join(words(text)).lower()
    return stem if stem[:1].isalpha() else f"stage_{stem}".rstrip("_")


# --- [RUNS]


def _run(reader: _Reader, first: object, second: object, /) -> Run:
    """Reads the stages before and after the wear, and the fields beside them."""

    def walk() -> Generator[Element | Joint, None, tuple[str | None, str | None]]:
        names = _surfaces((first, f"{reader.prefix}stages" if reader.prefix else "formed"), (second, "weathered"))
        yield from reader.named(names)
        relief = yield from reader.stages(first, f"{reader.prefix}stages" if reader.prefix else "formed", None, names)
        return relief, (yield from reader.stages(second, "weathered", relief, names))

    parts, (relief, surface) = _drained(walk())
    elements = {part.place: part for part in parts if isinstance(part, Element)}
    borrowed = tuple(place.removeprefix("fields.") for place in elements if place.startswith("fields.")) if reader.prefix else ()
    joints = tuple(dict.fromkeys(part for part in parts if isinstance(part, Joint)))
    return Run(elements=elements, joints=joints, surface=surface, relief=None if reader.prefix else relief, borrowed=borrowed)


def _drained[Y, R](walk: Generator[Y, None, R], /) -> tuple[tuple[Y, ...], R]:
    """Returns everything a generator yields, and what it returns."""
    held = list[Y]()
    while True:
        try:
            held.append(next(walk))
        except StopIteration as done:
            answer: R = done.value
            return tuple(held), answer


def _surfaces(*runs: tuple[object, str]) -> dict[str, str]:
    """Places of every named stage of some runs, those they join included, as a field can name one that follows it in the text."""
    return {
        name: place
        for rows, prefix in runs
        for index, row in enumerate(rows if isinstance(rows, list) else ())
        for place in (f"{prefix}[{index}]",)
        for name, place in (
            *((str(_named(row)["name"]), place) for _ in (0,) if "name" in _named(row)),
            *(pair for socket in ("on", "with") for pair in _surfaces((_named(row).get(socket), f"{place}.{socket}")).items()),
        )
    }


def _named(held: object, /) -> Mapping[str, object]:
    return held if isinstance(held, Mapping) else {}


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()

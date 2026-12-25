"""Chains: the stages a material is formed by with the values a subject changes, resolved against the shader headers into the record each stage takes and a unit the processor build compiles for the changed ones.

A step is `stage/preset`, with changes behind it as JSON (`{"hide": {"grain": {"base": "pebble"}}}`) or as C (`{age=2, drift={0, 0.012}}`), or a mapping
of `stage`, `base` and changed members. Further changes come by stage from a subject's `values`, keyed by member path. Text names a preset or a case,
whole or without the name of its record.
"""

from collections.abc import Iterator, Mapping
from functools import cached_property
from itertools import accumulate, pairwise
from pathlib import Path
import re

import msgspec

# --- [VALUES] ---------------------------------------------------------------------------


# --- [TYPES] ----------------------------------------------------------------------------


class Step(msgspec.Struct, frozen=True):
    """One stage of a chain with the record it takes: a preset of the library, or one a unit makes."""

    stage: str
    record: str


class Headers(msgspec.Struct, frozen=True, dict=True):
    """The shader headers of one tree, read for the members of each record, every name they declare and the folder each stage is listed in."""

    folder: Path

    @cached_property
    def text(self) -> str:
        """Every header of the materials and of shading."""
        return "\n".join(file.read_text() for pattern in ("materials/**/*.h", "shading/**/*.h") for file in sorted(self.folder.glob(pattern)))

    @cached_property
    def records(self) -> Mapping[str, Mapping[str, str]]:
        """Type of each member by record."""
        member = re.compile(r"\s*(?:const )?(?:enum |struct )?(\w+) (\w+)(?:\[[^\]]*\])*(?:\s|;)")
        return {
            found[2]: {held[2]: held[1] for line in found[1].splitlines() if (held := member.match(line))} for found in re.finditer(r"typedef struct[^{;]*\{\n(.*?)\n\} (\w+);", self.text, re.DOTALL)
        }

    @cached_property
    def names(self) -> frozenset[str]:
        """Every identifier the headers hold."""
        return frozenset(re.findall(r"\b\w+\b", self.text))

    @cached_property
    def listed(self) -> Mapping[str, frozenset[str]]:
        """Stages by the folder that lists them."""
        return {file.parent.name: frozenset(re.findall(r"MATERIAL_STAGE\((\w+)\)", file.read_text())) for file in self.folder.glob("materials/*/stages.metal")}

    def named(self, stage: str, path: str, name: str, /) -> str:
        """Returns the whole name of a preset or case stated without the name of its record, as the type of the member at `path` gives it."""
        kinds = accumulate(filter(None, re.sub(r"\[\d+\]", "", path).split(".")), lambda kind, step: self.records.get(kind, {}).get(step, ""), initial=stage)
        words = tuple(kinds)[-1].split("_")
        wholes = (name, *("_".join((*words[:count], name)) for count in range(len(words), 0, -1)))
        return next((whole for whole in wholes if whole in self.names and "_" in whole), name)

    def within(self, stages: frozenset[str], /) -> tuple[str, ...]:
        """Returns the folders a build needs for some stages."""
        return tuple(sorted(folder for folder, held in self.listed.items() if held & stages))


# --- [OPERATIONS] -----------------------------------------------------------------------


def split(text: str, mark: str, /) -> tuple[str, ...]:
    """Splits text at a mark outside every bracket."""
    depth = tuple(accumulate((letter in "{[(") - (letter in "}])") for letter in text))
    cuts = (-1, *(at for at, letter in enumerate(text) if letter == mark and depth[at] == 0), len(text))
    return tuple(part for start, end in pairwise(cuts) if (part := text[start + 1 : end].strip()))


def changes(headers: Headers, stage: str, path: str, value: object, /) -> Iterator[str]:
    """Yields the C++ lines that set one changed value of a record held as `held`."""
    place = f"held{'.' if path and not path.startswith('[') else ''}{path}"
    match value:
        case Mapping():
            yield from (f"{place} = {headers.named(stage, path, str(base))};" for name, base in value.items() if name == "base")
            yield from (line for step, inner in value.items() if step != "base" for line in changes(headers, stage, f"{path}.{step}" if path else str(step), inner))
        case list() | tuple() if any(isinstance(inner, Mapping | list | tuple | str) for inner in value):
            yield from (line for at, inner in enumerate(value) for line in changes(headers, stage, f"{path}[{at}]", inner))
        case str():
            yield f"{place} = {headers.named(stage, path, value)};"
        case None:
            return
        case int() | float():
            yield f"put({place}, {{{float(value)!r}}});"
        case _:
            yield f"put({place}, {{{', '.join(map(repr, msgspec.convert(value, tuple[float, ...])))}}});"


def stated(text: str, /) -> Iterator[str]:
    """Yields the C++ lines of changes written as in C, `path=value` with braces around several."""
    for change in split(text, ","):
        path, _, value = (part.strip() for part in change.partition("="))
        yield f"{{ using Place = std::remove_cvref_t<decltype(held.{path})>; held.{path} = Place{value if value.startswith('{') else f'({value})'}; }}"


def resolved(name: str, chain: str | tuple[Mapping[str, object] | str, ...], values: Mapping[str, object], headers: Headers, /) -> tuple[tuple[Step, ...], str | None]:
    """Returns the steps of a chain with the record each takes, and the unit that makes the changed records, `None` where every step takes a preset as it is."""
    title = re.sub(r"\W", "_", name)
    steps = split(chain, "+") if isinstance(chain, str) else chain

    def parted(step: Mapping[str, object] | str, /) -> tuple[str, str | None, object]:
        match step:
            case str():
                plain, brace, inner = step.partition("{")
                stage, _, preset = plain.strip().partition("/")
                return stage, preset or None, brace + inner
            case _:
                base = next((str(held) for name, held in step.items() if name == "base" and held is not None), None)
                return f"material_{str(step.get('stage', '')).removeprefix('material_')}", base, {key: value for key, value in step.items() if key not in {"stage", "base"}}

    def lines(stage: str, inner: object, nth: int, /) -> tuple[str, ...]:
        match inner:
            case Mapping():
                own = tuple(changes(headers, stage, "", inner))
            case str() if inner.startswith('{"'):
                own = tuple(changes(headers, stage, "", msgspec.json.decode(inner)))
            case str() if inner:
                own = tuple(stated(inner[1:-1]))
            case _:
                own = ()
        group = values.get(stage, {})
        held = (group[nth] if nth < len(group) else {}) if isinstance(group, list | tuple) else group
        return (*own, *(line for path, value in (held.items() if isinstance(held, Mapping) else ()) for line in changes(headers, stage, str(path), value)))

    parts = tuple(map(parted, steps))
    seen = tuple(sum(1 for earlier, _, _ in parts[:at] if earlier == stage) for at, (stage, _, _) in enumerate(parts))
    made = tuple((stage, preset, lines(stage, inner, nth)) for (stage, preset, inner), nth in zip(parts, seen, strict=True))
    wholes = tuple(
        next((whole for whole in (f"{stage}_{preset}", f"material_{preset}", preset) if whole in headers.names), f"{stage}_{preset}") if preset is not None else None for stage, preset, _ in made
    )
    records = tuple(whole if whole is not None and not changed else f"values_{title}_{at}" for at, ((_, _, changed), whole) in enumerate(zip(made, wholes, strict=True)))
    units = tuple(
        f"static auto made_{at}() -> {stage} {{\n    {stage} held{'{}' if whole is None else f' = {whole}'};\n    "
        + "\n    ".join(changed)
        + f'\n    return held;\n}}\n\nextern "C" [[gnu::visibility("default")]] {stage} values_{title}_{at};\n{stage} values_{title}_{at} = made_{at}();\n'
        for at, ((stage, _, changed), whole) in enumerate(zip(made, wholes, strict=True))
        if changed or whole is None
    )
    folders = headers.within(frozenset(stage for stage, _, _ in made))
    put = """
template <typename Place>
static auto put(Place& place, const std::initializer_list<double> values) -> void {
    std::size_t at = 0;
    if constexpr (std::is_arithmetic_v<Place> || std::is_enum_v<Place>) {
        place = static_cast<Place>(*values.begin());
    } else if constexpr (std::is_array_v<Place>) {
        for (const double value : values) place[at++] = static_cast<std::remove_extent_t<Place>>(value);
    } else {
        for (const double value : values) place.lanes[at++] = static_cast<std::remove_cvref_t<decltype(place.lanes[0])>>(value);
    }
}
"""
    head = (
        "#undef MATERIAL_STAGE",
        "#undef MATERIAL_JOIN",
        "#define MATERIAL_STAGE(stage)",
        "#define MATERIAL_JOIN(stage)",
        *(f'#include "graphics/materials/{folder}/stages.metal"' for folder in folders),
        put,
    )
    return tuple(Step(stage, record) for (stage, _, _), record in zip(made, records, strict=True)), "\n".join((*head, *units)) if units else None


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Headers", "Step", "changes", "resolved", "split", "stated"]

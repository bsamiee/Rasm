"""Listings of native declarations written as C, for suites of what binds a native library."""

from collections.abc import Mapping
import re
from typing import Final

# --- [VALUES] ---------------------------------------------------------------------------

_DECLARATION: Final = re.compile(r"(?P<type>\w+)\s*(?P<pointer>\**)\s*(?P<name>\w+)(?:\[(?P<count>\d+)\])?")
_SCALARS: Final = {"float": "float32", "double": "float64", "uint32_t": "uint32", "uint64_t": "uint64"}

# --- [OPERATIONS] -----------------------------------------------------------------------


def listed(records: Mapping[str, str], functions: Mapping[str, str], cases: Mapping[str, tuple[str, ...]], /, *, digest: str = "0") -> dict[str, object]:
    """States declarations as a listing does.

    Args:
        records: Members of each record as `float exposure; source* sources`, those between bars sharing their storage, and nothing for an opaque one.
        functions: Result and arguments of each function, as `status(world* world, double time)`.
        cases: Names of each enumeration, from 0.
        digest: Digest the library answers for.

    Returns:
        Interface with offsets that count the members, as a test of the layout reads a compiler instead.
    """

    def declared(text: str, /) -> dict[str, object]:
        found = _DECLARATION.fullmatch(text.strip())
        if found is None:
            raise ValueError(text)
        return {"type": found["type"], "pointer": len(found["pointer"]), "name": found["name"]} | ({"count": int(found["count"])} if found["count"] else {})

    def record(text: str, /) -> dict[str, object]:
        rows = ((index, member) for index, members in enumerate(filter(str.strip, text.split(";"))) for member in members.split("|"))
        fields = [{"kind": "field", "offset": index, "count": 1, **declared(member)} for index, member in rows]
        return {"size": len(fields), "alignment": 8, "fields": fields} if fields else {}

    def signature(text: str, /) -> dict[str, object]:
        result, _, arguments = text.rstrip(")").partition("(")
        answer = declared(f"{result} result")
        return {"result": {"type": answer["type"], "pointer": answer["pointer"]}, "parameters": [declared(argument) for argument in arguments.split(",") if argument.strip()]}

    return {
        "digest": digest,
        "records": {name: record(text) for name, text in records.items()},
        "scalars": _SCALARS | dict.fromkeys(cases, "uint32"),
        "cases": {name: {case: index for index, case in enumerate(names)} for name, names in cases.items()},
        "functions": {name: signature(text) | ({"roles": f"{name.removesuffix('_plan')}_role"} if name.endswith("_plan") else {}) for name, text in functions.items()},
    }


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["listed"]

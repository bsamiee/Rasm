"""Listings of native libraries: one a case writes as C, and that of the material shaders with the library built from them."""

from collections.abc import Mapping
from pathlib import Path
import re
import subprocess
import sys
from typing import Final

# --- [VALUES] ---------------------------------------------------------------------------

_DECLARATION: Final = re.compile(r"(?P<type>\w+)\s*(?P<pointer>\**)\s*(?P<name>\w+)(?:\[(?P<count>\d+)\])?")
_SCALARS: Final = {"float": "float32", "double": "float64", "uint32_t": "uint32", "uint64_t": "uint64"}
_ROOT = next(folder for folder in Path(__file__).resolve().parents if (folder / "nx.json").exists())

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


def material_listing(target: Path, /, *packages: str) -> Path:
    """Lists packages or headers under `libs/cpp` from their declarations, with no shader compiled."""
    include = _ROOT / "libs/cpp"
    enter = ("env", "-u", "LD_LIBRARY_PATH", "flakenv", "exec", "--dev-shell", "default", "--")
    subprocess.run((*enter, include / "graphics/shading/listing/listing.sh", target, include, *packages), check=True)
    return target


def material_library() -> Path | None:
    """Finds the material library built last, that of the GPU on a Mac and of the processor elsewhere, as the path its files share."""
    listing = "rasm-materials.json" if sys.platform == "darwin" else "rasm-materials-processor.json"
    built = max(_ROOT.glob(f".artifacts/cmake/*/rasm-materials/{listing}"), key=lambda path: path.stat().st_mtime, default=None)
    return None if built is None else built.with_suffix("")


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["listed", "material_library", "material_listing"]

"""Document of gels, setups and distributions every host reads, and the grammar a look takes in it."""

from collections.abc import Mapping
from importlib.resources import files
import re
from typing import Any, Final, get_args

from expression.extra.result import catch
import msgspec

from rasm.records.faults import converted_value, Fault, Outcome, Reason
from rasm.records.names import label

# --- [VALUES] ---------------------------------------------------------------------------

LOOKS: Final = msgspec.json.decode(files().joinpath("reference_lighting.json").read_bytes(), type=dict[str, dict[str, dict[str, object]]])
_ABOUT: Final = frozenset({"base", "family", "name", "source", "synonyms", "title"})

# --- [OPERATIONS] -----------------------------------------------------------------------


def record(kind: type[msgspec.Struct], /) -> str:
    """Returns the native record a class mirrors."""
    return f"imaging_{re.sub(r'(?<=[a-z])(?=[A-Z])', '_', kind.__name__).lower()}"


def named_looks[T: msgspec.Struct](kind: type[T], /) -> dict[str, T]:
    """Returns the stock looks of a class by title, the first the usual one."""
    return {str(look.get("title", label(name))): msgspec.convert(_whole(kind, look), kind) for name, look in LOOKS[record(kind)].items()}


def usual[T: msgspec.Struct](kind: type[T], /) -> T:
    """Returns the first stock look of a class."""
    return next(iter(named_looks(kind).values()))


def read_look[T: msgspec.Struct](kind: type[T], look: object, /) -> Outcome[T]:
    """Reads a look a person or another host wrote, `ABSENT` fault for the name of an unknown one and `INVALID` for anything else no host knows."""
    return (
        catch(_whole, exception=KeyError)(kind, look)
        .map_error(lambda error: Fault.of(Reason.ABSENT, record(kind), member=error.args[0]))
        .bind(lambda whole: converted_value(kind, record(kind), whole))
    )


def _whole(kind: type[msgspec.Struct], look: object, /) -> dict[str, object]:
    """Lays a look over the one it stands on, each part in full. A name alone stands for the look of that name."""
    own = {str(key): value for key, value in look.items()} if isinstance(look, Mapping) else {"base": look}
    parts = {field.encode_name: _part(field.type) for field in msgspec.structs.fields(kind)}

    def filled(part: type[msgspec.Struct] | None, value: object) -> object:
        match part, value:
            case (None, _) | (_, None):
                return value
            case held, list():
                return [_whole(held, entry) for entry in value]
            case held, _:
                return _whole(held, value)

    under = _whole(kind, LOOKS[record(kind)][str(own["base"])]) if "base" in own else {}
    return under | {key: filled(parts.get(key), value) for key, value in own.items() if key not in _ABOUT}


def _part(form: Any, /) -> type[msgspec.Struct] | None:
    return form if isinstance(form, type) and issubclass(form, msgspec.Struct) else next((found for held in get_args(form) if (found := _part(held)) is not None), None)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()

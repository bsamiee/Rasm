"""Unicode joining types and groups from ArabicShaping.txt."""

from enum import StrEnum
from functools import partial
from urllib.parse import urlsplit
lazy import csv
lazy import hashlib
lazy from pathlib import Path
lazy import unicodedata

lazy from expression import Ok
lazy from expression.extra.result import catch
lazy import httpx2

lazy from rasm.records.faults import Fault, Outcome, Reason
lazy from rasm.records.files import atomic_write, read_bytes

# --- [TYPES] ----------------------------------------------------------------------------


class Joining(StrEnum):
    """Joining type, each value its UCD `Joining_Type` code."""

    DUAL = "D"
    RIGHT = "R"
    LEFT = "L"
    NONE = "U"
    CAUSING = "C"
    TRANSPARENT = "T"

    @classmethod
    def of(cls, joinings: Joinings, code: int, /) -> Joining:
        """Returns the joining type `ArabicShaping.txt` states, transparent for unlisted marks and format controls."""
        return listed[0] if (listed := joinings.get(code)) else cls.TRANSPARENT if unicodedata.category(chr(code)) in {"Mn", "Me", "Cf"} else cls.NONE


type Joinings = frozendict[int, tuple[Joining, str]]

# --- [OPERATIONS] -----------------------------------------------------------------------


def fetched(cache: Path, /) -> Outcome[Joinings]:
    """Reads the pinned `ArabicShaping.txt` a cache folder holds, downloading it where the folder lacks a copy matching its checksum.

    Returns:
        Ok(joining type and group of each listed code point), `FAILED` for a refused download, `OUTSIDE` for downloaded bytes of another checksum, `UNWRITABLE` for the cache.
    """
    source = "https://www.unicode.org/Public/18.0.0/ucd/ArabicShaping.txt"
    held = cache.joinpath(*urlsplit(source).path.split("/"))

    def verified(data: bytes, /) -> Outcome[bytes]:
        digest, pinned = hashlib.sha256(data).hexdigest(), "8ccde4ebd070500a68e8bcb9d5514522fb0bebe57b9ebad3ff925b8e1e669f83"
        return Ok(data).filter_with(lambda _: digest == pinned, lambda _: Fault.of(Reason.OUTSIDE, source, digest, member=f"SHA-256 {pinned}"))

    return (
        read_bytes(held)
        .bind(verified)
        .or_else_with(
            lambda _: (
                catch(lambda: httpx2.get(source, follow_redirects=True).raise_for_status().content, exception=httpx2.HTTPError)()
                .map_error(partial(Fault.of, Reason.FAILED, source))
                .bind(verified)
                .bind(lambda data: atomic_write(held, data).map(lambda _: data))
            )
        )
        .map(
            lambda data: frozendict({
                int(code, 16): (Joining(joining), group)
                for code, _, joining, group in csv.reader((line for line in data.decode().splitlines() if line.strip() if not line.startswith("#")), delimiter=";", skipinitialspace=True)
            })
        )
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Joining", "Joinings", "fetched"]

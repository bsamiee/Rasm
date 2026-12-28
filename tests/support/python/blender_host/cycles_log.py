"""Render times and device memory from what Cycles logs under `--log cycles,render`."""

from itertools import chain, pairwise
import re

import msgspec

# --- [VALUES] ---------------------------------------------------------------------------

_MESSAGE = re.compile(r"^[0-9:.]+ +(?:cycles|render) +\| (.*(?:\n +\|.*)*)", re.MULTILINE)
_MARGIN = re.compile(r"\n +\| ?")
_RENDER_TIME = "Render time (without synchronization): "
_SAMPLE_TIME = re.compile(r"(?:Path Tracing +[0-9.]+ +|Average time per sample: )([0-9.]+)")
_DEVICE_MEMORY = re.compile(r"\| Mem: ([0-9]+)M \|")

# --- [TYPES] ----------------------------------------------------------------------------


class CyclesMetrics(msgspec.Struct, frozen=True, kw_only=True):
    """Time of one view layer, with that of a sample of its last view and the most device memory its status rows state."""

    render_ns: int
    render_sample_ns: int | None = None
    render_peak_bytes: int | None = None


# --- [OPERATIONS] -----------------------------------------------------------------------


def parse_cycles_log(log: str, /) -> tuple[CyclesMetrics, ...]:
    """Read each view layer Cycles rendered to its end, whose render time is the last message about it."""
    messages = tuple(_MARGIN.sub("\n", message) for message in _MESSAGE.findall(log))
    ends = (at for at, message in enumerate(messages, start=1) if message.startswith(_RENDER_TIME))
    return tuple(chain.from_iterable(_rendered(messages[start:end]) for start, end in pairwise((0, *ends))))


def _rendered(messages: tuple[str, ...], /) -> tuple[CyclesMetrics, ...]:
    """Read one view layer from its last start on, or nothing where it was cancelled or failed."""
    layer = messages[max((at for at, message in enumerate(messages) if message.startswith("Start rendering: ")), default=0) :]
    states = tuple(message for message in layer if message.startswith("Fra: "))
    if "Rendering was canceled." in layer or not all(state.endswith("| Finished") for state in states[-1:]):
        return ()
    samples = _SAMPLE_TIME.findall(next((message for message in reversed(layer) if message.startswith("Full path tracing report:")), ""))
    return (
        CyclesMetrics(
            render_ns=round(float(layer[-1].removeprefix(_RENDER_TIME)) * 10**9),
            render_sample_ns=round(float(samples[-1]) * 10**9) if samples else None,
            render_peak_bytes=max((int(size) * 2**20 for state in states for size in _DEVICE_MEMORY.findall(state)), default=None),
        ),
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()

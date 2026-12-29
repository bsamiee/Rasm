"""Render times and device memory from what Cycles logs under `--log cycles,render`."""

from collections.abc import Iterator
import re
from typing import Self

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

    @classmethod
    def read(cls, log: str, /) -> Iterator[Self]:
        """Read each completed layer from its last start to its render time, dropping cancelled or failed work."""
        layer: list[str] = []
        for match in _MESSAGE.finditer(log):
            message = _MARGIN.sub("\n", match[1])
            if message.startswith("Start rendering: "):
                layer.clear()
            if not message.startswith(_RENDER_TIME):
                layer.append(message)
                continue
            states = tuple(line for line in layer if line.startswith("Fra: "))
            if "Rendering was canceled." not in layer and (not states or states[-1].endswith("| Finished")):
                samples = _SAMPLE_TIME.findall(next((line for line in reversed(layer) if line.startswith("Full path tracing report:")), ""))
                yield cls(
                    render_ns=round(float(message.removeprefix(_RENDER_TIME)) * 10**9),
                    render_sample_ns=round(float(samples[-1]) * 10**9) if samples else None,
                    render_peak_bytes=max((int(size) * 2**20 for state in states for size in _DEVICE_MEMORY.findall(state)), default=None),
                )
            layer.clear()


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()

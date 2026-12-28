"""Output of another program written to a log file, which a render waits for once the pipe between them is full."""

from contextlib import closing
from itertools import cycle, islice
from pathlib import Path

import msgspec

from rasm.telemetry.logs import relay_output
from rasm.telemetry.settings import LogSettings
from rasm.testing.bench import BenchmarkFixture, counted, digest_bytes, traced

# --- [VALUES] ---------------------------------------------------------------------------

_PRINTED = (
    (b"Fra:12 Mem:1.20M (Peak 1.31M) | Time:00:01.42 | Scene, ViewLayer | Sample 64/128\n", "Fra:12 Mem:1.20M (Peak 1.31M) | Time:00:01.42 | Scene, ViewLayer | Sample 64/128"),
    (b"\n", None),
    (b"  Synchronizing object | Cube.001  \r\n", "  Synchronizing object | Cube.001"),
    ("Saved: '/tmp/render/0012.exr' — نمای جنوبی\n".encode(), "Saved: '/tmp/render/0012.exr' — نمای جنوبی"),
    (b"Saved: '/tmp/render/\xff.exr'\n", repr(b"Saved: '/tmp/render/\xff.exr'")),
)

# --- [TYPES] ----------------------------------------------------------------------------


class _Line(msgspec.Struct, frozen=True):
    """Text of one log line."""

    body: str


# --- [BENCHMARKS] -----------------------------------------------------------------------


def test_output_relayed(benchmark: BenchmarkFixture, tmp_path: Path) -> None:
    """Writes 1,280 lines of Blender as entries of a rotated log file, blank ones left out and one that is no UTF-8 as its bytes."""
    lines = tuple(islice(cycle(_PRINTED), 1_280))
    printed, expected = tuple(line for line, _ in lines), tuple(text for _, text in lines if text is not None)

    def relayed(file: Path) -> tuple[str, ...]:
        with closing(LogSettings().handler(file, service="bench")) as handler:
            return tuple(relay_output(printed, handler, "blender"))

    def run() -> tuple[str, ...]:
        return relayed(tmp_path / "render.jsonl")

    assert benchmark(run) == relayed(tmp_path / "once.jsonl") == expected
    assert tuple(line.body for line in msgspec.json.Decoder(_Line).decode_lines((tmp_path / "once.jsonl").read_bytes())) == expected
    benchmark.extra_info |= {"digest": digest_bytes("\n".join(expected).encode()), **counted(run, calls=4), **traced(run)}

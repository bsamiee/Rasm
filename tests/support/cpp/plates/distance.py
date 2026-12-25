"""Compares the mean color of every preset drawn close, at arm's length and across a room, on the processor."""

from concurrent.futures import ProcessPoolExecutor, ThreadPoolExecutor
import ctypes
import json
import os
from pathlib import Path
import subprocess
import tempfile
from typing import NamedTuple

import numpy

ROOT = Path(__file__).resolve().parents[4]
BUILT = ROOT / ".artifacts/plates"
SOURCES = Path(os.environ.get("TREE", ROOT)) / "libs/cpp"
TEXELS = (0.25e-3, 1e-3, 4e-3)
ACROSS = 128
FIELD = 4.0
TOLERANCE = 0.03
CERTAIN = 4.0
BASE, CONDUCTOR, OPACITY, LANES = 0, 4, 23, 100


class Step(ctypes.Structure):
    _fields_ = [("form", ctypes.c_void_p), ("record", ctypes.c_void_p)]


class Reading(NamedTuple):
    name: str
    means: numpy.ndarray
    drift: float
    certain: bool

    @property
    def fails(self) -> bool:
        return not numpy.isfinite(self.drift) or (self.certain and self.drift > TOLERANCE)


def seen(library: ctypes.CDLL, stage: str, preset: str, points: numpy.ndarray, texel: float) -> numpy.ndarray:
    record = next(name for name in (f"{stage}_{preset}", f"material_{preset}") if hasattr(library, name))
    step = Step(ctypes.cast(getattr(library, f"formed_{stage}"), ctypes.c_void_p).value, ctypes.addressof(ctypes.c_char.in_dll(library, record)))
    states = ctypes.create_string_buffer(ctypes.c_uint.in_dll(library, "plate_state_size").value + 64)
    state = ctypes.c_void_p((ctypes.addressof(states) + 63) & ~63)
    corners = (points - 0.5 * texel).astype(numpy.float32)
    lanes = numpy.empty((len(points), LANES), numpy.float32)
    for at in range(len(points)):
        library.plate_row(
            ctypes.byref(step), 1, ctypes.c_void_p(corners.ctypes.data + at * corners.strides[0]), ctypes.c_float(texel), 1, 0, state, ctypes.c_void_p(lanes.ctypes.data + at * lanes.strides[0])
        )
    metal = lanes[:, CONDUCTOR + 3 : CONDUCTOR + 4]
    body = lanes[:, BASE : BASE + 3] * lanes[:, BASE + 3 : BASE + 4]
    return ((body * (1 - metal) + lanes[:, CONDUCTOR : CONDUCTOR + 3] * metal) * lanes[:, OPACITY : OPACITY + 1]).astype(numpy.float64)


def read(subject: tuple[str, str, float]) -> Reading:
    stage, preset, width = subject
    draw = numpy.random.default_rng(1)
    cells = numpy.stack(numpy.meshgrid(numpy.arange(ACROSS), numpy.arange(ACROSS)), -1).reshape(-1, 2)
    points = (cells + draw.random(cells.shape)) * (FIELD * width / ACROSS)
    colors = numpy.stack([seen(ctypes.CDLL(str(BUILT / "libplates.so")), stage, preset, points, texel) for texel in TEXELS])
    means = colors.mean(1)
    level = max(float(means.mean()), 1e-4)
    pairs = [colors[far] - colors[near] for near, far in ((0, 1), (1, 2), (0, 2))]
    moved = numpy.abs([pair.mean(0) for pair in pairs])
    doubt = numpy.array([pair.std(0) for pair in pairs]) / ACROSS
    return Reading(f"{stage}/{preset}", means, float(moved.max() / level), bool((moved > CERTAIN * doubt)[moved > TOLERANCE * level].any()))


def listed(unit: Path) -> list[dict]:
    with tempfile.TemporaryDirectory() as work:
        output = Path(work) / "listing.json"
        made = subprocess.run(["bash", str(SOURCES / "graphics/materials/listing.sh"), str(output), str(SOURCES), str(unit)], capture_output=True, text=True, check=False)
        return json.loads(output.read_text())["stages"] if made.returncode == 0 else [{"name": unit.parent.name, "width": 1.0, "surfaces": 1, "presets": [{"name": "unlisted"}]}]


def main() -> None:
    with ThreadPoolExecutor() as pool:
        stages = [stage for made in pool.map(listed, sorted(SOURCES.glob("graphics/materials/*/stages.metal"))) for stage in made]
    subjects = [(stage["name"], preset["name"], stage["width"]) for stage in stages if stage["surfaces"] == 1 for preset in stage["presets"]]
    library = ctypes.CDLL(str(BUILT / "libplates.so"))
    absent = sorted({stage for stage, _, _ in subjects if not hasattr(library, f"formed_{stage}")})
    with ProcessPoolExecutor() as pool:
        readings = sorted(pool.map(read, [subject for subject in subjects if subject[0] not in absent]), key=lambda reading: -numpy.nan_to_num(reading.drift, nan=numpy.inf))
    failing = [reading for reading in readings if reading.fails]
    for reading in readings:
        print(f"{'MOVES' if reading.fails else 'holds'} {100 * reading.drift:6.1f}% {reading.name:52} {' '.join('/'.join(f'{value:.3f}' for value in mean) for mean in reading.means)}")
    if failing or absent:
        raise SystemExit(f"{len(failing)} of {len(readings)} presets change their mean color with distance. Not built: {', '.join(absent) or 'none'}")


main()

"""Draws chains of material stages on the processor, whole and close, beside their references."""

import ctypes
import json
import os
from collections.abc import Iterator
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import subprocess
import sys
import time

import numpy

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[3]
BUILT = ROOT / ".artifacts/plates"
ROWS = 25


class Step(ctypes.Structure):
    _fields_ = [("form", ctypes.c_void_p), ("record", ctypes.c_void_p)]


def rows_of(library: ctypes.CDLL, chain: str, extent: float, side: int, origin: tuple[float, float] = (0.0, 0.0)) -> numpy.ndarray:
    pairs = [part.split("/") for part in chain.split("+")]
    address = lambda name: ctypes.addressof(ctypes.c_char.in_dll(library, name))
    steps = (Step * len(pairs))(*(Step(ctypes.cast(getattr(library, f"formed_{stage}"), ctypes.c_void_p).value, address(f"{stage}_{preset}")) for stage, preset in pairs))
    held = numpy.empty((ROWS, side, side, 4), numpy.float32)
    corner = (ctypes.c_float * 2)(*origin)
    size = ctypes.c_uint.in_dll(library, "plate_state_size").value

    def drawn(y: int) -> None:
        states = ctypes.create_string_buffer(size * side + 64)
        start = (ctypes.addressof(states) + 63) & ~63
        library.plate_row(steps, len(pairs), corner, ctypes.c_float(extent / side), side, y, ctypes.c_void_p(start), held.ctypes.data_as(ctypes.c_void_p))

    with ThreadPoolExecutor(os.cpu_count()) as pool:
        list(pool.map(drawn, range(side)))
    return held


def faults(channels: list[dict], rows: numpy.ndarray) -> Iterator[str]:
    flat = rows.transpose(0, 3, 1, 2).reshape(ROWS * 4, -1)
    for channel in channels:
        if channel["derived"]:
            continue
        values = flat[channel["property"] : channel["property"] + channel["lanes"]]
        bad = ~numpy.isfinite(values)
        if bad.any():
            yield f"{channel['name']}: {int(bad.sum())} values are not finite"
            continue
        least, most = channel.get("least"), channel.get("most")
        low, high = float(values.min()), float(values.max())
        if (least is not None and low < least - 1e-5) or (most is not None and high > most + 1e-5):
            yield f"{channel['name']}: {low:.4g} to {high:.4g} leaves {least} to {most}"
    seen = flat[0:3] * flat[3] * (1 - flat[7]) + flat[4:7] * flat[7]
    light = 0.2126 * seen[0] + 0.7152 * seen[1] + 0.0722 * seen[2]
    if light.mean() < 0.004 and flat[27].max() == 0 and flat[39].max() == 0:
        yield f"black: mean reflectance {light.mean():.4f}"
    if light.std() < 1e-4 and numpy.ptp(flat[72]) < 1e-7:
        yield f"flat: one color {light.mean():.3f} and {1e6 * numpy.ptp(flat[72]):.2f} um of relief"


def measured(rows: numpy.ndarray) -> dict[str, numpy.ndarray]:
    metal = rows[1, ..., 3:]
    color = (1 - metal) * rows[0, ..., :3] * rows[0, ..., 3:] + metal * rows[1, ..., :3]
    return {"color": color.astype(numpy.float16), "metalness": metal[..., 0].astype(numpy.float16), "roughness": rows[4, ..., 0].astype(numpy.float16), "height": rows[18, ..., 0], "slope": rows[18, ..., 1:3].astype(numpy.float16)}


def main(jobs: Path) -> None:
    work = jobs.parent
    subjects = json.loads(jobs.read_text())
    library = ctypes.CDLL(str(BUILT / "libplates.so"))
    channels = json.loads((BUILT / "channels.json").read_text())["channels"]
    ready, missing = [], []
    for subject in subjects:
        name, chain, extent, close, side = subject["name"], subject["chain"], subject["size"], subject["close"], subject.get("side", 1024)
        try:
            planes = {view: rows_of(library, chain, width, side, origin) for view, width, origin in (("whole", extent, (0.0, 0.0)), ("close", close, (0.31 * extent, 0.37 * extent)))}
        except (AttributeError, ValueError) as error:
            missing.append(name)
            print(f"{name}: MISSING {error}", flush=True)
            continue
        found = [f"{view}: {fault}" for view, rows in planes.items() for fault in faults(channels, rows)]
        height = planes["whole"][18, ..., 0]
        print(f"[{time.perf_counter():.0f}s] {name}: {'; '.join(found) or 'sound'}. Relief {1e6 * numpy.ptp(height):.0f} um whole, {1e6 * numpy.ptp(planes['close'][18, ..., 0]):.0f} um close", flush=True)
        if any("not finite" in fault for fault in found):
            missing.append(name)
            continue
        for view, rows in planes.items():
            numpy.save(work / f"{name}-{view}.npy", rows)
        if os.environ.get("PLANES"):
            numpy.savez_compressed(work / f"{name}.npz", **{f"{view}_{key}": value for view, rows in planes.items() for key, value in measured(rows).items()}, whole_m=extent, close_m=close)
        ready.append({**subject, "faults": found})
    jobs.write_text(json.dumps(ready))
    if ready:
        subprocess.run([os.environ["BLENDER_BIN"], "-b", "--factory-startup", "--python-exit-code", "1", "--python", str(HERE / "scene.py"), "--", str(jobs)], check=True)
    if missing:
        raise SystemExit(f"Not drawn: {', '.join(missing)}")


main(Path(sys.argv[1]).resolve())

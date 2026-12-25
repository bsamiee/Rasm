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


class Step(ctypes.Structure):
    _fields_ = [("form", ctypes.c_void_p), ("record", ctypes.c_void_p)]


def rows_of(library: ctypes.CDLL, chain: str, extent: float, side: int, origin: tuple[float, float] = (0.0, 0.0), records: list[str] | None = None) -> numpy.ndarray:
    pairs = [part.split("/") for part in chain.split("+")]
    address = lambda name: ctypes.addressof(ctypes.c_char.in_dll(library, name))
    steps = (Step * len(pairs))(*(Step(ctypes.cast(getattr(library, f"formed_{stage}"), ctypes.c_void_p).value, address(record)) for (stage, _), record in zip(pairs, records or [f"{stage}_{preset}" for stage, preset in pairs], strict=True)))
    held = numpy.empty((ctypes.c_uint.in_dll(library, "plate_texel_rows").value, side, side, 4), numpy.float32)
    corner = (ctypes.c_float * 2)(*origin)
    size = ctypes.c_uint.in_dll(library, "plate_state_size").value

    def drawn(y: int) -> None:
        states = ctypes.create_string_buffer(size * side + 64)
        start = (ctypes.addressof(states) + 63) & ~63
        library.plate_row(steps, len(pairs), corner, ctypes.c_float(extent / side), side, y, ctypes.c_void_p(start), held.ctypes.data_as(ctypes.c_void_p))

    with ThreadPoolExecutor(os.cpu_count()) as pool:
        list(pool.map(drawn, range(side)))
    return held


def faults(channels: list[dict], rows: numpy.ndarray, width: float) -> Iterator[str]:
    flat = rows.transpose(0, 3, 1, 2).reshape(4 * len(rows), -1)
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
    if numpy.ptp(flat[72]) > width:
        yield f"relief: {numpy.ptp(flat[72]):.4g} m over a width of {width:g} m"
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
    work, began = jobs.parent, time.perf_counter()
    library = ctypes.CDLL(str(BUILT / "libplates.so"))
    channels = json.loads((BUILT / "channels.json").read_text())["channels"]
    ready, refused = [], []
    for subject in json.loads(jobs.read_text()):
        name, chain, extent, close, side = subject["name"], subject["chain"], subject["size"], subject["close"], subject.get("side", 1024)
        try:
            planes = {view: rows_of(library, chain, width, 2 * side if width >= 1.0 else side, origin, subject.get("records")) for view, width, origin in (("whole", extent, (0.0, 0.0)), ("close", close, (0.31 * extent, 0.37 * extent)))}
        except (AttributeError, ValueError) as error:
            refused.append(name)
            print(f"{name}: MISSING {str(error).rsplit(':', 1)[-1].strip()}", flush=True)
            continue
        found = [f"{view}: {fault}" for view, rows in planes.items() for fault in faults(channels, rows, extent if view == "whole" else close)]
        relief = {view: round(1e6 * float(numpy.ptp(rows[18, ..., 0])), 1) for view, rows in planes.items()}
        print(f"[{time.perf_counter() - began:.0f}s] {name}: {'; '.join(found) or 'sound'}. Relief {relief['whole']:.0f} um whole, {relief['close']:.0f} um close", flush=True)
        print("FACTS " + json.dumps({"name": name, "chain": chain, "size": extent, "close": close, "faults": found, "relief_um": {view: value if numpy.isfinite(value) else None for view, value in relief.items()}}), flush=True)
        if any("not finite" in fault or ": relief" in fault for fault in found):
            refused.append(name)
            continue
        for view, rows in planes.items():
            numpy.save(work / f"{name}-{view}.npy", rows)
        if subject.get("planes"):
            numpy.savez_compressed(work / f"{name}-planes.npz", **{f"{view}_{key}": value for view, rows in planes.items() for key, value in measured(rows).items()}, whole_m=extent, close_m=close)
            print(f"DRAWN {name}-planes", flush=True)
        ready.append(subject)
    jobs.write_text(json.dumps(ready))
    status = subprocess.run([os.environ["BLENDER_BIN"], "-b", "--factory-startup", "--python-exit-code", "1", "--python", str(HERE / "scene.py"), "--", str(jobs)], check=False).returncode if ready else 0
    if refused or status:
        raise SystemExit(f"Not drawn: {', '.join(refused) or 'see FAILED above'}")


main(Path(sys.argv[1]).resolve())

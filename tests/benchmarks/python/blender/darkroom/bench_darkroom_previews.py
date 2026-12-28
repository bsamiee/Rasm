"""Find the pictures Darkroom's look browser still lacks, as each change of the scene asks for while it is open."""

from functools import partial

import bpy

from rasm.addons.addon import Addon
from rasm.blender_host.plugin import Extension
from rasm.compositing.previews.effects import schedule_tiles
from rasm.datablocks.rna.writes import write
from rasm.testing.bench import BenchmarkFixture, digest_bytes
from rasm.testing.outcomes import settled

# --- [BENCHMARKS] -----------------------------------------------------------------------


def test_cached_look_browser_opened(benchmark: BenchmarkFixture, extension: Extension, addon: Addon, camera_scene: bpy.types.Scene) -> None:
    """Asks for the tile of every look, two of them drawn, and plans one picture for each of the others."""
    chain = extension.module("catalog").effect_chain
    looks, asked = chain.stack_editor.looks, partial(chain.tiles.icon, addon, camera_scene)
    planned = partial(extension.vendored(schedule_tiles), chain.tiles, addon)
    settled(write(camera_scene, {"render.engine": "CYCLES", "cycles.preview_samples": 4}))
    for name, look in looks.items():
        asked(name, look)
    drawn = settled(planned())[:2]
    for job in drawn:
        settled(job.run())
    held = {job.place[-1] for job in drawn}
    assert all(asked(name, looks[name]).is_some() for name in held)

    jobs = settled(benchmark(planned))
    assert sorted(job.place[-1] for job in jobs) == sorted(looks.keys() - held)
    assert len({job.key for job in jobs}) == len(jobs)
    benchmark.extra_info["digest"] = digest_bytes(repr(sorted(looks)).encode())

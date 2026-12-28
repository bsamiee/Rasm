"""Schedule missing icon previews when reopening the Darkroom look browser."""

from functools import partial

import bpy
from rasm.editors.resources.previews import PreviewKey

from rasm.addons.lifecycle.identity import Identity
from rasm.blender_host.plugin import Installed
from rasm.blender_host.sampling import preview_sampler
from rasm.datablocks.ids.references import IdReference
from rasm.datablocks.rna.writes import assigned
from rasm.testing.bench import BenchmarkFixture, digest_bytes
from rasm.testing.outcomes import settled

# --- [BENCHMARKS] -----------------------------------------------------------------------


def test_cached_look_browser_opened(benchmark: BenchmarkFixture, installed: Installed, identity: Identity, camera_scene: bpy.types.Scene) -> None:
    """Measure one live look-catalog feed after a few previews have finished."""
    catalog = installed("catalog").effect_chain
    tiles = catalog.tiles
    looks = catalog.stack_editor.looks
    handle = installed.symbol(IdReference).of(camera_scene)
    previews = installed(PreviewKey.__module__)
    native = previews.PREVIEWS[identity]
    size = bpy.app.render_preview_size
    request = partial(tiles.icon, identity, camera_scene)
    pending = partial(tiles.jobs, identity, bpy.context)
    settled(assigned(camera_scene, {("render", "engine"): "CYCLES", ("cycles", "preview_samples"): 4}))
    camera_scene.render.threads_mode = "FIXED"
    camera_scene.render.threads = 1

    try:
        with preview_sampler(identity, camera_scene, preview=tiles.preview):
            for name, look in looks.items():
                request(name, look)
            warm = settled(pending())[:2]
            for job in warm:
                settled(job.run())
            existing = set(looks).intersection(job.place[2] for job in warm)
            assert len(existing) == 2
            assert all(request(name, looks[name]).is_some() for name in existing)

            jobs = settled(benchmark(pending))
            expected = set(looks) - existing
            assert len(jobs) == len(expected)
            assert {(job.place[0], job.place[2]) for job in jobs} == {(handle, name) for name in expected}
            assert len({job.key for job in jobs}) == len(expected)
            assert all(isinstance(job.key, previews.PreviewKey) and job.key.side == size for job in jobs)
            benchmark.extra_info["digest"] = digest_bytes(repr((size, sorted(expected))).encode())
    finally:
        tiles.states[identity].pop(handle, None)
        for name in looks:
            settled(native.dropped((tiles.states, (handle, name))))

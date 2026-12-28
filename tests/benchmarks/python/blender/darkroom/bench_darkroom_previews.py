"""Plan the pictures of Darkroom's look browser, as each change of the scene asks for while it is open."""

from functools import partial

import bpy

from rasm.addons.addon import Addon
from rasm.blender_host.plugin import Extension
from rasm.datablocks.rna.writes import write
from rasm.testing.bench import BenchmarkFixture, digest_bytes
from rasm.testing.outcomes import settled

# --- [BENCHMARKS] -----------------------------------------------------------------------


def test_cached_look_browser_opened(benchmark: BenchmarkFixture, extension: Extension, addon: Addon, camera_scene: bpy.types.Scene) -> None:
    """Asks for the tile of every look, and plans one picture for each."""
    chain = extension.module("catalog").effect_chain
    looks, asked = chain.stack_editor.looks, partial(chain.tiles.icon, addon, camera_scene)
    planned = partial(chain.tiles.wanted, addon, bpy.context)
    settled(write(camera_scene, {"render.engine": "CYCLES", "cycles.preview_samples": 4}))
    for name, look in looks.items():
        asked(name, look)

    requests = settled(benchmark(planned))
    assert sorted(place[-1] for place in requests) == sorted(looks)
    assert len({request.key for request in requests.values()}) == len(requests)
    benchmark.extra_info["digest"] = digest_bytes(repr(sorted(looks)).encode())

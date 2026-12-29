"""Plan the pictures of Darkroom's look browser, as each change of the scene asks for while it is open."""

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
    looks = chain.stack_editor.looks
    settled(write(camera_scene, {"render.engine": "CYCLES", "cycles.preview_samples": 4}))
    for name, look in looks.items():
        chain.tiles.icon(addon, camera_scene, name, look)

    requests = settled(benchmark(chain.tiles.wanted, addon, bpy.context))
    expected = sorted(looks)
    assert sorted(place[-1] for place in requests) == expected
    assert len({request.key for request in requests.values()}) == len(requests)
    benchmark.extra_info["digest"] = digest_bytes(repr(expected).encode())

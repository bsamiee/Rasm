"""Whole-effect and input locks persisted with a Blender scene."""

import bpy

from rasm.addons.lifecycle.identity import Identity
from rasm.blender_host.plugin import BlendFile
from rasm.render_sessions.setups.locks import ENTRY_LOCKS
from rasm.testing.outcomes import settled

# --- [TESTS] ----------------------------------------------------------------------------


def test_unlocking_reopened_effect_preserves_individual_inputs(identity: Identity, scene: bpy.types.Scene, blend_file: BlendFile) -> None:
    """Removing a whole-effect lock leaves the input that was locked before it in place."""
    store = ENTRY_LOCKS.stored(identity)
    prior = settled(ENTRY_LOCKS.read(identity, scene)).toggled("Exposure", ("gain",))
    settled(store.write(scene, prior.toggled("Exposure", ())))
    blend_file.save()

    reopened = blend_file.open()
    loaded = settled(ENTRY_LOCKS.read(identity, reopened))
    assert loaded.of("Exposure") == {(), ("gain",)}
    settled(store.write(reopened, loaded.toggled("Exposure", ())))
    assert settled(ENTRY_LOCKS.read(identity, reopened)).of("Exposure") == {("gain",)}

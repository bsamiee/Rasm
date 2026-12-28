"""Object identity in saved records."""

import bpy
from expression import NOTHING, Some
import msgspec

from rasm.addons.lifecycle.identity import Identity
from rasm.blender_host.plugin import BlendFile
from rasm.datablocks.snapshots.storage import RecordProperty
from rasm.testing.outcomes import settled

# --- [FIXTURES] -------------------------------------------------------------------------


class Selection(msgspec.Struct, frozen=True, kw_only=True):
    """A named reference to an optional scene object."""

    label: str
    target: bpy.types.Object | None = None


# --- [TESTS] ----------------------------------------------------------------------------


def test_stored_object_reference_survives_rename_and_blend_reload(identity: Identity, scene: bpy.types.Scene, blend_file: BlendFile) -> None:
    """Follow the saved object when its name changes before saving."""
    store = RecordProperty.of(identity.manifest.id, "selection", msgspec.msgpack.Decoder(Selection))
    target = bpy.data.objects.new("OriginalTarget", None)
    scene.collection.objects.link(target)

    settled(store.write(scene, Selection(label="live", target=target)))
    original_name = target.name
    target.name = "RenamedTarget"
    decoy = bpy.data.objects.new(original_name, None)
    scene.collection.objects.link(decoy)
    after_rename = settled(store.read(scene))
    assert after_rename == Some(Selection(label="live", target=target))

    reloaded_scene = blend_file.reload()
    reloaded_target = bpy.data.objects["RenamedTarget"]
    after_reload = settled(store.read(reloaded_scene))
    assert after_reload == Some(Selection(label="live", target=reloaded_target))
    assert bpy.data.objects[original_name] != reloaded_target

    settled(store.remove(reloaded_scene))
    assert settled(store.read(reloaded_scene)) == NOTHING

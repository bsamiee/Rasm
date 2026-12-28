"""Reference lights that go from host to host as files, and rigs placed over settings that no longer read."""

from contextlib import ExitStack
from pathlib import Path

import bpy
import msgspec
import pytest

from rasm.addons.addon import Addon
from rasm.blender_host.addons import Registered
from rasm.datablocks.snapshots.storage import RecordProperty
from rasm.lighting_design.references.presets import read_setup, REFERENCES
from rasm.lights.panels.rig_controls import LightRig, REFERENCE_SETUPS, rig_state, RigState
from rasm.lights.placement import RIG_EMPTY, RIG_LIGHTS
from rasm.records.faults import Reason
from rasm.testing.outcomes import refused, settled

# --- [OPERATIONS] -----------------------------------------------------------------------


def _placed(addon: Addon) -> bpy.types.Object:
    rig = RIG_EMPTY.find(addon.manifest.id, source=bpy.data.objects["Box"]).to_optional()
    assert rig is not None
    return rig


# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture
def addon(registered: Registered, scene: bpy.types.Scene) -> Addon:
    """Register the rig controls over a file whose active object is a box."""
    mesh = bpy.data.meshes.new("Box")
    mesh.from_pydata([(x, y, z) for x in (-1.0, 1.0) for y in (-1.0, 1.0) for z in (0.0, 2.0)], (), ())
    box = bpy.data.objects.new("Box", mesh)
    scene.collection.objects.link(box)
    scene.view_layers[0].objects.active = box
    return registered((LightRig(),))


# --- [TESTS] ----------------------------------------------------------------------------


def test_reference_lights_leave_and_arrive_as_files(addon: Addon, tmp_path: Path) -> None:
    """Write a stock setup to a file any host reads, and light a rig by one a person wrote."""
    commands = getattr(bpy.ops, addon.manifest.id)
    assert commands.rig_place() == {"FINISHED"}
    assert commands.export_reference_lighting(preset="Teal & Orange", filepath=str(tmp_path / "Evening.json")) == {"FINISHED"}
    assert settled(read_setup(tmp_path / "Evening.json")) == ("Evening", REFERENCES["Teal & Orange"][1])

    by_hand, saved = tmp_path / "Porch.json", REFERENCE_SETUPS.preset.folder(addon) / "Porch.json"
    by_hand.write_text('{"tint": "cool", "level": 0.1, "rim": {"base": "edge", "amount": 0.25}}', encoding="utf-8")
    with ExitStack() as cleanup:
        cleanup.callback(saved.unlink, missing_ok=True)
        assert commands.import_reference_lighting(filepath=str(by_hand)) == {"FINISHED"}
        assert commands.apply_reference_lighting(preset="Porch") == {"FINISHED"}
    assert settled(rig_state(addon, _placed(addon))).reference == settled(read_setup(by_hand))[1]


def test_placing_a_rig_again_replaces_settings_that_no_longer_read(addon: Addon) -> None:
    """Start from the default settings, as a person has no other way to see that the rig must go first."""
    commands = getattr(bpy.ops, addon.manifest.id)
    assert commands.rig_place() == {"FINISHED"}
    rig = _placed(addon)
    settled(RecordProperty.of(addon.manifest.id, "rig_state", msgspec.msgpack.Decoder(dict[str, int])).write(rig, {"rig": 3}))
    refused(rig_state(addon, rig), Reason.OUTSIDE)

    assert commands.rig_place() == {"FINISHED"}

    assert _placed(addon) == rig
    assert settled(rig_state(addon, rig)) == RigState()
    assert tuple(RIG_LIGHTS.blocks(addon.manifest.id, source=rig))

"""Reference lights a person makes from a picture, saves and shares, and rigs placed over settings that no longer read."""

from pathlib import Path

import bpy
from expression import Some
import msgspec
import numpy
import pytest

from rasm.addons.addon import Addon
from rasm.blender_host.addons import Registered
from rasm.datablocks.snapshots.storage import RecordProperty
from rasm.lighting_design.references.presets import read_setup, REFERENCES
from rasm.lighting_design.references.setups import ReferenceLighting
from rasm.lights.panels.rig_controls import LightRig, REFERENCE_IMAGE, REFERENCE_SETUPS
from rasm.lights.panels.rig_settings import RIG_SETTINGS, rig_state, RigState
from rasm.lights.placement import RIG_EMPTY, RIG_LIGHTS
from rasm.records.faults import Reason
from rasm.testing.outcomes import refused, settled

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


def test_a_photograph_on_a_rig_becomes_its_reference(addon: Addon) -> None:
    """Find the window of a room in a picture Blender stores bottom row first, and show the setup in place of the picture."""
    commands = getattr(bpy.ops, addon.manifest.id)
    assert commands.rig_place() == {"FINISHED"}
    rig = _placed(addon)
    x, y = numpy.meshgrid((2.0 * numpy.arange(96) + 1.0) / 96.0 - 1.0, 1.0 - (2.0 * numpy.arange(64) + 1.0) / 64.0)
    glow = 0.05 + numpy.exp(-2.0 * (numpy.square(x + 0.5) + numpy.square(y - 0.45)))
    room = bpy.data.images.new("Room", 96, 64, float_buffer=True)
    room.pixels.foreach_set(numpy.stack((glow, 0.8 * glow, 0.5 * glow, numpy.ones_like(glow)), axis=2)[::-1].astype(numpy.float32).ravel())
    settings = settled(RIG_SETTINGS.read(addon, rig))
    settings.reference = room

    assert commands.rig_reference_photograph(lamps=1) == {"FINISHED"}

    (window,) = _reference(addon).highlights
    assert window.center == pytest.approx((-0.5, 0.45), abs=0.1)
    assert window.gel.color == pytest.approx((1.0, 0.8, 0.5), abs=0.03)
    shown = settings.reference
    assert shown is not None
    assert REFERENCE_IMAGE.tag(addon.manifest.id, shown).is_some()


def test_a_saved_setup_stands_beside_the_stock_ones_and_leaves_as_a_file(addon: Addon, tmp_path: Path) -> None:
    """Keep the title of a stock setup, write a saved one for another host, and take in one a person wrote by hand."""
    commands = getattr(bpy.ops, addon.manifest.id)
    assert commands.rig_place() == {"FINISHED"}
    folder = REFERENCE_SETUPS.preset.folder(addon)
    by_hand = tmp_path / "Porch.json"
    by_hand.write_text('{"tint": "cool", "level": 0.1, "rim": {"base": "edge", "amount": 0.25}}', encoding="utf-8")
    try:
        assert commands.apply_reference_lighting(preset="Teal & Orange") == {"FINISHED"}
        assert _reference(addon) == REFERENCES["Teal & Orange"][1]
        assert commands.save_reference_lighting(name="Evening") == {"FINISHED"}
        assert commands.export_reference_lighting(preset="Evening", filepath=str(tmp_path / "Evening.json")) == {"FINISHED"}
        assert settled(read_setup(tmp_path / "Evening.json")) == ("Evening", REFERENCES["Teal & Orange"][1])

        assert commands.import_reference_lighting(filepath=str(by_hand)) == {"FINISHED"}
        assert commands.apply_reference_lighting(preset="Porch") == {"FINISHED"}
        assert _reference(addon) == settled(read_setup(by_hand))[1]
        titles = tuple(entry[1] for entry, _, _ in REFERENCE_SETUPS.entries(addon))
        assert titles == (*REFERENCES, "Evening", "Porch")
    finally:
        for name in ("Evening", "Porch"):
            (folder / f"{name}.json").unlink(missing_ok=True)


def test_placing_a_rig_again_replaces_settings_that_no_longer_read(addon: Addon) -> None:
    """Start from the default settings, as a person has no other way to see that the rig must go first."""
    commands = getattr(bpy.ops, addon.manifest.id)
    assert commands.rig_place() == {"FINISHED"}
    rig = _placed(addon)
    settled(RecordProperty.of(addon.manifest.id, "rig_state", msgspec.msgpack.Decoder(dict[str, int])).write(rig, {"rig": 3}))
    refused(rig_state(addon, rig), Reason.OUTSIDE)

    assert commands.rig_place() == {"FINISHED"}

    assert _placed(addon) == rig
    assert settled(rig_state(addon, rig))[1] == RigState()
    assert tuple(RIG_LIGHTS.blocks(addon.manifest.id, source=rig))


# --- [OPERATIONS] -----------------------------------------------------------------------


def _placed(addon: Addon) -> bpy.types.Object:
    rig = RIG_EMPTY.find(addon.manifest.id, source=Some(bpy.data.objects["Box"])).to_optional()
    assert rig is not None
    return rig


def _reference(addon: Addon) -> ReferenceLighting:
    return settled(rig_state(addon, _placed(addon)))[1].reference

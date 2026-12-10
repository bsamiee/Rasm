"""Settings (`Stored` MsgPack Ext 0 live ID pointers across rename & reload, `TextRecord`, `Preset` layering & no-clobber), files (`UserLibrary`, `relinked` inverse map, `bundled`), and UI logic (`Metrics`, `Theme`, `interface_theme` contrast solver, `Keymap` macOS mirroring)."""

from pathlib import Path
import sys
from typing import Annotated

import bpy
from expression import NOTHING, Ok, Some
import msgspec
import pytest
from rasm_blender_testing.plugin import Registered

from rasm_extension.commands import Answer, Button, Call, Chord, Done, Empty, Keymap, Operator, Placement
from rasm_extension.commands.keymaps import nesting, resolved
from rasm_extension.data import Identity
from rasm_extension.files import bundled, Rebased, relinked, UserLibrary
from rasm_extension.settings import Preset, Stored, TextRecord
from rasm_extension.ui import Adjust, Legible, Metrics, Mix, Spacing, Theme
from rasm_records import Outcome, Reason
from rasm_testing import refused, settled

# --- [MODELS] ---------------------------------------------------------------------------


class _PointerPayload(msgspec.Struct, frozen=True, kw_only=True):
    """Record carrying a live Blender ID pointer serialized through MsgPack Ext 0."""

    label: str
    target: bpy.types.Object | None = None


class _SamplePreset(msgspec.Struct, frozen=True, kw_only=True):
    """Typed preset record."""

    gain: float = 1.0
    name: str = "default"


class _NotesGroup(bpy.types.PropertyGroup):
    """TextRecord property group."""

    note: Annotated[str, bpy.props.StringProperty(default="seed")]


# --- [OPERATIONS] -----------------------------------------------------------------------


def test_stored_msgpack_ext0_id_pointer_survives_rename_and_blend_reload(identity: Identity, scene: bpy.types.Scene, tmp_path: Path) -> None:
    """`Stored` encodes live `bpy.types.ID` pointers via MsgPack Ext 0 so pointers survive block renames and `.blend` save/reopen."""
    store = Stored.keyed(identity, "ext0_probe", msgspec.msgpack.Decoder(_PointerPayload))
    target = bpy.data.objects.new("OriginalTarget", None)
    scene.collection.objects.link(target)

    settled(store.write(scene, _PointerPayload(label="live", target=target)))
    target.name = "RenamedTarget"
    after_rename = settled(store.read(scene))
    assert after_rename == Some(_PointerPayload(label="live", target=target))

    blend = tmp_path / "ext0_pointer.blend"
    assert bpy.ops.wm.save_as_mainfile(filepath=str(blend)) == {"FINISHED"}
    assert bpy.ops.wm.open_mainfile(filepath=str(blend)) == {"FINISHED"}

    reloaded_scene = bpy.context.scene
    assert reloaded_scene is not None
    reloaded_target = bpy.data.objects["RenamedTarget"]
    after_reload = settled(store.read(reloaded_scene))
    assert after_reload == Some(_PointerPayload(label="live", target=reloaded_target))

    settled(store.removed(reloaded_scene))
    assert settled(store.read(reloaded_scene)) == NOTHING


def test_text_record_and_preset_stock_user_layering_and_no_clobber(registered: Registered, identity: Identity) -> None:
    """`TextRecord` stores state in `bpy.data.texts` and `Preset` layers user files over stock records while refusing overwrites via `no_clobber_move`."""
    text_rec = TextRecord(key="probe_text_rec", form=_NotesGroup)
    active = registered((text_rec,))
    assert bpy.context.window_manager is not None
    attached = settled(text_rec.attachment.bound(active))
    attached.struct(bpy.context.window_manager).note = "updated"
    assert attached.struct(bpy.context.window_manager).note == "updated"

    preset = Preset(key="probe_preset", decoder=msgspec.json.Decoder(_SamplePreset), stock={"warm": _SamplePreset(gain=1.2, name="warm"), "cool": _SamplePreset(gain=0.8, name="cool")})
    assert list(preset.listed(identity)) == ["warm", "cool"]
    assert settled(preset.loaded(identity, "warm")) == _SamplePreset(gain=1.2, name="warm")

    saved_path = settled(preset.saved(identity, "Warm", _SamplePreset(gain=2.5, name="user_warm")))
    try:
        assert preset.owned(identity, saved_path) is True
        assert settled(preset.loaded(identity, saved_path.stem)) == _SamplePreset(gain=2.5, name="user_warm")
        refused(preset.saved(identity, "Warm", _SamplePreset(gain=3.0, name="dup")), Reason.UNWRITABLE)

        renamed = settled(preset.renamed(saved_path, "Custom"))
        assert renamed.exists()
        assert not saved_path.exists()
        saved_path = renamed
        refused(preset.loaded(identity, "no_such_preset"), Reason.ABSENT)
    finally:
        saved_path.unlink(missing_ok=True)


def test_files_user_library_relinked_inverse_and_bundled_absent(registered: Registered, identity: Identity, tmp_path: Path) -> None:
    """`UserLibrary` acquires/removes a preferences asset library row, `relinked` returns an exact inverse restore map, and `bundled` refuses missing assets."""
    lib = UserLibrary(title="Probe Assets", folder="probe_assets")
    active = registered((lib,))
    assert bpy.context.preferences is not None
    expected_dir = lib.located(active)
    assert any(Path(row.path) == expected_dir for row in bpy.context.preferences.filepaths.asset_libraries)
    assert expected_dir.is_dir()

    src_dir = tmp_path / "src_tex"
    dst_dir = tmp_path / "dst_tex"
    src_dir.mkdir()
    dst_dir.mkdir()
    tex_file = src_dir / "albedo.png"
    tex_file.write_bytes(b"placeholder")
    img = bpy.data.images.new("RelinkImg", width=2, height=2)
    img.source = "FILE"
    img.filepath = str(tex_file)

    inverse = relinked(Rebased(source=src_dir, target=dst_dir))
    assert Path(img.filepath) == dst_dir / "albedo.png"
    assert inverse

    relinked(inverse)
    assert Path(img.filepath) == tex_file

    refused(bundled(bpy.types.NodeTree, "NoSuchBundledAssetXYZ_9999"), Reason.ABSENT)
    assert identity.package == active.package


def test_ui_metrics_theme_interface_steps_and_keymap_macos_mirroring(registered: Registered) -> None:
    """`Metrics.read` falls back to `view.ui_scale` headless, `Theme` resolves editor colors, `interface_theme` step records validate, and `Keymap` mirrors Ctrl as Cmd on macOS."""
    metrics = Metrics.read()
    assert metrics.scale > 0.0
    assert metrics.pixel_size >= 1
    assert metrics.unit >= 18
    assert metrics.header > metrics.unit
    assert metrics.spaced(Spacing.COLUMN) > 0
    assert metrics.checker().cell >= 1

    theme = Theme(space="VIEW_3D", region="UI", preferences=metrics.preferences)
    assert len(theme.text) == 4
    assert len(theme.back) == 4

    assert Legible(colors=("#111111",), ratio=4.5).ratio == pytest.approx(4.5)
    assert Adjust(channel="oklch.l", factor=1.1).factor == pytest.approx(1.1)
    assert Mix(colors=("#ffffff",), amount=0.25).amount == pytest.approx(0.25)

    @Operator.of(Empty)
    def _km_op(_call: Call[Empty]) -> Outcome[Answer]:
        return Ok(Done())

    km = Keymap(keymap="3D View", bindings=((Chord(type="K", ctrl=1), Placement(_km_op)), (Chord(type=Button.SELECT), Placement(_km_op))))
    active = registered((_km_op, km))
    locs = settled(nesting("3D View"))
    assert any(space == "VIEW_3D" for _, space, _ in locs)
    refused(nesting("NoSuchKeymapXYZ"), Reason.ABSENT)

    rows = settled(resolved(active, km.bindings))
    k_events = [event for _, event, _ in rows if event["type"] == "K"]
    if sys.platform == "darwin":
        assert any(event.get("ctrl") == 1 for event in k_events)
        assert any(event.get("oskey") == 1 for event in k_events)
    else:
        assert len(k_events) == 1

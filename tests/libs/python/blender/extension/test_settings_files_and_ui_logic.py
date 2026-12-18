"""Settings (`Stored` MsgPack Ext 0 live ID pointers across rename & reload, `Preset` layering & no-clobber), files (`UserLibrary`, `relinked` inverse map, `bundled`), and UI logic (`interface_theme` contrast solver, `Keymap` macOS mirroring)."""

from contextlib import ExitStack
import inspect
from pathlib import Path
import sys

import bpy
from coloraide.everything import ColorAll
from expression import NOTHING, Ok, Some
import msgspec
import pytest

from rasm.blender.commands import Answer, Button, Call, Chord, Done, Empty, Keymap, Operator, Placement
from rasm.blender.commands.keymaps import nesting, resolved
from rasm.blender.data import Identity
from rasm.blender.files import bundled, Rebased, relinked, UserLibrary
from rasm.blender.settings import Preset, Stored
from rasm.blender.ui import Adjust, installed, Legible, Mix
from rasm.blender_host.plugin import Registered
from rasm.records import Outcome, Reason
from rasm.testing import refused, settled

# --- [MODELS] ---------------------------------------------------------------------------


class _PointerPayload(msgspec.Struct, frozen=True, kw_only=True):
    """Record carrying a live Blender ID pointer serialized through MsgPack Ext 0."""

    label: str
    target: bpy.types.Object | None = None


class _SamplePreset(msgspec.Struct, frozen=True, kw_only=True):
    """Typed preset record."""

    gain: float = 1.0
    name: str = "default"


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


def test_preset_user_layering_and_no_clobber(identity: Identity) -> None:
    """User presets round-trip, can be renamed, and refuse duplicate names."""
    preset = Preset(key="probe_preset", decoder=msgspec.json.Decoder(_SamplePreset), stock={"warm": _SamplePreset(gain=1.2, name="warm"), "cool": _SamplePreset(gain=0.8, name="cool")})
    assert list(preset.listed(identity)) == ["warm", "cool"]
    assert settled(preset.loaded(identity, "warm")) == _SamplePreset(gain=1.2, name="warm")

    saved_path = settled(preset.saved(identity, "Warm", _SamplePreset(gain=2.5, name="user_warm")))
    with ExitStack() as cleanup:
        cleanup.callback(saved_path.unlink, missing_ok=True)
        assert preset.owned(identity, saved_path)
        assert settled(preset.loaded(identity, saved_path.stem)) == _SamplePreset(gain=2.5, name="user_warm")
        refused(preset.saved(identity, "Warm", _SamplePreset(gain=3.0, name="dup")), Reason.UNWRITABLE)

        renamed = settled(preset.renamed(saved_path, "Custom"))
        cleanup.callback(renamed.unlink, missing_ok=True)
        assert renamed.exists()
        assert not saved_path.exists()
        refused(preset.loaded(identity, "no_such_preset"), Reason.ABSENT)


def test_files_user_library_relinked_inverse_and_bundled_absent(registered: Registered, tmp_path: Path) -> None:
    """`UserLibrary` acquires/removes a preferences asset library row, `relinked` returns an exact inverse restore map, and `bundled` refuses missing assets."""
    lib = UserLibrary(title="Probe Assets", folder="probe_assets")
    active = registered((lib,))
    assert bpy.context.preferences is not None
    expected_dir = lib.located(active)
    assert any(Path(row.path) == expected_dir for row in bpy.context.preferences.filepaths.asset_libraries if isinstance(row, bpy.types.PreferencesAssetLibrary))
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


def test_interface_contrast_solver_and_keymap_macos_mirroring(registered: Registered) -> None:
    """Installed theme text has contrast >= 4.5; Keymap mirrors Ctrl as Cmd on macOS."""
    theme_type = inspect.get_annotations(installed, eval_str=True)["theme"]
    ground = "#555555"
    spec = msgspec.convert(
        {
            "bindings": [
                {"members": "outliner.space.back", "source": ground},
                {
                    "members": "outliner.space.text",
                    "source": "#666666",
                    "steps": [Adjust(channel="oklch.l", factor=1.02), Mix(colors=("#606060",), amount=0.25), Legible(colors=("outliner.space.back",), ratio=4.5)],
                },
            ]
        },
        theme_type,
    )
    installed_path = settled(installed(bpy.context, spec, "rasm_probe_legible"))
    with ExitStack() as cleanup:
        cleanup.callback(bpy.ops.preferences.reset_default_theme)
        cleanup.callback(installed_path.unlink, missing_ok=True)
        assert installed_path.is_file()
        assert bpy.context.preferences is not None
        outliner = bpy.context.preferences.themes[0].outliner.space
        background = ColorAll("srgb", tuple(outliner.back))
        assert background.coords() == pytest.approx(ColorAll(ground).coords(), abs=1 / 255)
        assert ColorAll("srgb", tuple(outliner.text)).contrast(background) >= 4.5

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
    expected_keys = {"ctrl", "oskey"} if sys.platform == "darwin" else {"ctrl"}
    assert {key for event in k_events for key in ("ctrl", "oskey") if event.get(key) == 1} == expected_keys

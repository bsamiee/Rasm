"""Keyboard shortcuts in the active viewport keymap."""

import sys

import bpy
from expression import Ok

from rasm.addons.commands.calls import Call
from rasm.addons.commands.operators import Empty, Operator
from rasm.addons.commands.placements import Placement
from rasm.addons.commands.results import Answer, Done
from rasm.addons.input.keymaps import Button, Chord, Keymap
from rasm.addons.registration.declarations import Registration
from rasm.blender_host.plugin import Extension
from rasm.records.faults import Outcome
from rasm.testing.outcomes import settled

# --- [TESTS] ----------------------------------------------------------------------------


def test_viewport_keymap_installs_native_shortcuts_and_releases_them(extension: Extension) -> None:
    """Unregistering the extension must leave the original keymap intact."""

    @Operator.of(Empty)
    def select_witness(_call: Call[Empty]) -> Outcome[Answer]:
        return Ok(Done())

    viewport = Keymap(keymap="3D View", bindings=((Chord(type="K", ctrl=1), Placement(select_witness)), (Chord(type=Button.SELECT), Placement(select_witness))))
    manager = bpy.context.window_manager
    assert manager is not None
    assert manager.keyconfigs.addon is not None
    with Registration(extension.package, (viewport,)).opened() as scope:
        identity = settled(scope)
        operator = f"{identity.manifest.id}.{select_witness.key}"
        keymap = manager.keyconfigs.addon.keymaps.find("3D View", space_type="VIEW_3D", region_type="WINDOW")
        assert keymap is not None
        assigned = [(item.type, item.value, item.ctrl, item.oskey) for item in keymap.keymap_items if item.idname == operator]
        shortcuts = {(ctrl, cmd) for button, event, ctrl, cmd in assigned if button == "K" and event == "PRESS"}
        assert shortcuts == ({(1, 0), (0, 1)} if sys.platform == "darwin" else {(1, 0)})
        (mouse,) = ((button, event) for button, event, _, _ in assigned if button != "K")
        assert mouse in {("LEFTMOUSE", "PRESS"), ("LEFTMOUSE", "CLICK"), ("RIGHTMOUSE", "PRESS"), ("RIGHTMOUSE", "CLICK")}

    assert not any(item.idname == operator for item in keymap.keymap_items)

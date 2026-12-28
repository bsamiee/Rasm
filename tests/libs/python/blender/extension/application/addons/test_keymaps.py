"""Keyboard shortcuts in the active viewport keymap."""

import sys

import bpy
from expression import Ok

from rasm.addons.keymaps import Chord, Keymap, MouseButton
from rasm.addons.lifecycle.telemetry import Telemetry
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Finished, OperatorResult
from rasm.addons.registration.declarations import Registration
from rasm.blender_host.plugin import Extension
from rasm.records.faults import Outcome
from rasm.testing.outcomes import settled

# --- [TESTS] ----------------------------------------------------------------------------


def test_viewport_keymap_installs_native_shortcuts_and_releases_them(extension: Extension) -> None:
    """Unregistering the extension must leave the original keymap intact."""

    @Operator.of()
    def select_witness(_call: Call) -> Outcome[OperatorResult]:
        return Ok(Finished())

    viewport = Keymap("3D View", ((Chord(type="K", ctrl=1), select_witness), (Chord(type=MouseButton.SELECT), select_witness)))
    manager = bpy.context.window_manager
    assert manager is not None
    assert manager.keyconfigs.addon is not None
    with Registration(extension.package, (viewport,), log=Telemetry).opened() as scope:
        addon = settled(scope)
        operator = f"{addon.manifest.id}.{select_witness.key}"
        keymap = manager.keyconfigs.addon.keymaps.find("3D View", space_type="VIEW_3D", region_type="WINDOW")
        assert keymap is not None
        assigned = [(item.type, item.value, item.ctrl, item.oskey) for item in keymap.keymap_items if item.idname == operator]
        shortcuts = {(ctrl, cmd) for button, event, ctrl, cmd in assigned if button == "K" and event == "PRESS"}
        assert shortcuts == ({(1, 0), (0, 1)} if sys.platform == "darwin" else {(1, 0)})
        (mouse,) = ((button, event) for button, event, _, _ in assigned if button != "K")
        assert mouse in {("LEFTMOUSE", "PRESS"), ("LEFTMOUSE", "CLICK"), ("RIGHTMOUSE", "PRESS"), ("RIGHTMOUSE", "CLICK")}

    assert not any(item.idname == operator for item in keymap.keymap_items)

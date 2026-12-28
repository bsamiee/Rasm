"""Design files opened as materials, saved from them, and the editor their nodes show in."""

from typing import Final

import bpy
from expression import option, Some

from rasm.addons.commands.calls import Call
from rasm.addons.commands.file_browser import Open, Save
from rasm.addons.commands.operators import Empty, Operator
from rasm.addons.commands.results import Answer, Done
from rasm.datablocks.rna.units import length_scale
from rasm.editors.screens.areas import AreaQuery
from rasm.editors.screens.node_editor import NodeEditor
from rasm.materials.designs.baking import active_design, designed_material, LIBRARY
from rasm.materials.designs.trees import DesignTree, new_design_tree
from rasm.materials.slots import ACTIVE_OBJECT
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.names import label
from rasm.textures.materials.designs import Design

# --- [VALUES] ---------------------------------------------------------------------------

_SUFFIX: Final = ".json"

# --- [OPERATIONS] -----------------------------------------------------------------------


def _active_tree(call: Call[Empty], /) -> Outcome[DesignTree]:
    return active_design(call.identity, call.context).bind(lambda held: held[1].required)


@Operator.of(Empty, condition=Some(ACTIVE_OBJECT), invoke=Some(Open[Empty](extensions=lambda _: (_SUFFIX,))), icon=Some("FILE_FOLDER"))
def open_material_design(call: Call[Empty]) -> Outcome[Answer]:
    """Opens a design file on the active object as a new material, its stages and fields as nodes."""
    path = call.paths[0]
    unit = length_scale(call.context.scene.unit_settings) if call.context.scene is not None else 1.0

    def placed(design: Design, receiver: bpy.types.Object, /) -> Outcome[bpy.types.Material]:
        made = new_design_tree(call.identity.manifest.id, label(path.stem), unit)
        return made.bind(lambda tree: tree.place(design).bind(lambda _: designed_material(call.identity, receiver, tree)))

    receiver = option.of_optional(call.context.active_object).to_result_with(lambda: Fault.of(Reason.ABSENT, call.context, member="active object"))
    opened = LIBRARY[call.identity].library().bind(lambda library: Design.read(library, path))
    return opened.bind(lambda design: receiver.bind(lambda item: placed(design, item))).map(lambda _: Done())


@Operator.of(Empty, invoke=Some(Save[Empty](extensions=lambda _: (_SUFFIX,))), icon=Some("FILE_TICK"))
def save_material_design(call: Call[Empty]) -> Outcome[Answer]:
    """Writes the design of the active material to a file that states every value, painted images beside it."""
    design = LIBRARY[call.identity].library().bind(lambda library: _active_tree(call).bind(lambda tree: tree.design(library)))
    return design.bind(lambda held: held.written(call.paths[0])).map(lambda path: Done.wrote((path,)))


@Operator.of(Empty, icon=Some("NODETREE"))
def edit_material_design(call: Call[Empty]) -> Outcome[Answer]:
    """Shows the nodes of the active material's design in the largest node editor, or in the largest editor where none is open."""
    editor = AreaQuery(space=bpy.types.SpaceNodeEditor).largest().or_else_with(lambda _: AreaQuery().largest(where=lambda at: at.area != call.context.area))
    return _active_tree(call).bind(lambda tree: editor.bind(lambda at: NodeEditor.open(at, tree))).bind(lambda shown: shown.frame()).map(lambda _: Done())


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()

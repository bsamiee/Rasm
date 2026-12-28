"""Design files opened as materials, saved from them, and the editor their nodes show in."""

from typing import Final

import bpy
from expression import option

from rasm.addons.operators.file_browser import OpenFiles, SaveFile
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Finished, OperatorResult
from rasm.addons.screens.areas import AreaQuery
from rasm.addons.screens.node_editor import NodeEditor
from rasm.datablocks.rna.conditions import ACTIVE_OBJECT
from rasm.materials.designs.definitions import Offered
from rasm.materials.designs.materials import MaterialDesign
from rasm.materials.designs.trees import DesignTree
from rasm.materials.designs.work import LIBRARY
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.names import label
from rasm.textures.materials.designs import Design

# --- [VALUES] ---------------------------------------------------------------------------

_SUFFIX: Final = ".json"

# --- [OPERATIONS] -----------------------------------------------------------------------


def _active_tree(call: Call, /) -> Outcome[DesignTree]:
    return MaterialDesign.active(call.context).bind(lambda design: design.required)


@Operator.of(condition=ACTIVE_OBJECT & Offered(), invoke=OpenFiles(extensions=lambda _: (_SUFFIX,)), icon="FILE_FOLDER")
def open_material_design(call: Call) -> Outcome[OperatorResult]:
    """Opens a design file on the active object as a new material, its stages and fields as nodes and its chains as shared designs."""
    path = call.paths[0]
    receiver = option.of_optional(call.context.active_object).to_result_with(lambda: Fault.of(Reason.ABSENT, call.context, member="active object"))
    opened = LIBRARY[call.addon].library().bind(lambda library: Design.read(library, path))
    return opened.bind(lambda design: receiver.bind(lambda item: MaterialDesign.place(call.context, item, design, name=label(path.stem)))).map(lambda _: Finished())


@Operator.of(condition=Offered(), invoke=SaveFile(extensions=lambda _: (_SUFFIX,)), icon="FILE_TICK")
def save_material_design(call: Call) -> Outcome[OperatorResult]:
    """Writes the design of the active material to a file that states every value, painted images beside it."""
    design = LIBRARY[call.addon].library().bind(lambda library: _active_tree(call).bind(lambda tree: tree.design(library)))
    return design.bind(lambda held: held.written(call.paths[0])).map(lambda path: Finished.wrote((path,)))


@Operator.of(condition=Offered(), icon="NODETREE")
def edit_material_design(call: Call) -> Outcome[OperatorResult]:
    """Shows the nodes of the active material's design in the largest node editor, or in the largest editor where none is open."""
    editor = AreaQuery(space=bpy.types.SpaceNodeEditor).largest().or_else_with(lambda _: AreaQuery().largest(where=lambda at: at.area != call.context.area))
    return _active_tree(call).bind(lambda tree: editor.bind(lambda at: NodeEditor.open(at, tree))).bind(lambda shown: shown.frame()).map(lambda _: Finished())


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()

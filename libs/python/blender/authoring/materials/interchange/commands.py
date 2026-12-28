"""Commands that open MaterialX documents on an object and write its material as one."""

from typing import Annotated, Final

import bpy
from expression import option

from rasm.addons.operators.files import OpenFiles, SaveFile
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Finished, OperatorResult
from rasm.datablocks.rna.conditions import ACTIVE_OBJECT
from rasm.materials.interchange import materials
from rasm.records.faults import Fault, Outcome, Reason

# --- [VALUES] ---------------------------------------------------------------------------

DOCUMENT: Final = ".mtlx"

# --- [TYPES] ----------------------------------------------------------------------------


class MaterialDefinition(bpy.types.PropertyGroup):
    """Material to open of a document that holds several."""

    material_path: Annotated[str, bpy.props.StringProperty(name="Material", description="Material name or path, blank for a single material", options={"SKIP_SAVE"})]


# --- [OPERATIONS] -----------------------------------------------------------------------


@Operator.of(MaterialDefinition, condition=ACTIVE_OBJECT, invoke=OpenFiles[MaterialDefinition](extensions=lambda _: (DOCUMENT,)), icon="IMPORT", label="Import MaterialX")
def import_materialx(call: Call[MaterialDefinition]) -> Outcome[OperatorResult]:
    """Opens a MaterialX surface, its textures and relief as editable nodes on the active object."""
    opened = materials.import_materialx(call.context, call.paths[0], call.addon.manifest.id, call.context.active_object, material_path=call.properties.material_path or None)
    return opened.map(lambda held: Finished(skipped=held.losses))


@Operator.of(condition=ACTIVE_OBJECT, invoke=SaveFile(extensions=lambda _: (DOCUMENT,)), icon="EXPORT", options=frozenset(), label="Export MaterialX")
def export_materialx(call: Call) -> Outcome[OperatorResult]:
    """Writes the active material as nodes other programs edit, with its images beside the document. A node MaterialX lacks is baked on the active object."""
    receiver = call.context.active_object
    material = option.of_optional(None if receiver is None else receiver.active_material).to_result_with(lambda: Fault.of(Reason.ABSENT, receiver or call.context, member="active material"))
    written = material.bind(lambda held: materials.write_materialx(call.context, held, call.paths[0], receiver))
    return written.map(lambda files: Finished(reports=Finished.wrote(files.paths).reports, skipped=files.losses))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["export_materialx", "import_materialx"]

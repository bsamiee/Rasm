"""Commands that open MaterialX documents on an object, write its material as one, and render the outputs of one."""

from collections.abc import Iterable, Mapping
from pathlib import Path
import sys
from tempfile import TemporaryDirectory
from typing import Annotated, Final, override

import bpy
from MaterialX.PyMaterialXCore import Document
from MaterialX.PyMaterialXGenShader import getUdimCoordinates

from rasm.addons.operators.files import OpenFiles, SaveFile
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Finished, OperatorResult, Report
from rasm.datablocks.errors import bpy_call
from rasm.datablocks.rna.conditions import ACTIVE_OBJECT, Condition
from rasm.datablocks.rna.structs import BpyStruct
from rasm.materials.interchange import materials
from rasm.rasters.files.multilayer import Pass
from rasm.records.faults import Fault, Outcome, present
from rasm.textures.materials.profiles import Delivery
from rasm.textures.materialx.documents import read_document
from rasm.textures.materialx.rendering import bake_outputs, chart_outputs

# --- [VALUES] ---------------------------------------------------------------------------

DOCUMENT: Final = ".mtlx"

# --- [TYPES] ----------------------------------------------------------------------------


class MaterialDefinition(bpy.types.PropertyGroup):
    """Material to open of a document that holds several."""

    material_path: Annotated[str, bpy.props.StringProperty(name="Material", description="Material name or path, blank for a single material", options={"SKIP_SAVE"})]


class ChartOutputs(bpy.types.PropertyGroup):
    """What to render of a MaterialX graph, and over which part of its UV chart."""

    document: Annotated[
        str,
        bpy.props.StringProperty(
            name="Document", description="MaterialX file of any program, by its path or by its name beside the picture. Blank renders the material of the active object", options={"SKIP_SAVE"}
        ),
    ]
    outputs: Annotated[
        str,
        bpy.props.StringProperty(name="Outputs", description="Names with commas between, of outputs or of shader inputs such as base_color. Blank renders all that is linked", options={"SKIP_SAVE"}),
    ]
    size: Annotated[tuple[int, int], bpy.props.IntVectorProperty(name="Size", description="Columns and rows", size=2, min=1, soft_min=256, soft_max=8192, max=16384, default=(2048, 2048))]
    tile: Annotated[int, bpy.props.IntProperty(name="UV Tile", description="UDIM number, 1001 for coordinates from 0 to 1", min=1001, max=1999, default=1001, options={"SKIP_SAVE"})]


class OnMetal(Condition, frozen=True, kw_only=True):
    """Machine that renders MaterialX graphs."""

    @override
    def holds(self, context: bpy.types.Context, item: BpyStruct | None = None) -> bool:
        return sys.platform == "darwin"

    @property
    @override
    def message(self) -> str:
        return "Metal, so MaterialX graphs render on a Mac"


# --- [OPERATIONS] -----------------------------------------------------------------------


@Operator.of(MaterialDefinition, condition=ACTIVE_OBJECT, invoke=OpenFiles[MaterialDefinition](extensions=(DOCUMENT,)), icon="IMPORT", label="Import MaterialX")
def import_materialx(call: Call[MaterialDefinition]) -> Outcome[OperatorResult]:
    """Opens a MaterialX surface, its textures and relief as editable nodes on the active object."""
    opened = materials.import_materialx(call.context, call.paths[0], call.addon.manifest.id, call.context.active_object, material_path=call.properties.material_path or None)
    return opened.map(lambda held: Finished(skipped=held.losses))


@Operator.of(condition=ACTIVE_OBJECT, invoke=SaveFile(extensions=(DOCUMENT,)), icon="EXPORT", options=frozenset(), label="Export MaterialX")
def export_materialx(call: Call) -> Outcome[OperatorResult]:
    """Writes the active material as nodes other programs edit, with its images beside the document. A node MaterialX lacks is baked on the active object."""
    receiver = call.context.active_object
    material = present(receiver or call.context, "active material", None if receiver is None else receiver.active_material)
    written = material.bind(lambda held: materials.write_materialx(call.context, held, call.paths[0], receiver))
    return written.map(lambda files: Finished(reports=Finished.wrote(files.paths).reports, skipped=files.losses))


def _documents(_form: ChartOutputs, context: bpy.types.Context, _text: str, /) -> Iterable[str]:
    """Lists the documents in the folder the browser shows, which cannot open a second browser."""
    browser = context.space_data
    folder = browser.params.directory if isinstance(browser, bpy.types.SpaceFileBrowser) and browser.params is not None else b""
    return sorted(path.name for path in Path(bpy.path.abspath(folder.decode())).glob(f"*{DOCUMENT}")) if folder else ()


@Operator.of(
    ChartOutputs,
    condition=OnMetal(),
    callbacks={"document": {"search": _documents}},
    invoke=SaveFile[ChartOutputs](extensions=(".exr",)),
    icon="EXPORT",
    options=frozenset(),
    label="Render MaterialX Graph",
)
def render_materialx(call: Call[ChartOutputs]) -> Outcome[OperatorResult]:
    """Renders outputs of a MaterialX graph over a flat UV tile into one EXR file, a layer for each on the UV map it reads. What follows the shape of the object, or lies on two UV maps at once, needs Texture Set, which bakes it."""
    form, path, receiver = call.properties, call.paths[0], call.context.active_object
    size, names = (form.size[0], form.size[1]), tuple(name for part in form.outputs.split(",") if (name := part.strip()))

    def rendered(files: Delivery, /) -> Outcome[OperatorResult]:
        def baked(document: Document, /) -> Outcome[OperatorResult]:
            ((across, up),) = getUdimCoordinates([str(form.tile)])

            def drawn(charts: Mapping[str, Mapping[Pass, str]], left: tuple[Fault, ...], /) -> Outcome[OperatorResult]:
                placed: tuple[Report, ...] = tuple(
                    ("INFO", bpy.app.translations.pgettext_rpt("{} on the UV map {}").format(", ".join(item.layer for item in held), chart)) for chart, held in charts.items() if chart
                )
                outputs = {item: output for held in charts.values() for item, output in held.items()}
                written = bake_outputs(document, path, outputs, size=size, origin=(across, up), tile=form.tile)
                return written.map(lambda file: Finished(reports=(*Finished.wrote((file,)).reports, *placed), skipped=(*files.losses, *left)))

            return chart_outputs(document, names).bind(lambda found: drawn(*found))

        return bpy_call(files.paths[0], read_document, files.paths[0]).bind(baked)

    if form.document:
        return rendered(Delivery((path.parent / bpy.path.abspath(form.document),), ()))
    material = present(receiver or call.context, "active material, and no document is named", None if receiver is None else receiver.active_material)
    with TemporaryDirectory(ignore_cleanup_errors=True) as folder:
        return material.bind(lambda held: materials.write_materialx(call.context, held, Path(folder) / f"material{DOCUMENT}", receiver, texels=max(size))).bind(rendered)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["export_materialx", "import_materialx", "render_materialx"]

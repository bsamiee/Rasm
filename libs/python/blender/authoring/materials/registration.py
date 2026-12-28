"""Everything an add-on registers to offer materials: their panel, the menus they start from and are exported by, and live processes."""

from collections.abc import Callable
from pathlib import Path

from bl_ui.properties_material import MATERIAL_MT_context_menu
from bl_ui.space_topbar import TOPBAR_MT_file_export, TOPBAR_MT_file_import
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.layout.buttons import Button
from rasm.addons.layout.items import Layout
from rasm.addons.layout.properties import DataPath, Property
from rasm.addons.menus import Append, Menu
from rasm.addons.operators.calls import PopupTarget
from rasm.addons.operators.files import FileHandler
from rasm.addons.panels import EditorRegion, Panel
from rasm.addons.registration.declarations import Declarations
from rasm.datablocks.rna.conditions import ACTIVE_OBJECT
from rasm.materials.designs.baking import export_material_atlas, export_material_textures, import_material_atlas
from rasm.materials.designs.commands import open_material_design, save_material_design
from rasm.materials.designs.definitions import Offered
from rasm.materials.designs.rows import DesignRows
from rasm.materials.forming.menus import ProcessMenu
from rasm.materials.gallery import keep_active_material, MaterialFinder, QUERY
from rasm.materials.interchange.commands import DOCUMENT, export_materialx, import_materialx
from rasm.materials.texture_maps.imports import import_texture_set, make_repeating_material
from rasm.materials.texture_maps.sampling import FIELDS
from rasm.materials.texture_maps.sets import Textured
from rasm.records.faults import Outcome
from rasm.textures.materials.listing import Listing, packaged_listing

# --- [TYPES] ----------------------------------------------------------------------------


class MaterialRegistration(msgspec.Struct, frozen=True, kw_only=True):
    """Materials found by word, photograph or color, design trees over the stages of a listing, processes placed in shader nodes, and materials started from files and photographs.

    All of it stands in Properties > Material, and in the menus where Blender keeps the like: material slots, objects, shader nodes, and files to import and export.
    `looks` gives the library's materials their pictures and lets a photograph or color find them, as `LOOKS` of `rasm.material_pictures.looks`.
    """

    listing: Callable[[], Outcome[Listing]] = packaged_listing
    looks: Path | None = None
    processes: ProcessMenu = ProcessMenu()

    @property
    def starts(self) -> Menu:
        """What a material on the active object can start from."""
        items = (
            Property(DataPath(QUERY, "show")),
            Button(open_material_design, text="Design File..."),
            Button(PopupTarget.menu(self.processes.key), text="Processes"),
            Button(make_repeating_material, text="Photograph or Scan..."),
            Button(import_texture_set, text="Texture Set..."),
            Button(import_materialx, text="MaterialX..."),
            Button(import_material_atlas, text="Baked Planes..."),
        )
        return Menu(key="start_material", title="Start From", description="Give the active object a material", items=items, condition=ACTIVE_OBJECT)

    @property
    def exports(self) -> Menu:
        """Files the material of the active object is kept or handed on as."""
        items = (
            Button(keep_active_material, text="Asset Library..."),
            Button(save_material_design, text="Design..."),
            Button(export_material_textures, text="Texture Set..."),
            Button(export_materialx, text="MaterialX..."),
            Button(export_material_atlas, text="Baked Planes..."),
        )
        return Menu(key="export_material", title="Export", description="Write the material of the active object to files", items=items, condition=ACTIVE_OBJECT)

    def declarations(self, _addon: Addon, /) -> Declarations:
        """Returns the ownership of textured materials and their images, then the panel, the menus and every tree and command they reach."""
        menus = Button(self.starts), Button(self.exports)
        place = EditorRegion(space="PROPERTIES", region="WINDOW", context="material")
        library = Panel(key="material_library", title="Library", items=(MaterialFinder(self.looks),), expanded=DataPath(QUERY, "show"))
        design = Panel(key="material_design", title="Design", items=(Layout.row(*menus, align=True), Layout(library, DesignRows(self.listing), visible=Offered())), at=(place,))
        return (
            Textured.ownership,
            FIELDS,
            self.processes,
            design,
            Append(target=MATERIAL_MT_context_menu, items=menus),
            Append(target=TOPBAR_MT_file_import, items=(Button(import_materialx, text=f"MaterialX ({DOCUMENT})"),)),
            Append(target=TOPBAR_MT_file_export, items=(Button(export_materialx, text=f"MaterialX ({DOCUMENT})"),)),
            FileHandler(key="materialx", extensions=(DOCUMENT,), importing=import_materialx, label="MaterialX"),
        )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["MaterialRegistration"]

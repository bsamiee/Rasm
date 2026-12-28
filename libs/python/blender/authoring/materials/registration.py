"""Everything an add-on registers to offer materials: their panel, the menus they start from and are exported by, live processes and setups."""

from collections.abc import Callable

from bl_ui.properties_material import MATERIAL_MT_context_menu
from bl_ui.space_topbar import TOPBAR_MT_file_export, TOPBAR_MT_file_import
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.layout.buttons import Button
from rasm.addons.layout.items import Layout
from rasm.addons.menus import Append, Menu
from rasm.addons.operators.calls import PopupTarget
from rasm.addons.operators.files import FileHandler
from rasm.addons.panels import EditorRegion, Panel
from rasm.addons.registration.declarations import Declarations
from rasm.datablocks.rna.conditions import ACTIVE_OBJECT
from rasm.materials.designs.baking import export_material_atlas, export_material_textures, import_material_atlas
from rasm.materials.designs.definitions import Offered
from rasm.materials.designs.rows import DesignRows, open_material_design, save_material_design
from rasm.materials.forming.menus import ProcessMenu
from rasm.materials.interchange.commands import DOCUMENT, export_materialx, import_materialx
from rasm.materials.overrides import Clay, Emissive, ShaderAovs
from rasm.materials.surfaces.inputs import color_matrix
from rasm.materials.texture_maps.imports import import_texture_set
from rasm.materials.texture_maps.sampling import FIELDS
from rasm.materials.texture_maps.sets import Textured
from rasm.materials.texture_maps.synthesis import make_repeating_material
from rasm.records.faults import Outcome
from rasm.textures.materials.listing import Listing, packaged_listing

# --- [TYPES] ----------------------------------------------------------------------------


class MaterialRegistration(msgspec.Struct, frozen=True, kw_only=True):
    """Design trees over the stages of a listing, processes placed in shader nodes, setups, and materials started from files and photographs.

    All of it stands in Properties > Material, and in the menus where Blender keeps the like: material slots, objects, shader nodes, and files to import and export.
    """

    listing: Callable[[], Outcome[Listing]] = packaged_listing
    processes: ProcessMenu = ProcessMenu()

    @property
    def starts(self) -> Menu:
        """What a material on the active object can start from."""
        items = (
            Button(open_material_design, text="Design..."),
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
            Button(save_material_design, text="Design..."),
            Button(export_material_textures, text="Texture Set..."),
            Button(export_materialx, text="MaterialX..."),
            Button(export_material_atlas, text="Baked Planes..."),
        )
        return Menu(key="export_material", title="Export", description="Write the material of the active object to files", items=items, condition=ACTIVE_OBJECT)

    def declarations(self, _addon: Addon, /) -> Declarations:
        """Returns the ownership of each setup and shared group, then the panel, the menus and every tree and command they reach."""
        setups = (setup.ownership for setup in (Clay, Emissive, ShaderAovs, Textured))
        menus = Button(self.starts), Button(self.exports)
        place = EditorRegion(space="PROPERTIES", region="WINDOW", context="material")
        design = Panel(key="material_design", title="Design", items=(Layout.row(*menus, align=True), Layout(DesignRows(self.listing), visible=Offered())), at=(place,))
        return (
            *setups,
            FIELDS,
            *color_matrix.group.imported_ownership(),
            self.processes,
            design,
            Append(target=MATERIAL_MT_context_menu, items=menus),
            Append(target=TOPBAR_MT_file_import, items=(Button(import_materialx, text=f"MaterialX ({DOCUMENT})"),)),
            Append(target=TOPBAR_MT_file_export, items=(Button(export_materialx, text=f"MaterialX ({DOCUMENT})"),)),
            FileHandler(key="materialx", extensions=(DOCUMENT,), importing=import_materialx, label="MaterialX"),
        )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["MaterialRegistration"]

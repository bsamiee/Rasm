"""Everything an add-on registers to offer materials: designs with their panel, live processes, setups and map import."""

from collections.abc import Callable

import msgspec

from rasm.addons.addon import Addon
from rasm.addons.panels import EditorRegion, Panel
from rasm.addons.registration.declarations import Declarations
from rasm.materials.designs.definitions import Offered
from rasm.materials.designs.rows import DesignRows
from rasm.materials.forming.menus import ProcessMenu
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
    """Design trees over the stages of a listing, processes placed in shader nodes, setups, and materials from texture sets and photographs."""

    listing: Callable[[], Outcome[Listing]] = packaged_listing
    processes: ProcessMenu = ProcessMenu()

    def declarations(self, _addon: Addon, /) -> Declarations:
        """Returns the ownership of each setup and shared group, then every tree, menu and command."""
        setups = (setup.ownership for setup in (Clay, Emissive, ShaderAovs, Textured))
        place = EditorRegion(space="PROPERTIES", region="WINDOW", context="material")
        design = Panel(key="material_design", title="Design", items=(DesignRows(self.listing),), at=(place,), condition=Offered())
        return (*setups, FIELDS, *color_matrix.group.imported_ownership(), import_texture_set, make_repeating_material, design, self.processes)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["MaterialRegistration"]

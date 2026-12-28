"""Everything an add-on registers to offer materials: designs, live processes, setups and map import."""

from collections.abc import Callable

import msgspec

from rasm.addons.addon import Addon
from rasm.addons.registration.declarations import Declarations
from rasm.materials.designs.rows import DesignRows
from rasm.materials.forming.menus import ProcessMenu
from rasm.materials.overrides import Clay, Emissive, ShaderAovs
from rasm.materials.surfaces.color import color_matrix
from rasm.materials.texture_maps.imports import import_texture_set
from rasm.materials.texture_maps.sampling import FIELDS
from rasm.materials.texture_maps.sets import Textured
from rasm.records.faults import Outcome
from rasm.textures.materials.listing import Listing, packaged_listing

# --- [TYPES] ----------------------------------------------------------------------------


class MaterialRegistration(msgspec.Struct, frozen=True, kw_only=True):
    """Design trees over the stages of a listing, processes placed in shader nodes, setups, and texture set import."""

    listing: Callable[[], Outcome[Listing]] = packaged_listing
    processes: ProcessMenu = ProcessMenu()

    def declarations(self, addon: Addon, /) -> Declarations:
        """Returns the ownership of each setup and shared group, then every tree, menu and command."""
        setups = (setup.ownership for setup in (Clay, Emissive, ShaderAovs, Textured))
        return (*setups, FIELDS, *color_matrix.group.imported_ownership(), import_texture_set, DesignRows(self.listing), self.processes)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["MaterialRegistration"]

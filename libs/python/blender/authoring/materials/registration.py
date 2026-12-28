"""Everything an add-on registers to offer materials: designs, live processes, setups and map import."""

from collections.abc import Callable
from typing import get_args

import msgspec

from rasm.addons.addon import Addon
from rasm.addons.registration.declarations import Declarations
from rasm.materials.designs.rows import DesignRows
from rasm.materials.forming.placement import ProcessPlacement
from rasm.materials.overrides import ShadingSetup
from rasm.materials.surfaces.color import color_matrix
from rasm.materials.texture_maps.imports import import_texture_set
from rasm.materials.texture_maps.sampling import FIELDS
from rasm.records.faults import Outcome
from rasm.textures.materials.listing import Listing, packaged_listing

# --- [TYPES] ----------------------------------------------------------------------------


class MaterialRegistration(msgspec.Struct, frozen=True, kw_only=True):
    """Design trees over the stages of a listing, processes placed in shader nodes, setups, and texture set import."""

    listing: Callable[[], Outcome[Listing]] = packaged_listing

    def declarations(self, addon: Addon, /) -> Declarations:
        """Returns the ownership of each setup and shared group, then every tree, menu and command."""
        setups = (case.ownership for case in get_args(ShadingSetup.__value__))
        return (*setups, FIELDS, *color_matrix.group.imported_ownership(), import_texture_set, DesignRows(self.listing), *ProcessPlacement.declarations(addon))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["MaterialRegistration"]

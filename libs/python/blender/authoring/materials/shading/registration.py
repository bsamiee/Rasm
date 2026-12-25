"""Register material ownership and texture import with an add-on."""

from typing import get_args

import msgspec

from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.declarations import Acquisitions
from rasm.materials.shading.commands import import_texture_set
from rasm.materials.shading.designs import DesignRows
from rasm.materials.shading.presets import ShadingSetup
from rasm.materials.surfaces.color import color_matrix
from rasm.materials.texture_maps.sampling import FIELDS

# --- [TYPES] ----------------------------------------------------------------------------


class MaterialRegistration(msgspec.Struct, frozen=True, kw_only=True):
    """Setup ownerships, color matrix group, texture set operator, and design commands."""

    @staticmethod
    def acquisitions(identity: Identity, /) -> Acquisitions:
        """Returns the ownership of each setup case, matrix group, texture set operator, and design commands."""
        return (*(case.ownership for case in get_args(ShadingSetup.__value__)), FIELDS, *color_matrix.group.imported_ownership(), import_texture_set, *DesignRows.acquisitions(identity))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["MaterialRegistration"]

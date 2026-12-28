"""Properties of a baked texel, which every case on maps, texture sets and synthesis reads."""

import pytest

from rasm.testing.listings import material_listing
from rasm.testing.outcomes import settled
from rasm.textures.materials.listing import Listing

# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture(scope="session")
def listing(tmp_path_factory: pytest.TempPathFactory) -> Listing:
    """List the declarations of a texel alone, as no case here needs a material."""
    return settled(Listing.read([material_listing(tmp_path_factory.mktemp("listing") / "materials.json", "graphics/materials/texel.h", "graphics/shading")]))

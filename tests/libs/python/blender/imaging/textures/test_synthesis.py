"""Tiles read from the patches a synthesis laid."""

import numpy

from rasm.testing.outcomes import settled
from rasm.textures.materials.listing import Listing
from rasm.textures.materials.maps import COVERAGE, MaterialMaps
from rasm.textures.synthesis.exemplars import Exemplar, Placement
from rasm.textures.synthesis.plans import PatchPlan

# --- [TESTS] ----------------------------------------------------------------------------


def test_a_tile_of_which_nothing_asked_for_varies_still_tells_where_it_is_covered(listing: Listing) -> None:
    """Read the coverage alone of a tile one patch covers in part."""
    pitch, owners = 0.002, numpy.full((20, 30), -1, numpy.int32)
    owners[4:9, 10:25] = 0
    roughness = numpy.random.default_rng(3).random((40, 40, 1), numpy.float32)
    exemplar = Exemplar(maps=MaterialMaps(listing, {"specular_roughness": roughness}, pitch=pitch))
    plan = PatchPlan(exemplars=(exemplar,), placements=(Placement.turned(0, of=(0.04, 0.04), at=(0.035, 0.013)),), owners=owners, pitch=pitch, period=(0.06, 0.04))
    numpy.testing.assert_array_equal(settled(plan.raster().maps(COVERAGE))[COVERAGE][..., 0], owners >= 0)

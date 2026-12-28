"""Texels of tiles and unwrapped objects, and the properties a raster over them gives by name."""

from collections.abc import Generator, Mapping

from expression import Ok
import numpy
import pytest

from rasm.records.faults import Outcome, Reason
from rasm.testing.listings import material_listing
from rasm.testing.outcomes import refused, settled
from rasm.textures.materials.listing import Channel, Listing, Plane
from rasm.textures.materials.maps import Window
from rasm.textures.materials.programs import Atlas, Raster

# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture(scope="module")
def listing(tmp_path_factory: pytest.TempPathFactory) -> Listing:
    """Read the stages and properties the shader library declares."""
    return settled(Listing.read([material_listing(tmp_path_factory.mktemp("listing") / "materials.json")]))


# --- [OPERATIONS] -----------------------------------------------------------------------


def even(properties: Mapping[str, Channel], _window: Window, _reduction: int, /) -> Generator[float, None, Outcome[Mapping[str, Plane]]]:
    """Forms a surface that is the same everywhere, in two steps."""
    yield 0.5
    yield 1.0
    return Ok({name: numpy.full((1, 1, channel.lanes), 0.25, numpy.float32) for name, channel in properties.items()})


# --- [TESTS] ----------------------------------------------------------------------------


@pytest.mark.parametrize("asked, message", [("colour", "Nearest: color, "), ("roughness", "Files name it specular_roughness")])
def test_a_wrong_property_is_answered_with_the_name_files_use(listing: Listing, asked: str, message: str) -> None:
    """Return a fault for a misspelled property and for the name a design gives it."""
    raster = Raster(listing=listing, shape=(16, 32), texel=1e-3, read=even)
    assert message in refused(raster.maps((asked, "height")), Reason.ABSENT, subject="listing")[0].message


def test_maps_state_the_size_and_layer_of_what_was_read(listing: Listing) -> None:
    """Keep the extent of a window in which no property varies, and refuse one past the edge."""
    raster = Raster(listing=listing, shape=(16, 32), texel=1e-3, uv_map="skin", read=even)
    maps = settled(raster.maps("height", window=Window(8, 4, 16, 8), reduction=2))
    assert (maps.shape, maps.pitch, maps.uv_map, set(maps.values)) == ((4, 8), 2e-3, "skin", {"height", "coverage"})
    refused(raster.maps("height", window=Window(24, 0, 16, 16)), Reason.OUTSIDE, subject="window")


def test_a_draft_keeps_the_size_of_an_object_and_its_thinnest_charts() -> None:
    """Take a covered texel from every square that has one, with its chart and the planes measured there."""
    down, across = numpy.mgrid[:30, :42]
    charts = numpy.where((across % 7 == 3) & (down < 29), 1 + across // 7, 0).astype(numpy.uint32)
    positions = numpy.stack((across * 2e-3, down * 2e-3, across * 0.0, charts > 0), axis=-1, dtype=numpy.float32)
    atlas = Atlas(positions, charts, padding=5, given={"relief": positions[..., :1]})
    draft = atlas.reduced(4)
    assert (draft.shape, draft.padding) == ((8, 11), 2)
    assert (atlas.texel, draft.texel) == pytest.approx((2e-3, 8e-3))
    assert draft.charts is not None
    assert set(numpy.unique(draft.charts)) == set(numpy.unique(charts))
    held = numpy.rint(draft.positions[draft.covered][:, :2] / 2e-3).astype(int)
    numpy.testing.assert_array_equal(charts[held[:, 1], held[:, 0]], draft.charts[draft.covered])
    numpy.testing.assert_array_equal(draft.given["relief"], draft.positions[..., :1])


def test_controls_keep_their_digits_under_another_print_style(listing: Listing) -> None:
    """Read the shortest number that stands for a single, whatever a package sets for the arrays it prints."""
    control = next(control for control in listing.stages["material_fired_clay"].controls if control.scalar == "float32")
    with numpy.printoptions(legacy="1.13"):
        assert control.number(0.12345678) == pytest.approx(0.12345678, rel=1e-7)

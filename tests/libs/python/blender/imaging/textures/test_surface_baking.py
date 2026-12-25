"""Pattern bakes through the shader library that ships with the graphics headers."""

from collections.abc import Callable, Collection, Mapping
from pathlib import Path
import subprocess
import sys

import numpy
from numpy.typing import NDArray
import pytest

from rasm.testing.outcomes import settled
from rasm.textures.materials.maps import Channel, MaterialMaps, MaterialPlane
from rasm.textures.materials.metal import MaterialLibrary, weave

pytestmark = pytest.mark.skipif(sys.platform != "darwin", reason="Metal shader compiler and device")

# --- [VALUES] ---------------------------------------------------------------------------

SHAPE = 300, 260
STONE = {"vein_scale": 0.02, "sharpness": 3.0, "slab": (0.4, 0.4), "vein_width": 0.001, "ground": (0.8, 0.7, 0.6, 1.0), "cloud": (0.5, 0.6, 0.4, 1.0), "vein": (0.1, 0.1, 0.2, 1.0)}
CERAMIC = {"tile": (0.04, 0.03), "joint": 0.001, "depth": 0.002, "glaze": (0.5, 0.7, 0.6, 1.0), "absorption": (0.9, 0.2, 0.3, 1.0), "mortar": (0.6, 0.6, 0.5, 1.0), "glaze_thickness": 0.0005}

# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture(scope="module")
def library(tmp_path_factory: pytest.TempPathFactory) -> MaterialLibrary:
    """Compile the published bake kernels."""
    root = next(folder for folder in Path(__file__).parents if (folder / "nx.json").exists())
    target = tmp_path_factory.mktemp("shaders") / "materials.metallib"
    subprocess.run(
        (
            "xcrun",
            "-sdk",
            "macosx",
            "metal",
            "--config",
            root / ".config/metal.cfg",
            "-I",
            root / "libs/cpp",
            root / "libs/cpp/graphics/effects/materials/bake.metal",
            "-o",
            target,
        ),
        check=True,
    )
    return settled(MaterialLibrary.open(target))


# --- [OPERATIONS] -----------------------------------------------------------------------


def island(shape: tuple[int, int]) -> tuple[NDArray[numpy.float32], NDArray[numpy.uint32]]:
    """Projects two charts, narrower than the spacing of a coarse sample, onto a mostly empty raster."""
    rows, columns = numpy.indices(shape, numpy.float32)
    charts = numpy.zeros(shape, numpy.uint32)
    charts[:, 101:104], charts[17:20, 200:] = 1, 2
    return numpy.stack((columns * 0.001, rows * 0.001, 0.0 * rows, charts > 0), axis=-1).astype(numpy.float32), charts


def spot(shape: tuple[int, int]) -> NDArray[numpy.float32]:
    """Lights one texel of a black source."""
    source = numpy.zeros((*shape, 4), numpy.float32)
    source[..., 3], source[211, 97, :3] = 1.0, 1.0
    return source


def translucent(library: MaterialLibrary, planes: Collection[MaterialPlane] | None) -> MaterialMaps:
    """Tints a scattering stone by its own pigment."""
    return settled(library.bake("stone", SHAPE, STONE, meters_per_texel=0.0005, surface={"subsurface": (1.0, 0.9, 0.8, 0.7)}, planes=planes))


def uniform(library: MaterialLibrary, planes: Collection[MaterialPlane] | None) -> MaterialMaps:
    """States lobes no stone varies."""
    return settled(library.bake("stone", SHAPE, STONE, meters_per_texel=0.0005, surface={"roughness": 0.2, "emission": (1.0, 0.2, 0.0, 900.0), "fuzz": (0.3, 0.2, 0.1, 0.5)}, planes=planes))


def unglazed(library: MaterialLibrary, planes: Collection[MaterialPlane] | None) -> MaterialMaps:
    """Leaves the coat at its neutral weight."""
    return settled(library.bake("ceramic", SHAPE, CERAMIC, meters_per_texel=0.0005, planes=planes))


def glazed_islands(library: MaterialLibrary, planes: Collection[MaterialPlane] | None) -> MaterialMaps:
    """Coats tiles over sparse projected charts."""
    positions, charts = island(SHAPE)
    return settled(library.bake("ceramic", SHAPE, CERAMIC, positions=positions, charts=charts, surface={"coat": (1.0, 1.0, 1.0, 1.0)}, planes=planes))


def film_spot(library: MaterialLibrary, planes: Collection[MaterialPlane] | None) -> MaterialMaps:
    """Thickens a film at one texel of its source."""
    return settled(library.bake("thin_film", SHAPE, {"base": (0.1, 0.1, 0.1, 1.0), "variation": 0.3}, meters_per_texel=0.001, source=spot(SHAPE), surface={"film_weight": 1.0}, planes=planes))


# --- [TESTS] ----------------------------------------------------------------------------


@pytest.mark.parametrize(
    "bake, expected",
    [
        (uniform, set()),
        (translucent, {MaterialPlane.SUBSURFACE}),
        (unglazed, {MaterialPlane.ELEMENT}),
        (glazed_islands, {MaterialPlane.COATING, MaterialPlane.COAT_TRANSMISSION, MaterialPlane.ELEMENT}),
        (film_spot, {MaterialPlane.FILM}),
    ],
)
def test_omitted_planes_equal_the_uniform_surface(library: MaterialLibrary, bake: Callable[[MaterialLibrary, Collection[MaterialPlane] | None], MaterialMaps], expected: set[MaterialPlane]) -> None:
    """Bake only planes that vary, and lose no value a plane with an effect would have stored."""
    maps, whole = bake(library, None), bake(library, MaterialPlane)
    assert {plane for plane in maps.planes if plane.presence} == expected
    covered = whole.channel(Channel.COVERAGE)[..., 0] > 0.0
    for plane in MaterialPlane:
        if all(whole.channel(channel).any() for channel in plane.presence):
            for channel in plane.components:
                numpy.testing.assert_array_equal(maps.channel(channel)[covered], whole.channel(channel)[covered], err_msg=channel.name)


def test_surface_properties_reach_their_channels_by_name(library: MaterialLibrary) -> None:
    """Every named property lands in the plane that stores it, beside the neutral ones."""
    radius, depth = (0.01, 0.02, 0.03), 0.4
    surface = {"ior": 1.31, "dispersion": 0.02, "transmission_depth": depth, "transmission": (0.6, 0.8, 0.9, 1.0), "subsurface_radius": (*radius, -0.4), "coat": (0.9, 0.8, 0.7, 0.25)}
    maps = settled(library.bake("stone", (32, 32), STONE, meters_per_texel=0.001, surface=surface, planes=MaterialPlane))
    stated = MaterialMaps({plane: values for plane, values in maps.planes.items() if not plane.presence}, maps.surface)
    for plane in set(MaterialPlane) - {MaterialPlane.SUBSURFACE}:
        for channel in plane.components:
            numpy.testing.assert_array_equal(maps.channel(channel), stated.channel(channel), err_msg=channel.name)
    numpy.testing.assert_allclose(maps.channel(Channel.SUBSURFACE_RADIUS)[4, 9], radius)
    numpy.testing.assert_allclose(maps.channel(Channel.TRANSMISSION_DEPTH)[4, 9], depth)


def test_fabric_repeats_the_stated_crossings(library: MaterialLibrary) -> None:
    """The upper yarn's color returns the authored matrix over more than one repeat."""
    crossings = numpy.array(((1, 0, 0, 1, 0), (0, 1, 1, 0, 0), (1, 1, 0, 0, 1)), numpy.bool)
    texels, threads = 16, 1000.0
    yarns = {"threads": (threads, threads), "thread_height": 0.0002, "yarn_widths": (0.9, 0.9), "warp": (1.0, 0.0, 0.0, 1.0), "weft": (0.0, 0.0, 1.0, 1.0)}
    maps = settled(library.bake("fabric", (6 * texels, 10 * texels), {**yarns, **weave(crossings)}, meters_per_texel=1.0 / (threads * texels)))
    color = maps.channel(Channel.BASE_COLOR)[texels // 2 :: texels, texels // 2 :: texels]
    numpy.testing.assert_array_equal(color[..., 0] > color[..., 2], numpy.tile(crossings, (2, 2)))


def test_omitted_phase_members_take_the_surface_property_they_name(library: MaterialLibrary) -> None:
    """A terrazzo without chip roughness is as rough as its surface."""
    terrazzo = {"smallest_chip": 0.004, "largest_chip": 0.01, "density": 0.7, "binder": (0.7, 0.7, 0.6, 1.0), "chips": ((0.2, 0.2, 0.2, 1.0), (0.8, 0.5, 0.3, 1.0))}
    maps = settled(library.bake("terrazzo", (64, 64), terrazzo, meters_per_texel=0.0005, surface={"roughness": 0.4}))
    numpy.testing.assert_allclose(maps.channel(Channel.ROUGHNESS), 0.4, atol=1e-5)


@pytest.mark.parametrize(
    "pattern, parameters, surface, named",
    [
        pytest.param("terrazzo", {"chips": 3}, {}, "chips", id="row-count"),
        pytest.param("terrazzo", {"chips": ((0.2, 0.2, 0.2),)}, {}, "chips", id="narrow-row"),
        pytest.param("paper", {"folds": ((0.0, 0.0, numpy.nan, 0.1),)}, {}, "folds", id="non-finite-row"),
        pytest.param("fabric", {"warp_on_top": numpy.ones((20, 20), numpy.bool)}, {}, "warp_on_top", id="weave-past-its-words"),
        pytest.param("stone", {"vein_colour": 1.0}, {}, "vein_colour", id="unknown-member"),
        pytest.param("stone", {"slab": (0.1, 0.1, 0.1)}, {}, "(2,)", id="wrong-width"),
        pytest.param("stone", {**STONE, "ground": (numpy.nan, 0.0, 0.0, 1.0)}, {}, "finite surface", id="non-finite-result"),
        pytest.param("stone", STONE, {"index": 1.3}, "index", id="unknown-property"),
        pytest.param("stone", STONE, {"ior": -1.0}, "$.ior", id="property-range"),
    ],
)
def test_refusals_name_the_input_at_fault(library: MaterialLibrary, pattern: str, parameters: Mapping[str, object], surface: Mapping[str, object], named: str) -> None:
    """Refuse what the shader would misread, naming the member or its accepted form."""
    outcome = library.bake(pattern, (16, 16), parameters, meters_per_texel=0.001, surface=surface)
    assert named in " ".join(fault.message for fault in outcome.swap().default_value(()))


@pytest.mark.parametrize("pitch, side, named", [(0.0, 16, "positive meters_per_texel"), (0.001, 8, "registered input planes")])
def test_rasters_without_a_scale_or_a_matching_source_are_refused(library: MaterialLibrary, pitch: float, side: int, named: str) -> None:
    """Refuse a zero pitch and a source of another extent."""
    outcome = library.bake("stone", (16, 16), STONE, meters_per_texel=pitch, source=numpy.zeros((side, side, 4), numpy.float32))
    assert named in " ".join(fault.message for fault in outcome.swap().default_value(()))

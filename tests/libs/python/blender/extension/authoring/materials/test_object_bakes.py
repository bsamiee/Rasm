"""What a bake of an object reads of each UDIM tile, and the size a tile lies at on it."""

from collections.abc import Callable
from pathlib import Path

import bpy
import numpy
import pytest

from rasm.materials.baking.objects import ObjectBake
from rasm.materials.baking.positions import UnwrappedObject
from rasm.materials.baking.surfaces import BakeSettings, install_maps
from rasm.records.progress import run_steps
from rasm.testing.outcomes import settled
from rasm.textures.materials.listing import packaged_listing
from rasm.textures.materials.maps import MaterialFile, MaterialMaps

# --- [TYPES] ----------------------------------------------------------------------------

type Row = Callable[[str, tuple[bpy.types.Material, ...]], bpy.types.Object]

# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture
def row(linked: Callable[[bpy.types.Mesh | bpy.types.Curve], bpy.types.Object]) -> Row:
    """Lays one square meter for each material along x, each on a UDIM tile of its own."""

    def laid(name: str, materials: tuple[bpy.types.Material, ...]) -> bpy.types.Object:
        mesh = bpy.data.meshes.new(name)
        corners = [(x + across, up, 0.0) for x in range(len(materials)) for across, up in ((0, 0), (1, 0), (1, 1), (0, 1))]
        mesh.from_pydata(corners, [], [tuple(range(4 * x, 4 * x + 4)) for x in range(len(materials))])
        layer = mesh.uv_layers.new(name="Chart")
        assert layer is not None
        layer.uv.foreach_set("vector", [lane for x, y, _ in corners for lane in (x, y)])
        for material in materials:
            mesh.materials.append(material)
        mesh.polygons.foreach_set("material_index", range(len(materials)))
        return linked(mesh)

    return laid


# --- [TESTS] ----------------------------------------------------------------------------


def test_a_tile_counts_the_faces_across_its_seams(row: Row) -> None:
    """Give either tile of two squares that touch the slots of both, as each shows some texels of the other past its border."""
    held = settled(UnwrappedObject.read(bpy.context, row("Figure", (bpy.data.materials.new("Skin"), bpy.data.materials.new("Cloth")))))
    assert dict(held.tiles) == {1001: {0}, 1002: {1}}
    assert [numpy.unique(held.blank(tile).slots).tolist() for tile in held.tiles] == [[1, 2], [1, 2]]


def test_a_tile_lies_at_its_real_size(scene: bpy.types.Scene, row: Row, tmp_path: Path) -> None:
    """Repeat half a meter of surface twice along each side of a square meter, from memory and from a file."""
    receiver = row("Wall", (bpy.data.materials.new("Plaster"),))
    roughness = numpy.random.default_rng(4).uniform(0.2, 0.8, (8, 8, 1)).astype(numpy.float32)
    tile = MaterialMaps(settled(packaged_listing()), {"specular_roughness": roughness, "coverage": numpy.ones((1, 1, 1), numpy.float32)}, pitch=0.5 * scene.unit_settings.scale_length / 8)
    for shown in (tile, {1001: settled(tile.write(tmp_path / "Plaster.exr").bind(MaterialFile.read))}):
        settled(run_steps(install_maps(bpy.context, shown, receiver, name="Plaster")))
        bake = settled(ObjectBake.of(bpy.context, receiver, settings=BakeSettings(texels=16)))
        maps = settled(run_steps(bake.maps(channels=("specular_roughness",))))
        numpy.testing.assert_allclose(maps["specular_roughness"], numpy.tile(roughness, (2, 2, 1)), atol=5e-3)

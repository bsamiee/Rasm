"""Objects read as they render, and bakes shown on them with everything else in the scene left alone."""

from collections.abc import Callable
from pathlib import Path

import bpy
import numpy
import pytest

from rasm.materials.baking.objects import ObjectBake
from rasm.materials.baking.positions import UnwrappedObject
from rasm.materials.baking.surfaces import BakeSettings, install_maps
from rasm.records.progress import run_steps
from rasm.testing.listings import material_listing
from rasm.testing.outcomes import settled
from rasm.textures.materials.listing import Listing
from rasm.textures.materials.maps import MaterialFile, MaterialMaps

# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture(scope="module")
def listing(tmp_path_factory: pytest.TempPathFactory) -> Listing:
    """Read the properties the shader library declares."""
    return settled(Listing.read([material_listing(tmp_path_factory.mktemp("listing") / "materials.json")]))


@pytest.fixture
def row(linked: Callable[[bpy.types.Mesh | bpy.types.Curve], bpy.types.Object]) -> Callable[[str, tuple[bpy.types.Material | None, ...]], bpy.types.Object]:
    """Lays one square meter for each material along x, each on a UDIM tile of its own."""

    def laid(name: str, materials: tuple[bpy.types.Material | None, ...]) -> bpy.types.Object:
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


# --- [OPERATIONS] -----------------------------------------------------------------------


def drawn(listing: Listing, seed: int) -> MaterialMaps:
    """States a surface whose color varies from texel to texel."""
    color = numpy.random.default_rng(seed).random((16, 16, 4), numpy.float32)
    uniform = {"specular_roughness": 0.4, "coverage": 1.0}
    values = {name: numpy.full((1, 1, 1), value, numpy.float32) for name, value in uniform.items()}
    return MaterialMaps(listing, {"base_color": color, **values}, (16, 16), pitch=1.0 / 16.0, uv_map="Chart")


# --- [TESTS] ----------------------------------------------------------------------------


def test_an_object_is_read_as_it_renders_with_its_tiles_slots_and_paint(scene: bpy.types.Scene, row: Callable[[str, tuple[bpy.types.Material | None, ...]], bpy.types.Object]) -> None:
    """Apply what a render shows and the viewport hides, and give each texel its slot and the weight painted there."""
    receiver = row("Figure", (bpy.data.materials.new("Skin"), bpy.data.materials.new("Cloth")))
    receiver.vertex_groups.new(name="Damage").add([1, 2], 1.0, "REPLACE")
    raised = receiver.modifiers.new("Raise", "DISPLACE")
    assert isinstance(raised, bpy.types.DisplaceModifier)
    raised.strength, raised.mid_level, raised.show_viewport, raised.show_render = 0.5, 0.0, False, True
    held = settled(UnwrappedObject.read(bpy.context, receiver))
    assert dict(held.tiles) == {1001: {0}, 1002: {1}}
    first, second = (settled(run_steps(held.domain(tile, (8, 8)))) for tile in (1001, 1002))
    assert (numpy.unique(first.slots).tolist(), numpy.unique(second.slots).tolist()) == ([1], [2])
    assert numpy.unique(held.blank(1001).slots).tolist() == [1, 2]
    unit = scene.unit_settings.scale_length
    numpy.testing.assert_allclose(second.positions[0, 0], (*(numpy.array((1.0625, 0.9375, 0.5)) * unit), 1.0), rtol=1e-5)
    assert ("Damage" in first.attributes, "Unpainted" in first.attributes) == (True, False)
    numpy.testing.assert_allclose(first.attributes["Damage"][3, :, 0], (numpy.arange(8) + 0.5) / 8, atol=1e-5)
    assert (raised.show_viewport, raised.show_render) == (False, True)


def test_a_bake_leaves_the_other_wearers_of_a_material_as_they_were(row: Callable[[str, tuple[bpy.types.Material | None, ...]], bpy.types.Object], listing: Listing) -> None:
    """Give the object a copy of the shared material once, name it, and change that copy from then on."""
    skin = bpy.data.materials.new("Skin")
    receiver, statue = row("Figure", (skin,)), row("Statue", (skin,))
    assert skin.node_tree is not None
    before = {node.name for node in skin.node_tree.nodes}
    first = settled(run_steps(install_maps(bpy.context, drawn(listing, 1), receiver, name="Figure")))
    worn = receiver.material_slots[0].material
    assert worn is not None
    assert (dict(first.materials), dict(first.apart)) == ({0: worn}, {skin: worn})
    assert statue.material_slots[0].material == skin != worn
    assert {node.name for node in skin.node_tree.nodes} == before
    second = settled(run_steps(install_maps(bpy.context, drawn(listing, 2), receiver, name="Figure")))
    assert (dict(second.materials), dict(second.apart)) == ({0: worn}, {})


def test_one_tile_baked_again_leaves_the_images_of_the_others(row: Callable[[str, tuple[bpy.types.Material | None, ...]], bpy.types.Object], listing: Listing, tmp_path: Path) -> None:
    """Show both tiles on both slots through one image, and write only the tile that changed."""
    receiver = row("Figure", (bpy.data.materials.new("Skin"), bpy.data.materials.new("Cloth")))

    def shown(seeds: dict[int, int]) -> dict[str, bytes]:
        files = {tile: settled(drawn(listing, seed).write(tmp_path / f"Figure.{tile}.exr").bind(MaterialFile.read)) for tile, seed in seeds.items()}
        assert settled(run_steps(install_maps(bpy.context, files, receiver, name="Figure", slots=(0, 1)))).materials.keys() == {0, 1}
        return {path.name: path.read_bytes() for path in (tmp_path / "Figure.textures").iterdir()}

    first = shown({1001: 1, 1002: 2})
    images = {
        node.image
        for slot in receiver.material_slots
        if slot.material is not None and slot.material.node_tree is not None
        for node in slot.material.node_tree.nodes
        if isinstance(node, bpy.types.ShaderNodeTexImage)
    }
    (image,) = images
    assert image is not None
    assert {tile.number for tile in image.tiles} == {1001, 1002}
    settled(drawn(listing, 3).write(tmp_path / "Figure.1002.exr"))
    files = {tile: settled(MaterialFile.read(tmp_path / f"Figure.{tile}.exr")) for tile in (1001, 1002)}
    settled(run_steps(install_maps(bpy.context, files, receiver, name="Figure", slots=(0, 1))))
    second = {path.name: path.read_bytes() for path in (tmp_path / "Figure.textures").iterdir()}
    assert {name for name in first if first[name] != second[name]} == {"Figure_0.1002.exr"}


def test_shader_nodes_stay_in_their_material_and_are_baked_again_from_it(row: Callable[[str, tuple[bpy.types.Material | None, ...]], bpy.types.Object]) -> None:
    """Show the bake in a material of the object's own, and take a change of the nodes from the one they are in."""
    skin = bpy.data.materials.new("Skin")
    receiver, statue = row("Figure", (skin,)), row("Statue", (skin,))
    assert skin.node_tree is not None
    (paint,) = (node for node in skin.node_tree.nodes if isinstance(node, bpy.types.ShaderNodeBsdfPrincipled))
    assert paint.inputs is not None
    roughness = paint.inputs["Roughness"]
    assert isinstance(roughness, bpy.types.NodeSocketFloat)

    def baked(value: float) -> bpy.types.Material:
        roughness.default_value = value
        bake = settled(ObjectBake.of(bpy.context, receiver, settings=BakeSettings(texels=8)))
        assert dict(bake.nodes) == {0: skin}
        numpy.testing.assert_allclose(settled(run_steps(bake.maps(channels=("specular_roughness",))))["specular_roughness"], value, atol=1e-3)
        return settled(run_steps(bake.show())).materials[0]

    first = baked(0.3)
    assert (first != skin, receiver.material_slots[0].material, statue.material_slots[0].material) == (True, first, skin)
    assert baked(0.7) == first


def test_a_tile_lies_at_its_real_size(scene: bpy.types.Scene, row: Callable[[str, tuple[bpy.types.Material | None, ...]], bpy.types.Object], listing: Listing) -> None:
    """Repeat half a meter of surface twice along each side of a square meter."""
    receiver = row("Wall", (bpy.data.materials.new("Plaster"),))
    roughness = numpy.random.default_rng(4).uniform(0.2, 0.8, (8, 8, 1)).astype(numpy.float32)
    values = {"specular_roughness": roughness, "coverage": numpy.ones((1, 1, 1), numpy.float32)}
    side = 0.5 * scene.unit_settings.scale_length
    settled(run_steps(install_maps(bpy.context, MaterialMaps(listing, values, (8, 8), pitch=side / 8), receiver, name="Plaster")))
    bake = settled(ObjectBake.of(bpy.context, receiver, settings=BakeSettings(texels=16)))
    maps = settled(run_steps(bake.maps(channels=("specular_roughness",))))
    numpy.testing.assert_allclose(maps["specular_roughness"], numpy.tile(roughness, (2, 2, 1)), atol=5e-3)

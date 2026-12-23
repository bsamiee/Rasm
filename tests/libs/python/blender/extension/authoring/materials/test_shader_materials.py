"""Material bindings, UV baking and surface transport on live receivers."""

from collections.abc import Callable
from pathlib import Path

import bpy
from expression import Some
import numpy
import pytest

from rasm.addons.lifecycle.identity import Identity
from rasm.blender_host.bench.scenes import emission_plane
from rasm.blender_host.pixels import write_exr
from rasm.datablocks.evaluation.geometry import attribute_values
from rasm.datablocks.evaluation.meshes import meshed
from rasm.image_data.pixels.arrays import pixels
from rasm.materials.baking.cycles import bake_maps
from rasm.materials.baking.passes import Bake, ShaderField
from rasm.materials.shading import presets
from rasm.materials.surfaces.fields import relief, SurfaceFields
from rasm.materials.surfaces.normals import uv_frame
from rasm.materials.surfaces.outputs import install_surface
from rasm.materials.texture_maps.sets import Textured
from rasm.materials.weathering.deposition import deposition
from rasm.materials.weathering.runoff import runoff
from rasm.nodes.expressions.terms import Scalar, Term
from rasm.nodes.geometry.modifiers import attach_modifier, execute_tool
from rasm.nodes.graphs.groups import grouped
from rasm.nodes.interfaces.keys import InterfaceKeys
from rasm.nodes.trees.editing import tree_of
from rasm.testing.outcomes import settled

# --- [TYPES] ----------------------------------------------------------------------------

type Receiver = tuple[bpy.types.Object, bpy.types.Material, bpy.types.MeshUVLoopLayer]

# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture
def receiver_uv(scene: bpy.types.Scene) -> Receiver:
    """Create a quad covering one UV tile."""
    receiver, _ = emission_plane(scene, size=2.0, name="Receiver")
    mesh, material = receiver.data, receiver.active_material
    assert isinstance(mesh, bpy.types.Mesh)
    assert material is not None
    uv = mesh.uv_layers.new(do_init=False)
    assert uv is not None
    uv.uv.foreach_set("vector", (0.0, 0.0, 1.0, 0.0, 1.0, 1.0, 0.0, 1.0))
    return receiver, material, uv


# --- [TESTS] ----------------------------------------------------------------------------

# --- [BINDINGS]


def test_rebuilding_one_openpbr_material_preserves_the_others_texture_bindings(identity: Identity, scene: bpy.types.Scene) -> None:
    """Keep per-material images and native relief controls after a rebuild."""
    base, properties, direction, film, replacement = (bpy.data.images.new(label, 2, 2, float_buffer=True) for label in ("Color", "Surface", "Axis", "Film", "Alternate"))

    def authored(material: bpy.types.Material, color: bpy.types.Image) -> bpy.types.ShaderNodeTree:
        fields = SurfaceFields.sampled(color, properties, direction=direction, film=film, uv_map="Weave")
        normal, _ = relief(scene.unit_settings.scale_length, bump_m=fields.height_m)
        return settled(tree_of(settled(install_surface(material, fields.shader(normal=normal, inputs={"Specular IOR": 1.58}), identity.manifest.id))))

    first = bpy.data.materials.new("First")
    second = bpy.data.materials.new("Second")
    original = authored(first, base)
    untouched = authored(second, base)
    edited = authored(first, replacement)
    assert edited == original
    assert edited != untouched
    for tree, color in ((untouched, base), (edited, replacement)):
        assert {node.image for node in tree.nodes if isinstance(node, bpy.types.ShaderNodeTexImage)} == {color, properties, direction, film}
        assert {node.uv_map for node in tree.nodes if isinstance(node, bpy.types.ShaderNodeUVMap | bpy.types.ShaderNodeNormalMap)} == {"Weave"}
        output = next(node for node in tree.nodes if isinstance(node, bpy.types.ShaderNodeOutputMaterial) and node.is_active_output)
        shader = next(link.from_node for link in tree.links if link.to_node == output)
        assert isinstance(shader, bpy.types.ShaderNodeBsdfOpenPBR)
        assert shader.inputs is not None
        assert shader.inputs["Specular IOR"].default_value == pytest.approx(1.58)
        assert any(isinstance(link.from_node, bpy.types.ShaderNodeBump) and link.to_node == shader for link in tree.links)


def test_texture_set_retains_one_tiled_image_and_its_editable_bindings(identity: Identity, tmp_path: Path) -> None:
    """Bind both UDIM tiles of one roughness image to the native shader."""
    paths = tuple(tmp_path / f"Stone_Roughness.{tile}.exr" for tile in (1001, 1002))
    for path, roughness in zip(paths, (0.25, 0.65), strict=True):
        write_exr(path, numpy.full((4, 4, 3), roughness, dtype=numpy.float32))
    setup, _ = settled(Textured.from_paths(paths))
    tree = settled(tree_of(settled(presets.material(setup, identity))))
    assert settled(presets.stored(identity).read(tree)) == Some(setup)
    (image,) = (node.image for node in tree.nodes if isinstance(node, bpy.types.ShaderNodeTexImage))
    assert image is not None
    assert image.colorspace_settings.is_data
    assert {tile.number for tile in image.tiles} == {1001, 1002}
    shader = next(node for node in tree.nodes if isinstance(node, bpy.types.ShaderNodeBsdfOpenPBR))
    assert shader.inputs is not None
    (link,) = (wire for wire in tree.links if wire.to_socket == shader.inputs["Specular Roughness"])
    assert isinstance(link.from_node, bpy.types.ShaderNodeTexImage)
    assert link.from_node.image == image


# --- [BAKING]


def test_bake_reads_named_uv_and_restores_shared_material(scene: bpy.types.Scene, receiver_uv: Receiver) -> None:
    """Bake texel coordinates from the requested UV map and restore shared inputs."""
    receiver, material, uv = receiver_uv
    mesh = receiver.data
    assert isinstance(mesh, bpy.types.Mesh)
    original = mesh.uv_layers.new(do_init=False)
    assert original is not None
    mesh.uv_layers.active = original
    tree = settled(tree_of(material))
    original_nodes = tuple(tree.nodes)
    original_links = {(link.from_socket, link.to_socket) for link in tree.links}
    original_engine = scene.render.engine
    sibling = bpy.data.objects.new("Shared receiver", mesh)
    scene.collection.objects.link(sibling)
    sibling.location.x = 4.0
    target = bpy.data.images.new("Coordinates", 16, 16, float_buffer=True, is_data=True)
    coordinates, _ = uv_frame(uv.name)
    bake = Bake(image=target, source=ShaderField(value=coordinates))
    (result,) = settled(bake_maps(bpy.context, receiver, (bake,), uv_map=uv.name))
    plane = settled(pixels(result))
    extent = numpy.asarray(target.size)
    centers = (numpy.indices(plane.shape[:2])[::-1].transpose(1, 2, 0) + 0.5) / extent
    numpy.testing.assert_allclose(plane[..., :2], centers, atol=2e-4)
    assert receiver.material_slots[0].link == "DATA"
    assert receiver.active_material == material
    assert mesh.uv_layers.active == original
    assert receiver.data == sibling.data == mesh
    assert sibling.active_material == material
    assert tuple(tree.nodes) == original_nodes
    assert {(link.from_socket, link.to_socket) for link in tree.links} == original_links
    assert scene.render.engine == original_engine


def test_bake_resolves_signed_output_after_artist_renames_a_shared_panel_key(identity: Identity, receiver_uv: Receiver) -> None:
    """Bake a signed field through native identifiers after its display name changes."""

    @grouped(kind=bpy.types.ShaderNodeTree, panels={"height_m": ("height_m",)})
    def cut(height_m: Scalar) -> dict[str, Term]:
        return SurfaceFields(height_m=height_m).outputs(1.0)

    receiver, material, uv = receiver_uv
    depth = -0.01425
    tree = settled(tree_of(settled(install_surface(material, cut(depth), identity.manifest.id))))
    group = next(node for node in tree.nodes if isinstance(node, bpy.types.ShaderNodeGroup))
    keys = settled(InterfaceKeys.of_node(group, identity.manifest.id))
    settled(keys.socket("height_m", side="OUTPUT")).name = "Wear"
    maps = settled(bake_maps(bpy.context, receiver, {"height_m": Bake(image=(26, 13))}, uv_map=uv.name, namespace=identity.manifest.id, groups={material: group}))
    numpy.testing.assert_allclose(settled(pixels(maps["height_m"]))[..., :3], depth)


# --- [WEATHERING]


def test_deposited_mask_stays_on_receiver(identity: Identity, linked: Callable[[bpy.types.Mesh | bpy.types.Curve], bpy.types.Object]) -> None:
    """Keep the committed deposition mask attached to the receiver."""

    def panel(label: str, left: float, right: float, height: float) -> bpy.types.Object:
        mesh = bpy.data.meshes.new(label)
        mesh.from_pydata([(left, -1, height), (right, -1, height), (right, 1, height), (left, 1, height)], [], [(0, 1, 2, 3)])
        return linked(mesh)

    wall = panel("Receiver", -1.0, 1.0, 0.0)
    wall.scale.z = 2.0
    source = panel("Source", -2.0, 2.0, 1.0)
    shield = panel("Shield", -2.0, 0.0, 0.5)
    setup: dict[str, bpy.types.Object | tuple[float, ...] | float | str] = {"source": source, "blocker": shield, "reach": (0.0, 0.0, -2.0), "falloff": 1.0}
    modifier = settled(attach_modifier(deposition.group, wall, identity.manifest.id, setup | {"attribute": "exposure"}))
    tree = modifier.node_group
    assert isinstance(tree, bpy.types.GeometryNodeTree)

    def samples() -> tuple[float, ...]:
        with meshed(wall, bpy.context.evaluated_depsgraph_get(), preserve_all_data_layers=True) as held:
            return tuple(attribute_values(settled(held).attributes["exposure"]))

    assert samples() == pytest.approx((0.0, 0.5, 0.5, 0.0))
    with bpy.context.temp_override(active_object=wall, object=wall, selected_objects=[wall], selected_editable_objects=[wall]):
        settled(execute_tool(tree, identity.manifest.id, setup | {"attribute": "deposit"}))
    shield.location.z = 1.0
    assert samples() == pytest.approx((0.5,) * 4)
    wall.location.x = 8.0
    assert samples() == pytest.approx((0.0,) * 4)
    assert isinstance(wall.data, bpy.types.Mesh)
    assert tuple(attribute_values(wall.data.attributes["deposit"])) == pytest.approx((0.0, 0.5, 0.5, 0.0))


def test_runoff_divides_between_intakes(identity: Identity, linked: Callable[[bpy.types.Mesh | bpy.types.Curve], bpy.types.Object]) -> None:
    """Conserve the deposited film as an outlet moves between two guides."""
    panel = bpy.data.meshes.new("Wall")
    panel.from_pydata([(x, 0, z) for z in (0, 0.25, 0.5) for x in (-0.4, -0.2, 0.2, 0.4)], [], [(i, i + 1, i + 5, i + 4) for i in (0, 1, 2, 4, 5, 6)])
    wall = linked(panel)
    donor = bpy.data.meshes.new("Outlet")
    donor.from_pydata([(0, -0.1, 0.45)], [], [])
    source = linked(donor)
    tracks = bpy.data.curves.new("Guides", "CURVE")
    tracks.dimensions = "3D"
    for x in (-0.2, 0.2):
        track = tracks.splines.new("POLY")
        track.points.add(1)
        track.points.foreach_set("co", (x, 0.0, 0.45, 1.0, x, 0.0, 0.0, 1.0))
    settled(
        attach_modifier(
            runoff.group,
            wall,
            identity.manifest.id,
            {"source": source, "release": (0.0, 0.2, 0.0), "gravity": (0.0, 0.0, -1.0), "attribute": "film", "guides": linked(tracks), "intake": 0.25, "breakup": 0.0, "uptake": 1.0},
        )
    )

    def wet(x: float) -> tuple[float, float]:
        source.location.x = x
        with meshed(wall, bpy.context.evaluated_depsgraph_get(), preserve_all_data_layers=True) as held:
            values = attribute_values(settled(held).attributes["film"])
            return float(values[1]), float(values[2])

    left, dry = wet(-0.2)
    assert 0.0 < left < 1.0
    assert dry == 0.0
    assert wet(0.0) == pytest.approx((left / 2.0, left / 2.0))
    assert wet(0.2) == pytest.approx((0.0, left))

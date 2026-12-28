"""Material bindings, UV baking and surface transport on live receivers."""

from collections.abc import Callable
from contextlib import ExitStack
import math
from pathlib import Path

import bpy
import msgspec
import numpy
from numpy.typing import NDArray
import OpenImageIO
import pytest

from rasm.addons.addon import Addon
from rasm.blender_host.scenes import emission_plane
from rasm.datablocks.evaluation.geometry import attribute_values
from rasm.datablocks.evaluation.meshes import evaluated_mesh
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.image_data.pixels import read_pixels
from rasm.materials.baking.cycles import bake_maps
from rasm.materials.baking.nodes import node_losses, node_surface
from rasm.materials.baking.passes import Bake
from rasm.materials.baking.positions import SurfaceDomain, UnwrappedObject
from rasm.materials.baking.surfaces import install_maps
from rasm.materials.surfaces.fields import relief, SurfaceFields
from rasm.materials.surfaces.normals import uv_frame
from rasm.materials.surfaces.outputs import install_surface
from rasm.materials.texture_maps.sets import Textured
from rasm.materials.weathering.deposition import deposition
from rasm.materials.weathering.runoff import runoff
from rasm.nodes.expressions.values import Input
from rasm.nodes.geometry.modifiers import attach_modifier, run_node_tool
from rasm.nodes.groups.functions import node_group
from rasm.nodes.trees.editing import tree_of
from rasm.nodes.trees.keys import KeyedTree
from rasm.records.progress import run_steps
from rasm.testing.outcomes import settled
from rasm.testing.shaders import material_listing
from rasm.textures.materials.listing import Listing
from rasm.textures.materials.maps import MaterialMaps, Window

# --- [TYPES] ----------------------------------------------------------------------------

type Receiver = tuple[bpy.types.Object, bpy.types.Material, bpy.types.MeshUVLoopLayer]


class _Cut(msgspec.Struct, frozen=True, kw_only=True):
    """Depth of a cut below the surface."""

    depth_m: Input[float] = 0.0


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


@pytest.fixture(scope="module")
def listing(tmp_path_factory: pytest.TempPathFactory) -> Listing:
    """Read the properties the shader library declares."""
    return settled(Listing.read([material_listing(tmp_path_factory.mktemp("listing") / "materials.json")]))


# --- [OPERATIONS] -----------------------------------------------------------------------


def stored(listing: Listing, /, **values: object) -> MaterialMaps:
    """States properties as planes, or as one value everywhere."""
    planes = {name: numpy.asarray(value, numpy.float32) for name, value in values.items()}
    return MaterialMaps(listing, {name: plane if plane.ndim == 3 else plane.reshape(1, 1, -1) for name, plane in planes.items()})


def texels(receiver: bpy.types.Object, uv_map: str) -> SurfaceDomain:
    """Reads an object and measures eight texels a side of its first UDIM tile."""
    return settled(UnwrappedObject.read(bpy.context, receiver, uv_map=uv_map).bind(lambda held: held.domain(1001, (8, 8))))


def default(socket: bpy.types.NodeSocket) -> NDArray[numpy.float64]:
    """Read a socket's own value as components."""
    return numpy.ravel(numpy.asarray(settled(Descriptor.resolve(socket, "default_value", bpy.types.Property)).read(socket), numpy.float64))


# --- [TESTS] ----------------------------------------------------------------------------

# --- [BINDINGS]


def test_rebuilding_one_openpbr_material_preserves_the_others_texture_bindings(addon: Addon, scene: bpy.types.Scene, listing: Listing) -> None:
    """Keep per-material images and native relief controls after a rebuild."""
    draw = numpy.random.default_rng(8)
    shared = {"height": draw.random((2, 2, 1)), "specular_roughness": draw.random((2, 2, 1)), "thin_film_weight": draw.random((2, 2, 1))}

    def authored(material: bpy.types.Material, color: NDArray[numpy.float64]) -> bpy.types.ShaderNodeTree:
        fields = SurfaceFields.from_maps(stored(listing, base_color=color, **shared), uv_map="Weave", name="Panel")
        normal, _ = relief(scene.unit_settings.scale_length, bump_m=fields.height_m)
        return settled(tree_of(settled(install_surface(material, fields.shader(normal=normal, inputs={"Specular IOR": 1.58}), addon.manifest.id))))

    def images(tree: bpy.types.ShaderNodeTree) -> set[bpy.types.Image | None]:
        return {node.image for node in tree.nodes if isinstance(node, bpy.types.ShaderNodeTexImage)}

    base, replacement = draw.random((2, 2, 2, 4))
    first, second = map(bpy.data.materials.new, ("First", "Second"))
    original = authored(first, base)
    untouched = authored(second, base)
    edited = authored(first, replacement)
    assert edited == original
    assert edited != untouched
    assert len(images(untouched) & images(edited)) == 1
    assert len(images(untouched) ^ images(edited)) == 2
    for tree in (untouched, edited):
        assert {node.uv_map for node in tree.nodes if isinstance(node, bpy.types.ShaderNodeUVMap | bpy.types.ShaderNodeNormalMap)} == {"Weave"}
        output = next(node for node in tree.nodes if isinstance(node, bpy.types.ShaderNodeOutputMaterial) and node.is_active_output)
        shader = next(link.from_node for link in tree.links if link.to_node == output)
        assert isinstance(shader, bpy.types.ShaderNodeBsdfOpenPBR)
        assert shader.inputs is not None
        assert shader.inputs["Specular IOR"].default_value == pytest.approx(1.58)
        assert any(isinstance(link.from_node, bpy.types.ShaderNodeBump) and link.to_node == shader for link in tree.links)


def test_baked_surface_reaches_every_openpbr_input_in_scene_units(addon: Addon, listing: Listing) -> None:
    """Convert uniform meters, luminance and Abbe number, link varying properties, and keep element identities whole."""
    meters_per_unit, white, radius, dispersion, thickness = 0.01, 250.0, (0.004, 0.002, 0.001), 0.02, 0.03
    draw = numpy.random.default_rng(3)
    varying = {
        name: draw.uniform(0.1, 0.9, (4, 4, listing.channels[name].lanes))
        for name in ("base_color", "height", "specular_roughness", "anisotropy", "coat_roughness", "coat_ior", "coat_height", "subsurface_color", "oxide", "resolved_roughness")
    }
    maps = stored(
        listing,
        **varying,
        coat_color=numpy.dstack((numpy.broadcast_to((0.3, 0.4, 0.5), (4, 4, 3)), draw.uniform(0.1, 0.9, (4, 4)))),
        element=draw.integers(0, 2**16, (4, 4, 2)),
        specular_color=(0.9, 0.8, 0.7, 0.6),
        edge_tint=(0.9, 0.8, 0.7),
        transmission_color=(0.5, 0.6, 0.7, 0.8),
        scattering=(0.1, 0.2, 0.3, -0.4),
        subsurface_radius_scale=(*radius, 0.25),
        fuzz_color=(0.7, 0.6, 0.5, 0.4),
        emission_color=(1.0, 0.5, 0.25, 500.0),
        specular_ior=1.31,
        dispersion=dispersion,
        transmission_depth=0.05,
        thickness=thickness,
        coat_darkening=0.75,
        fuzz_roughness=0.35,
        thin_film_weight=0.65,
        thin_film_thickness=0.42,
        thin_film_ior=1.7,
        conductor_weight=0.6,
        geometry_thin_walled=1.0,
    )
    fields = SurfaceFields.from_maps(maps, uv_map="Chart", name="Body", white_luminance=white)
    placed = fields.outputs(meters_per_unit)
    material = settled(install_surface(bpy.data.materials.new("Body"), placed["surface"], addon.manifest.id, displacement=placed["displacement"], thickness=placed["thickness"]))
    tree = settled(tree_of(material))
    shader = next(node for node in tree.nodes if isinstance(node, bpy.types.ShaderNodeBsdfOpenPBR))
    assert shader.inputs is not None
    literal = {
        "Specular Weight": 0.6,
        "Specular Color": (0.9, 0.8, 0.7, 1.0),
        "Specular IOR": 1.31,
        "Transmission Weight": 0.8,
        "Transmission Color": (0.5, 0.6, 0.7, 1.0),
        "Transmission Depth": 5.0,
        "Transmission Scatter": (-0.1 * math.log(0.5), -0.2 * math.log(0.6), -0.3 * math.log(0.7), 1.0),
        "Transmission Scatter Anisotropy": -0.4,
        "Subsurface Scatter Anisotropy": 0.25,
        "Coat Color": (0.3, 0.4, 0.5, 1.0),
        "Coat Darkening": 0.75,
        "Fuzz Weight": 0.4,
        "Fuzz Color": (0.7, 0.6, 0.5, 1.0),
        "Fuzz Roughness": 0.35,
        "Emission Color": (1.0, 0.5, 0.25, 1.0),
        "Emission Luminance": 2.0,
        "Thin Film Weight": 0.65,
        "Thin Film Thickness": 0.42,
        "Thin Film IOR": 1.7,
        "Geometry Thin Walled": True,
    }
    linked = {link.to_socket.name for link in tree.links if link.to_node == shader and link.to_socket is not None}
    stated = {socket.name: default(socket) for socket in shader.inputs}
    assert not linked & literal.keys()
    for name, value in literal.items():
        numpy.testing.assert_allclose(stated[name], numpy.ravel(value), atol=1e-6, err_msg=name)
    numpy.testing.assert_allclose(stated["Subsurface Radius Scale"][:3] * stated["Subsurface Radius"] * meters_per_unit, radius, rtol=1e-5)
    numpy.testing.assert_allclose(stated["Transmission Dispersion Scale"] / stated["Transmission Dispersion Abbe Number"], dispersion, rtol=1e-5)
    assert linked >= {"Base Color", "Specular Roughness", "Coat Weight", "Coat Roughness", "Coat IOR", "Geometry Coat Normal", "Subsurface Color", "Subsurface Weight"}
    output = tree.get_output_node("ALL")
    assert output is not None
    numpy.testing.assert_allclose(default(output.inputs["Thickness"]), thickness / meters_per_unit, rtol=1e-5)
    assert fields.base_color is placed["base_color"]
    assert fields.element is placed["element"]
    assert "oxide" in placed


@pytest.mark.parametrize("varying", [False, True])
def test_lobe_widths_and_medium_survive_the_node_conversion(receiver_uv: Receiver, listing: Listing, *, varying: bool) -> None:
    """Return the authored roughness, anisotropy, extinction and scattering from uniform and varying properties alike."""
    receiver, _, uv = receiver_uv
    roughness, anisotropy, depth = 0.55, 0.6, 0.04
    color, albedo = numpy.array((0.02, 0.3, 0.9)), numpy.array((0.9, 0.5, 0.2))
    narrowing = (1.0 - anisotropy) ** 2
    uniform = {
        "specular_roughness": roughness,
        "anisotropy": ((1.0 - narrowing) / (1.0 + narrowing), 0.0),
        "transmission_color": (*color, 1.0),
        "scattering": (*albedo, 0.0),
        "transmission_depth": depth,
    }
    planes = {name: numpy.tile(numpy.ravel(value), (4, 4, 1)) for name, value in uniform.items()} if varying else uniform
    for values in planes.values() if varying else ():
        numpy.asarray(values)[0] *= 0.5
    placed = SurfaceFields.from_maps(stored(listing, **planes), uv_map=uv.name, name="Lobe").outputs(1.0)
    names = ("roughness", "anisotropy", "transmission_color", "transmission_scatter", "transmission_depth_m")
    bakes = {name: Bake(image=(4, 4), source=placed[name]) for name in names}
    images = settled(run_steps(bake_maps(bpy.context, receiver, bakes, uv_map=uv.name)))
    width, stretch, body, scattered, reach = (settled(read_pixels(images[name]))[2, 2, :3] for name in names)
    assert (width[0], stretch[0]) == pytest.approx((roughness, anisotropy), abs=2e-3)
    extinction = -numpy.log(color) / depth
    numpy.testing.assert_allclose(-numpy.log(body) / reach, extinction, rtol=1e-2)
    numpy.testing.assert_allclose(scattered / reach, albedo * extinction, rtol=1e-2)
    assert scattered.max() <= 1.0


def test_coat_color_deepens_with_the_height_laid_on_the_body(listing: Listing) -> None:
    """Absorb by the coat's real depth, and lay a coat of unstated height on the body's own relief."""
    color, reference, pooled = numpy.array((0.8, 0.5, 0.2)), 0.0005, 0.002
    maps = stored(listing, coat_color=(*color, 1.0), coat_thickness=reference, height=0.01, coat_height=0.01 + pooled)
    glazed = SurfaceFields.from_maps(maps, uv_map="Chart", name="Glaze")
    coat = glazed.coat
    assert glazed.outputs(1.0)["coarse_m"] == pytest.approx(0.01 + pooled, rel=1e-4)
    assert coat is not None
    assert coat.thickness_m == pytest.approx(pooled, rel=1e-4)
    numpy.testing.assert_allclose(numpy.asarray(coat.color)[:3], color ** (pooled / reference), rtol=1e-3)
    level = SurfaceFields.from_maps(stored(listing, coat_color=(*color, 1.0), height=0.01), uv_map="Chart", name="Glaze")
    assert level.coat is not None
    assert level.coat.height_m is None
    assert level.outputs(1.0)["coarse_m"] == pytest.approx(0.01, rel=1e-4)


def test_a_colored_haze_takes_its_share_and_no_closure_reflects_more_than_all_light(listing: Listing) -> None:
    """Divide copper between two highlights that together stay copper, as an input above 1 is cut off."""
    copper, color, share = numpy.array((0.95, 0.64, 0.54)), numpy.array((1.0, 0.6, 0.4)), 0.5
    haze = SurfaceFields.from_maps(stored(listing, base_color=copper, base_metalness=1.0, haze=(*color, share), haze_roughness=0.6), uv_map="Chart", name="Copper").haze
    assert haze is not None
    tint = numpy.asarray(haze.color)[:3]
    numpy.testing.assert_allclose(haze.weight * tint, share * color, rtol=1e-5)
    assert (copper * tint).max() <= 1.0
    assert (copper * (1.0 - share * color)).max() <= 1.0 - haze.weight


def test_element_identity_bakes_to_one_exact_value_per_element(receiver_uv: Receiver, listing: Listing) -> None:
    """Sample identities through the material without blending neighbors."""
    receiver, _, uv = receiver_uv
    elements = numpy.array(((7, 2**31), (2**32 - 1, 2**24 + 1)), numpy.uint32)
    halves = elements.astype("<u4").view("<u2").reshape(2, 2, 2)
    element = SurfaceFields.from_maps(stored(listing, element=halves), uv_map=uv.name, name="Units").element
    image = settled(run_steps(bake_maps(bpy.context, receiver, {"element": Bake(image=(8, 8), source=element)}, uv_map=uv.name)))["element"]
    expected = numpy.kron(elements / 2.0**32, numpy.ones((4, 4)))
    numpy.testing.assert_allclose(settled(read_pixels(image))[..., 0], expected, atol=2.0**-10)


def test_texture_set_retains_one_tiled_image_and_its_editable_bindings(addon: Addon, tmp_path: Path) -> None:
    """Bind both UDIM tiles of one roughness image to the native shader."""
    paths = tuple(tmp_path / f"Stone_Roughness.{tile}.exr" for tile in (1001, 1002))
    for path, roughness in zip(paths, (0.25, 0.65), strict=True):
        assert OpenImageIO.ImageBuf(numpy.full((4, 4, 3), roughness, dtype=numpy.float32)).write(str(path))
    setup, _ = settled(Textured.from_paths(paths))
    shader, displacement = setup.shader()
    material = settled(install_surface(bpy.data.materials.new("Stone"), shader, addon.manifest.id, displacement=displacement))
    tree = settled(tree_of(material))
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
    images = settled(run_steps(bake_maps(bpy.context, receiver, {"coordinates": Bake(image=target, source=coordinates)}, uv_map=uv.name)))
    assert images == {"coordinates": target}
    plane = settled(read_pixels(target))[::-1]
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


def test_bake_resolves_signed_output_after_artist_renames_a_shared_panel_key(addon: Addon, receiver_uv: Receiver) -> None:
    """Bake a signed field through native identifiers after its display name changes."""

    @node_group(bpy.types.ShaderNodeTree)
    def cut(height_m: _Cut) -> dict[str, Input]:
        return SurfaceFields(height_m=height_m.depth_m).outputs(1.0)

    receiver, material, uv = receiver_uv
    depth = -0.01425
    tree = settled(tree_of(settled(install_surface(material, cut(_Cut(depth_m=depth)), addon.manifest.id))))
    group = next(node for node in tree.nodes if isinstance(node, bpy.types.ShaderNodeGroup))
    keys = settled(KeyedTree.used_by(group, addon.manifest.id))
    settled(keys.interface_socket("height_m", side="OUTPUT")).name = "Wear"
    maps = settled(run_steps(bake_maps(bpy.context, receiver, {"height_m": Bake(image=(26, 13))}, uv_map=uv.name, namespace=addon.manifest.id, groups={material: group})))
    numpy.testing.assert_allclose(settled(read_pixels(maps["height_m"]))[..., :3], depth)


@pytest.fixture
def live_receiver(receiver_uv: Receiver) -> Receiver:
    """Wear a group that lays paint over bare metal, all paint at the left edge and all metal at the right, on a surface the material raises."""
    receiver, material, uv = receiver_uv
    group = bpy.data.node_groups.new("Worn paint", "ShaderNodeTree")
    assert group.interface is not None
    group.interface.new_socket("Worn", in_out="INPUT", socket_type="NodeSocketFloat")
    group.interface.new_socket("Shader", in_out="OUTPUT", socket_type="NodeSocketShader")
    kinds = ("NodeGroupInput", "ShaderNodeBsdfPrincipled", "ShaderNodeBsdfMetallic", "ShaderNodeMixShader", "NodeGroupOutput")
    entry, paint, metal, mix, ending = (group.nodes.new(kind) for kind in kinds)
    metal.fresnel_type = "F82"
    for node, values in (
        (paint, {"Base Color": (0.6, 0.1, 0.05, 1.0), "Roughness": 0.5, "Coat Weight": 0.8, "Coat Roughness": 0.1}),
        (metal, {"Base Color": (0.9, 0.7, 0.4, 1.0), "Edge Tint": (1.0, 1.0, 1.0, 1.0), "Roughness": 0.2}),
    ):
        for name, value in values.items():
            node.inputs[name].default_value = value
    for source, target in ((entry.outputs[0], mix.inputs[0]), (paint.outputs[0], mix.inputs[1]), (metal.outputs[0], mix.inputs[2]), (mix.outputs[0], ending.inputs[0])):
        group.links.new(source, target)
    tree = settled(tree_of(material))
    tree.nodes.clear()
    chart, lanes, worn, offset, output = (tree.nodes.new(kind) for kind in ("ShaderNodeUVMap", "ShaderNodeSeparateXYZ", "ShaderNodeGroup", "ShaderNodeDisplacement", "ShaderNodeOutputMaterial"))
    chart.uv_map, worn.node_tree, offset.space = uv.name, group, "WORLD"
    for name, value in (("Height", 0.3), ("Midlevel", 0.1), ("Scale", 0.02)):
        offset.inputs[name].default_value = value
    for source, target in ((chart.outputs[0], lanes.inputs[0]), (lanes.outputs["X"], worn.inputs[0]), (worn.outputs[0], output.inputs["Surface"]), (offset.outputs[0], output.inputs["Displacement"])):
        tree.links.new(source, target)
    return receiver, material, uv


def shaded(receiver: bpy.types.Object, uv_map: str, listing: Listing, window: Window | None = None) -> MaterialMaps:
    """Bake what the first slot of an object wears."""
    material = receiver.material_slots[0].material
    assert material is not None
    with ExitStack() as scope:
        return settled(settled(node_surface(scope, bpy.context, texels(receiver, uv_map), {0: material}, listing=listing)).maps(window=window))


def test_live_closures_share_every_texel_by_the_light_of_each(live_receiver: Receiver, scene: bpy.types.Scene, listing: Listing) -> None:
    """Keep the colors of paint and metal apart, divide the highlight between them, and state relief in meters."""
    receiver, material, uv = live_receiver
    tree = settled(tree_of(material))
    wired = {(link.from_socket, link.to_socket) for link in tree.links}
    maps = shaded(receiver, uv.name, listing)
    worn = (numpy.arange(8) + 0.5) / 8
    mirrored = 0.04 * (1.0 - worn)[:, None], worn[:, None] * (0.9, 0.7, 0.4)
    taken = mirrored[0] / (mirrored[0] + mirrored[1])
    expected = {
        "base_color": numpy.tile((0.6, 0.1, 0.05, 1.0), (8, 1)),
        "conductor": numpy.column_stack((numpy.tile((0.9, 0.7, 0.4), (8, 1)), worn)),
        "specular_roughness": numpy.full((8, 1), 0.2),
        "haze_roughness": numpy.full((8, 1), 0.5),
        "coat_color": numpy.column_stack((numpy.ones((8, 3)), 0.8 * (1.0 - worn))),
        "coat_roughness": numpy.full((8, 1), 0.1),
        "height": numpy.full((8, 1), 0.004 * scene.unit_settings.scale_length),
    }
    for name, values in expected.items():
        numpy.testing.assert_allclose(numpy.broadcast_to(maps[name], (8, 8, values.shape[-1]))[4], values, rtol=3e-3, atol=1e-4, err_msg=name)
    numpy.testing.assert_allclose((maps["haze"][..., :3] * maps["haze"][..., 3:])[4], taken, rtol=5e-3)
    assert (maps.uv_map, maps.pitch) == (uv.name, pytest.approx(0.25 * scene.unit_settings.scale_length, rel=1e-3))
    assert {(link.from_socket, link.to_socket) for link in tree.links} == wired


def test_two_windows_of_a_live_material_meet(live_receiver: Receiver, listing: Listing) -> None:
    """Read each half of a tile apart and find the texels of the whole."""
    receiver, _, uv = live_receiver
    whole, *halves = (shaded(receiver, uv.name, listing, window) for window in (None, Window(0, 0, 3, 8), Window(3, 0, 5, 8)))
    for name in ("conductor", "haze"):
        numpy.testing.assert_allclose(numpy.concatenate([part[name] for part in halves], axis=1), whole[name], atol=1e-5, err_msg=name)


def test_a_live_bake_stopped_halfway_leaves_the_file_as_it_was(live_receiver: Receiver, scene: bpy.types.Scene, listing: Listing) -> None:
    """Give the artist the object back at every step, and keep nothing once the bake is closed."""
    receiver, material, uv = live_receiver
    domain = texels(receiver, uv.name)

    def held() -> tuple[object, ...]:
        slot = receiver.material_slots[0]
        return receiver.data, slot.material, slot.link, len(receiver.modifiers), scene.render.engine, scene.cycles.samples, len(scene.view_layers), len(scene.collection.children)

    before, blocks = held(), len(tuple(bpy.data.all_ids))
    with ExitStack() as scope:
        steps = settled(node_surface(scope, bpy.context, domain, {0: material}, listing=listing)).reading()
        assert 0.0 < next(steps) < 1.0
        assert held() == before
        steps.close()
    assert (held(), len(tuple(bpy.data.all_ids))) == (before, blocks)


def test_a_live_bake_keeps_the_sign_of_a_highlight_along_v(live_receiver: Receiver, listing: Listing) -> None:
    """Turn the stretch of the paint a quarter from U, which a color socket would store as 0."""
    receiver, material, uv = live_receiver
    (worn,) = (node for node in settled(tree_of(material)).nodes if isinstance(node, bpy.types.ShaderNodeGroup))
    assert worn.node_tree is not None
    (paint,) = (node for node in worn.node_tree.nodes if isinstance(node, bpy.types.ShaderNodeBsdfPrincipled))
    paint.inputs["Anisotropic"].default_value, paint.inputs["Anisotropic Rotation"].default_value = 0.5, 0.25
    along = worn.node_tree.nodes.new("ShaderNodeTangent")
    along.direction_type, along.uv_map = "UV_MAP", uv.name
    worn.node_tree.links.new(along.outputs[0], paint.inputs["Tangent"])
    narrow = (1.0 - 0.9 * 0.5) ** 2
    numpy.testing.assert_allclose(shaded(receiver, uv.name, listing)["haze_anisotropy"][4, 4], ((narrow - 1.0) / (narrow + 1.0), 0.0), atol=2e-3)


def test_a_closure_nothing_describes_is_named_and_the_rest_baked(live_receiver: Receiver, listing: Listing) -> None:
    """Let a matte body of its color stand in for hair beside closures that bake as they are."""
    receiver, material, uv = live_receiver
    tree = settled(tree_of(material))
    hair, both = tree.nodes.new("ShaderNodeBsdfHair"), tree.nodes.new("ShaderNodeMixShader")
    hair.inputs["Color"].default_value, both.inputs[0].default_value = (0.2, 0.3, 0.4, 1.0), 1.0
    (output,) = (node for node in tree.nodes if isinstance(node, bpy.types.ShaderNodeOutputMaterial))
    tree.links.new(output.inputs["Surface"].links[0].from_socket, both.inputs[1])
    tree.links.new(hair.outputs[0], both.inputs[2])
    tree.links.new(both.outputs[0], output.inputs["Surface"])
    assert [loss.subject for loss in node_losses((material, material))] == [material]
    numpy.testing.assert_allclose(shaded(receiver, uv.name, listing)["base_color"][0, 0], (0.2, 0.3, 0.4, 1.0), atol=1e-4)


def test_a_live_bake_shown_again_bakes_the_same(addon: Addon, live_receiver: Receiver, listing: Listing) -> None:
    """Lose nothing between a live material, its maps and the material made from them."""
    receiver, _, uv = live_receiver
    first = shaded(receiver, uv.name, listing)
    settled(install_maps(bpy.context, first, receiver, name="Again", namespace=addon.manifest.id))
    second = shaded(receiver, uv.name, listing)
    for name in ("base_color", "conductor", "specular_color", "specular_roughness", "specular_ior", "coat_color", "coat_roughness", "geometry_opacity"):
        numpy.testing.assert_allclose(*numpy.broadcast_arrays(second[name], first[name]), rtol=5e-3, atol=2e-3, err_msg=name)


# --- [WEATHERING]


def test_deposited_mask_stays_on_receiver(addon: Addon, linked: Callable[[bpy.types.Mesh | bpy.types.Curve], bpy.types.Object]) -> None:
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
    modifier = settled(attach_modifier(deposition.group, wall, addon.manifest.id, setup | {"attribute": "exposure"}))
    tree = modifier.node_group
    assert isinstance(tree, bpy.types.GeometryNodeTree)

    def samples() -> tuple[float, ...]:
        with evaluated_mesh(wall, bpy.context.evaluated_depsgraph_get(), preserve_all_data_layers=True) as held:
            return tuple(attribute_values(settled(held).attributes["exposure"]))

    assert samples() == pytest.approx((0.0, 0.5, 0.5, 0.0))
    with bpy.context.temp_override(active_object=wall, object=wall, selected_objects=[wall], selected_editable_objects=[wall]):
        settled(run_node_tool(tree, addon.manifest.id, setup | {"attribute": "deposit"}))
    shield.location.z = 1.0
    assert samples() == pytest.approx((0.5,) * 4)
    wall.location.x = 8.0
    assert samples() == pytest.approx((0.0,) * 4)
    assert isinstance(wall.data, bpy.types.Mesh)
    assert tuple(attribute_values(wall.data.attributes["deposit"])) == pytest.approx((0.0, 0.5, 0.5, 0.0))


def test_runoff_divides_between_intakes(addon: Addon, linked: Callable[[bpy.types.Mesh | bpy.types.Curve], bpy.types.Object]) -> None:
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
            addon.manifest.id,
            {
                "source": source,
                "gravity": (0.0, 0.0, -1.0),
                "attribute": "film",
                "release_reach": (0.0, 0.2, 0.0),
                "film_guides": linked(tracks),
                "film_intake": 0.25,
                "film_breakup": 0.0,
                "film_uptake": 1.0,
            },
        )
    )

    def wet(x: float) -> tuple[float, float]:
        source.location.x = x
        with evaluated_mesh(wall, bpy.context.evaluated_depsgraph_get(), preserve_all_data_layers=True) as held:
            values = attribute_values(settled(held).attributes["film"])
            return float(values[1]), float(values[2])

    left, dry = wet(-0.2)
    assert 0.0 < left < 1.0
    assert dry == 0.0
    assert wet(0.0) == pytest.approx((left / 2.0, left / 2.0))
    assert wet(0.2) == pytest.approx((0.0, left))

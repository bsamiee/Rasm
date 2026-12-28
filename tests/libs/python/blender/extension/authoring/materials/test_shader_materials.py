"""Baked surfaces in shader nodes, and live nodes baked back into properties."""

from collections.abc import Mapping
from contextlib import ExitStack
import math
from pathlib import Path
from typing import Annotated

import bpy
import msgspec
import numpy
from numpy.typing import NDArray
import OpenImageIO
import pytest

from rasm.addons.addon import Addon
from rasm.blender_host.scenes import emission_plane
from rasm.datablocks.ids.references import IdName
from rasm.image_data.pixels import read_pixels
from rasm.materials.baking.cycles import Bake, bake_maps
from rasm.materials.baking.nodes import node_surface
from rasm.materials.baking.positions import UnwrappedObject
from rasm.materials.surfaces.closures import closures
from rasm.materials.surfaces.fields import SurfaceFields
from rasm.materials.surfaces.normals import uv_frame
from rasm.materials.surfaces.outputs import install_surface, sheet_mesh
from rasm.materials.texture_maps.sets import Textured
from rasm.nodes.expressions.values import Expr, Input
from rasm.nodes.groups.definitions import node_group
from rasm.nodes.trees.editing import tree_of
from rasm.nodes.trees.keys import KeyedTree
from rasm.records.progress import run_steps
from rasm.testing.outcomes import settled
from rasm.textures.materials.listing import packaged_listing
from rasm.textures.materials.maps import MaterialMaps

# --- [TYPES] ----------------------------------------------------------------------------

type Receiver = tuple[bpy.types.Object, bpy.types.Material, bpy.types.MeshUVLoopLayer]


class _Cut(msgspec.Struct, frozen=True, kw_only=True):
    """Depth of a cut below the surface."""

    depth: Input[float] = 0.0


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [NODES]


def worn_paint(uv_map: str, paint: Mapping[str, Input]) -> dict[str, Input]:
    """State a group that lays paint over bare metal, all paint at the left edge and all metal at the right."""

    @node_group(bpy.types.ShaderNodeTree)
    def laid(worn: Expr) -> Annotated[Expr, bpy.types.NodeSocketShader]:
        coated: dict[str | int, Input] = {"Base Color": (0.6, 0.1, 0.05, 1.0), "Roughness": 0.5, "Coat Weight": 0.8, "Coat Roughness": 0.1, **paint}
        bare: tuple[tuple[str | int, Input], ...] = (("Base Color", (0.9, 0.7, 0.4, 1.0)), ("Edge Tint", (1.0, 1.0, 1.0, 1.0)), ("Roughness", 0.2))
        body = Expr(kind=bpy.types.ShaderNodeBsdfPrincipled, inputs=tuple(coated.items()), socket=0, socket_type=bpy.types.NodeSocketShader)
        metal = Expr(kind=bpy.types.ShaderNodeBsdfMetallic, inputs=bare, members={"fresnel_type": "F82"}, socket=0, socket_type=bpy.types.NodeSocketShader)
        return Expr.of(bpy.types.ShaderNodeMixShader, worn, body, metal, socket_type=bpy.types.NodeSocketShader)

    return {"surface": laid(uv_frame(uv_map)[0]["X"])}


def shown(node: bpy.types.Node, name: str) -> NDArray[numpy.float64]:
    """Read the components of an input that nothing is linked to."""
    return numpy.ravel(numpy.asarray(node.path_resolve(f'inputs["{name}"].default_value'), numpy.float64))


def only(tree: bpy.types.NodeTree, kind: type[bpy.types.Node]) -> bpy.types.Node:
    """Find the one node of a class."""
    (found,) = (node for node in tree.nodes if node.bl_idname == kind.__name__)
    return found


# --- [MAPS]


def stored(**values: object) -> MaterialMaps:
    """States properties as planes, or as one value everywhere."""
    planes = {name: numpy.asarray(value, numpy.float32) for name, value in values.items()}
    return MaterialMaps(settled(packaged_listing()), {name: plane if plane.ndim == 3 else plane.reshape(1, 1, -1) for name, plane in planes.items()})


def _bakeable(value: Input, /) -> Expr | float | tuple[float, ...]:
    """What a bake takes of a property: an output of a graph, a number, or the three lanes of a color."""
    if isinstance(value, Expr):
        return value
    assert not isinstance(value, IdName | str | None)
    return tuple(map(float, value[:3])) if isinstance(value, tuple) else value


def shaded(receiver: bpy.types.Object, uv_map: str) -> MaterialMaps:
    """Bake what the first slot of an object wears over eight texels a side of its first UDIM tile."""
    material = receiver.material_slots[0].material
    assert material is not None
    domain = settled(UnwrappedObject.read(bpy.context, receiver, uv_map=uv_map).bind(lambda held: run_steps(held.domain(1001, (8, 8)))))
    with ExitStack() as scope:
        return settled(node_surface(scope, bpy.context, domain, {0: material}).bind(lambda raster: raster.maps()))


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

# --- [SHADING]


def test_rebuilding_one_openpbr_material_preserves_the_others_texture_bindings(addon: Addon, scene: bpy.types.Scene) -> None:
    """Keep per-material images and native relief controls after a rebuild."""
    draw = numpy.random.default_rng(8)
    shared = {"height": draw.random((2, 2, 1)), "specular_roughness": draw.random((2, 2, 1)), "thin_film_weight": draw.random((2, 2, 1))}

    def authored(material: bpy.types.Material, color: NDArray[numpy.float64]) -> bpy.types.ShaderNodeTree:
        fields = SurfaceFields.from_maps(stored(base_color=color, **shared), uv_map="Weave", name="Panel")
        placed = msgspec.structs.replace(fields, specular_ior=1.58).outputs(scene.unit_settings.scale_length, mesh_height=0.0)
        return settled(tree_of(settled(install_surface(material, placed, addon.manifest.id))))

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
        output = tree.get_output_node("ALL")
        shader = next(link.from_node for link in tree.links if link.to_node == output)
        assert isinstance(shader, bpy.types.ShaderNodeBsdfOpenPBR)
        assert shown(shader, "Specular IOR") == pytest.approx(1.58)
        assert any(isinstance(link.from_node, bpy.types.ShaderNodeBump) and link.to_node == shader for link in tree.links)


def test_baked_surface_reaches_every_openpbr_input_in_scene_units(addon: Addon) -> None:
    """Convert uniform meters, luminance and Abbe number, link varying properties, and keep element identities whole."""
    meters_per_unit, white, radius, dispersion, thickness = 0.01, 250.0, (0.004, 0.002, 0.001), 0.02, 0.03
    draw = numpy.random.default_rng(3)
    lanes = {"base_color": 4, "height": 1, "specular_roughness": 1, "anisotropy": 2, "coat_roughness": 1, "coat_ior": 1, "coat_height": 1, "subsurface_color": 4, "oxide": 1, "resolved_roughness": 1}
    maps = stored(
        **{name: draw.uniform(0.1, 0.9, (4, 4, count)) for name, count in lanes.items()},
        coat_color=numpy.dstack((numpy.broadcast_to((0.3, 0.4, 0.5), (4, 4, 3)), draw.uniform(0.1, 0.9, (4, 4)))),
        element=draw.integers(0, 2**16, (4, 4, 2)),
        specular_color=(0.9, 0.8, 0.7, 0.6),
        edge_tint=(0.9, 0.8, 0.7),
        transmission_color=(0.5, 0.6, 0.7, 0.8),
        scattering=(0.1, 0.2, 0.3),
        transmission_scatter_anisotropy=-0.4,
        subsurface_radius_scale=radius,
        subsurface_scatter_anisotropy=0.25,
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
    tree = settled(tree_of(settled(install_surface("Body", placed, addon.manifest.id))))
    shader = only(tree, bpy.types.ShaderNodeBsdfOpenPBR)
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
    assert not linked & literal.keys()
    for name, value in literal.items():
        numpy.testing.assert_allclose(shown(shader, name), numpy.ravel(value), atol=1e-6, err_msg=name)
    numpy.testing.assert_allclose(shown(shader, "Subsurface Radius Scale")[:3] * shown(shader, "Subsurface Radius") * meters_per_unit, radius, rtol=1e-5)
    numpy.testing.assert_allclose(shown(shader, "Transmission Dispersion Scale") / shown(shader, "Transmission Dispersion Abbe Number"), dispersion, rtol=1e-5)
    assert linked >= {"Base Color", "Specular Roughness", "Coat Weight", "Coat Roughness", "Coat IOR", "Geometry Coat Normal", "Subsurface Color", "Subsurface Weight"}
    numpy.testing.assert_allclose(shown(only(tree, bpy.types.ShaderNodeOutputMaterial), "Thickness"), thickness / meters_per_unit, rtol=1e-5)
    assert fields.base_color is placed["base_color"]
    assert fields.controls["element"] is placed["element"]
    assert "oxide" in placed


@pytest.mark.parametrize("varying", [False, True])
def test_lobe_widths_and_medium_survive_the_node_conversion(receiver_uv: Receiver, *, varying: bool) -> None:
    """Return the authored roughness, anisotropy, extinction and scattering from uniform and varying properties alike."""
    receiver, _, uv = receiver_uv
    roughness, anisotropy, depth = 0.55, 0.6, 0.04
    color, albedo = numpy.array((0.02, 0.3, 0.9)), numpy.array((0.9, 0.5, 0.2))
    narrowing = (1.0 - anisotropy) ** 2
    values = {"specular_roughness": roughness, "anisotropy": ((1.0 - narrowing) / (1.0 + narrowing), 0.0), "transmission_color": (*color, 1.0), "scattering": albedo, "transmission_depth": depth}
    halved = numpy.tile(numpy.array((0.5, 1.0, 1.0, 1.0))[:, None, None], (1, 4, 1))
    placed = SurfaceFields.from_maps(stored(**{name: halved * numpy.ravel(value) if varying else value for name, value in values.items()}), uv_map=uv.name, name="Lobe").outputs(1.0)
    names = ("specular_roughness", "specular_roughness_anisotropy", "transmission_color", "transmission_scatter", "transmission_depth")
    bakes = {name: Bake(image=(4, 4), source=_bakeable(placed[name])) for name in names}
    images = settled(run_steps(bake_maps(bpy.context, receiver, bakes, uv_map=uv.name)))
    width, stretch, body, scattered, reach = (settled(read_pixels(images[name]))[2, 2, :3] for name in names)
    assert (width[0], stretch[0]) == pytest.approx((roughness, anisotropy), abs=2e-3)
    extinction = -numpy.log(color) / depth
    numpy.testing.assert_allclose(-numpy.log(body) / reach, extinction, rtol=1e-2)
    numpy.testing.assert_allclose(scattered / reach, albedo * extinction, rtol=1e-2)
    assert scattered.max() <= 1.0


def test_coat_color_deepens_with_the_height_laid_on_the_body() -> None:
    """Absorb by the coat's real depth, and lay a coat of unstated height on the body's own relief."""
    color, reference, pooled = numpy.array((0.8, 0.5, 0.2)), 0.0005, 0.002
    glazed = SurfaceFields.from_maps(stored(coat_color=(*color, 1.0), coat_thickness=reference, height=0.01, coat_height=0.01 + pooled), name="Glaze")
    assert (glazed.coat_thickness, glazed.outputs(1.0)["mesh_height"]) == (pytest.approx(pooled, rel=1e-4), pytest.approx(0.01 + pooled, rel=1e-4))
    numpy.testing.assert_allclose(numpy.asarray(glazed.coat_color)[:3], color ** (pooled / reference), rtol=1e-3)
    level = SurfaceFields.from_maps(stored(coat_color=(*color, 1.0), height=0.01), uv_map="Chart", name="Glaze").outputs(1.0)
    assert level["coat_height"] == level["height"] == pytest.approx(0.01, rel=1e-4)


def test_a_raised_sheet_closes_around_a_hole_in_its_middle(addon: Addon) -> None:
    """Only the outside and the four sides of the opening need a wall."""
    axis = numpy.arange(4, dtype=numpy.float32)
    x, y = numpy.meshgrid(axis, axis)
    points = numpy.stack((x, -y, numpy.zeros_like(x)), -1).astype(numpy.float64)
    normals = numpy.broadcast_to(numpy.asarray((0, 0, 1), numpy.float32), points.shape)
    uv = numpy.stack(((x + 0.5) / 4, 1.0 - (y + 0.5) / 4), -1)
    starts = numpy.arange(16, dtype=numpy.int32).reshape(4, 4)[:-1, :-1].reshape(-1, 1)
    quads = starts + numpy.array((0, 4, 5, 1), dtype=numpy.int32)
    mask = numpy.ones((4, 4, 1), numpy.float32)
    mask[1:3, 1:3] = 0
    maps = stored(sheet_coverage=mask, sheet_height=0.025, reverse_height=0.001, sheet_color=(0.7, 0.6, 0.2), reverse_color=(0.25, 0.1, 0.03))
    with ExitStack() as scope:
        mesh = settled(sheet_mesh(maps, points, normals, quads, uv, addon.manifest.id, scope=scope))
        assert mesh is not None
        assert (len(mesh.vertices), len(mesh.polygons)) == (32, 2 * 8 + 12 + 4)
        assert sum(face.material_index == 0 for face in mesh.polygons) == 8
        assert mesh.vertices[0].co.z - mesh.vertices[16].co.z == pytest.approx(0.024)


def test_a_body_and_its_metal_keep_a_color_each_where_both_show() -> None:
    """Shade half paint and half brass as two closures, neither in the color of the other."""
    paint, brass = (0.6, 0.1, 0.05), (0.9, 0.7, 0.4)
    placed = SurfaceFields.from_maps(stored(base_color=(*paint, 1.0), conductor=(*brass, 0.5)), uv_map="Chart", name="Worn").outputs(1.0)
    parts = [(dict(closure.inputs), area) for closure, area in closures(placed["surface"]).items()]
    colors = {held["Base Metalness"]: (area, numpy.asarray(held["Base Color"], numpy.float64)[:3].tolist()) for held, area in parts}
    assert colors == {0.0: (0.5, pytest.approx(paint)), 1.0: (0.5, pytest.approx(brass))}


@pytest.mark.parametrize("metal, share", [((0.95, 0.64, 0.54), (0.5, 0.3, 0.2)), ((0.97, 0.96, 0.93), (0.1, 0.1, 0.9))], ids=["copper", "silver"])
def test_a_colored_haze_loses_no_light_and_no_closure_asks_for_more_than_all(metal: tuple[float, ...], share: tuple[float, ...]) -> None:
    """Divide a metal between two highlights that together stay that metal, as an input above 1 is cut off."""
    surface = SurfaceFields(base_color=(*metal, 1.0), base_metalness=1.0, specular_roughness=0.2, haze=(*share, 1.0), haze_roughness=0.6)
    parts = closures(surface.outputs(1.0)["surface"])
    areas, inputs = numpy.array(tuple(parts.values()), numpy.float64), [dict(closure.inputs) for closure in parts]
    colors, wide = numpy.array([held["Base Color"] for held in inputs], numpy.float64)[:, :3], numpy.array([held["Specular Roughness"] for held in inputs], numpy.float64) > 0.4
    light = colors * areas[:, None]
    assert colors.max() <= 1.0 + 1e-6
    numpy.testing.assert_allclose(light.sum(axis=0), metal, rtol=1e-5)
    numpy.testing.assert_allclose(light[wide].sum(axis=0), numpy.multiply(metal, share), rtol=1e-5)


def test_texture_set_binds_the_tiles_of_one_kind_as_one_data_image(addon: Addon, tmp_path: Path) -> None:
    """Shade the roughness of two UDIM tiles through one image, read as numbers."""
    paths = tuple(tmp_path / f"Stone_Roughness.{tile}.exr" for tile in (1001, 1002))
    for path, roughness in zip(paths, (0.25, 0.65), strict=True):
        assert OpenImageIO.ImageBuf(numpy.full((4, 4, 3), roughness, dtype=numpy.float32)).write(str(path))
    setup, _ = settled(Textured.from_paths(paths))
    tree = settled(tree_of(settled(install_surface("Stone", setup.outputs(), addon.manifest.id))))
    shader = only(tree, bpy.types.ShaderNodeBsdfOpenPBR)
    (texture,) = (link.from_node for link in tree.links if link.to_socket == shader.inputs["Specular Roughness"])
    assert isinstance(texture, bpy.types.ShaderNodeTexImage)
    assert texture.image is not None
    assert (texture.image.colorspace_settings.is_data, {tile.number for tile in texture.image.tiles}) == (True, {1001, 1002})
    (image,) = (node.image for node in tree.nodes if isinstance(node, bpy.types.ShaderNodeTexImage))
    assert texture.image == image


# --- [BAKING]


def test_element_identity_bakes_to_one_exact_value_per_element(receiver_uv: Receiver) -> None:
    """Sample identities through the material without blending neighbors."""
    receiver, _, uv = receiver_uv
    elements = numpy.array(((7, 2**31), (2**32 - 1, 2**24 + 1)), numpy.uint32)
    halves = elements.astype("<u4").view("<u2").reshape(2, 2, 2)
    element = SurfaceFields.from_maps(stored(element=halves), uv_map=uv.name, name="Units").controls["element"]
    assert isinstance(element, Expr)
    image = settled(run_steps(bake_maps(bpy.context, receiver, {"element": Bake(image=(8, 8), source=element)}, uv_map=uv.name)))["element"]
    numpy.testing.assert_allclose(settled(read_pixels(image))[..., 0], numpy.kron(elements / 2.0**32, numpy.ones((4, 4))), atol=2.0**-10)


def test_a_bake_follows_the_named_uv_map_and_leaves_the_scene_as_it_was(scene: bpy.types.Scene, receiver_uv: Receiver) -> None:
    """Bake texel coordinates of a map that is not the active one, on a mesh another object shares."""
    receiver, material, uv = receiver_uv
    mesh, name, tree = receiver.data, uv.name, settled(tree_of(material))
    assert isinstance(mesh, bpy.types.Mesh)
    mesh.uv_layers.active = mesh.uv_layers.new(do_init=False)
    sibling = bpy.data.objects.new("Shared receiver", mesh)
    scene.collection.objects.link(sibling)

    def held() -> tuple[object, ...]:
        wires = {(link.from_socket, link.to_socket) for link in tree.links}
        slots = tuple((item.data, item.material_slots[0].link, item.material_slots[0].material) for item in (receiver, sibling))
        return *slots, mesh.uv_layers.active_index, tuple(tree.nodes), wires, scene.render.engine

    before, target = held(), bpy.data.images.new("Coordinates", 16, 16, float_buffer=True, is_data=True)
    images = settled(run_steps(bake_maps(bpy.context, receiver, {"coordinates": Bake(image=target, source=uv_frame(name)[0])}, uv_map=name)))
    assert (images, held()) == ({"coordinates": target}, before)
    centers = (numpy.indices((16, 16))[::-1].transpose(1, 2, 0) + 0.5) / 16
    numpy.testing.assert_allclose(settled(read_pixels(target))[::-1, :, :2], centers, atol=2e-4)


def test_bake_resolves_signed_output_after_artist_renames_a_shared_panel_key(addon: Addon, receiver_uv: Receiver) -> None:
    """Bake a signed field through native identifiers after its display name changes."""

    @node_group(bpy.types.ShaderNodeTree)
    def cut(height: _Cut) -> dict[str, Input]:
        return SurfaceFields(height=height.depth).outputs(1.0)

    receiver, material, uv = receiver_uv
    depth = -0.01425
    tree = settled(tree_of(settled(install_surface(material, {"surface": cut(_Cut(depth=depth))}, addon.manifest.id))))
    group = next(node for node in tree.nodes if isinstance(node, bpy.types.ShaderNodeGroup))
    settled(KeyedTree.used_by(group, addon.manifest.id)).resolved["OUTPUT", "height"].name = "Wear"
    maps = settled(run_steps(bake_maps(bpy.context, receiver, {"height": Bake(image=(26, 13))}, uv_map=uv.name, namespace=addon.manifest.id, groups={material: group})))
    numpy.testing.assert_allclose(settled(read_pixels(maps["height"]))[..., :3], depth)


def test_a_live_bake_keeps_the_sign_of_a_highlight_along_v(addon: Addon, receiver_uv: Receiver) -> None:
    """Turn the stretch of the paint a quarter from U, which a color socket would store as 0."""
    receiver, material, uv = receiver_uv
    brushed = {"Anisotropic": 0.5, "Anisotropic Rotation": 0.25, "Tangent": uv_frame(uv.name)[1]}
    settled(install_surface(material, worn_paint(uv.name, brushed), addon.manifest.id, method="BUMP"))
    narrow = (1.0 - 0.9 * 0.5) ** 2
    maps = shaded(receiver, uv.name)
    stretch = numpy.broadcast_to(maps["haze_anisotropy"], (*maps.extent, 2))
    numpy.testing.assert_allclose(stretch[4, 4], ((narrow - 1.0) / (narrow + 1.0), 0.0), atol=2e-3)

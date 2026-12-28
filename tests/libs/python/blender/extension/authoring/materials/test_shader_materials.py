"""Baked surfaces in shader nodes, and live nodes baked back into properties."""

from collections.abc import Mapping
from contextlib import ExitStack
import math
from pathlib import Path
from types import MappingProxyType
from typing import Annotated

import bpy
import numpy
from numpy.typing import NDArray
import OpenImageIO
import pytest

from rasm.addons.addon import Addon
from rasm.blender_host.scenes import emission_plane
from rasm.image_data.pixels import read_pixels
from rasm.materials.baking.cycles import Bake, bake_maps
from rasm.materials.baking.nodes import node_losses, node_surface
from rasm.materials.baking.positions import UnwrappedObject
from rasm.materials.baking.surfaces import install_maps
from rasm.materials.surfaces.closures import closures
from rasm.materials.surfaces.fields import SurfaceFields
from rasm.materials.surfaces.inputs import product
from rasm.materials.surfaces.normals import displacement, uv_frame
from rasm.materials.surfaces.outputs import install_surface
from rasm.materials.texture_maps.sets import Textured
from rasm.nodes.expressions.values import Expr, Input
from rasm.nodes.groups.functions import node_group
from rasm.nodes.trees.editing import tree_of
from rasm.records.progress import run_steps
from rasm.testing.outcomes import settled
from rasm.textures.materials.listing import packaged_listing
from rasm.textures.materials.maps import MaterialMaps, Window
from rasm.textures.materials.programs import Raster

# --- [TYPES] ----------------------------------------------------------------------------

type Receiver = tuple[bpy.types.Object, bpy.types.Material, bpy.types.MeshUVLoopLayer]

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [NODES]


def worn_paint(uv_map: str, paint: Mapping[str, Input] = MappingProxyType({})) -> dict[str, Input]:
    """State a group that lays paint over bare metal, all paint at the left edge and all metal at the right, on a surface that rises by the square of the way there."""

    @node_group(bpy.types.ShaderNodeTree)
    def laid(worn: Expr) -> Annotated[Expr, bpy.types.NodeSocketShader]:
        coated: dict[str | int, Input] = {"Base Color": (0.6, 0.1, 0.05, 1.0), "Roughness": 0.5, "Coat Weight": 0.8, "Coat Roughness": 0.1, **paint}
        bare: tuple[tuple[str | int, Input], ...] = (("Base Color", (0.9, 0.7, 0.4, 1.0)), ("Edge Tint", (1.0, 1.0, 1.0, 1.0)), ("Roughness", 0.2))
        body = Expr(kind=bpy.types.ShaderNodeBsdfPrincipled, inputs=tuple(coated.items()), socket=0, socket_type=bpy.types.NodeSocketShader)
        metal = Expr(kind=bpy.types.ShaderNodeBsdfMetallic, inputs=bare, members={"fresnel_type": "F82"}, socket=0, socket_type=bpy.types.NodeSocketShader)
        return Expr.of(bpy.types.ShaderNodeMixShader, worn, body, metal, socket_type=bpy.types.NodeSocketShader)

    along = uv_frame(uv_map)[0]["X"]
    return {"surface": laid(along), "displacement": displacement(product(along, along), midlevel=0.1, scale=0.02, space="WORLD")}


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


def live(scope: ExitStack, receiver: bpy.types.Object, uv_map: str) -> Raster:
    """Read what the first slot of an object wears over eight texels a side of its first UDIM tile."""
    material = receiver.material_slots[0].material
    assert material is not None
    domain = settled(UnwrappedObject.read(bpy.context, receiver, uv_map=uv_map).bind(lambda held: held.domain(1001, (8, 8))))
    return settled(node_surface(scope, bpy.context, domain, {0: material}))


def shaded(receiver: bpy.types.Object, uv_map: str, window: Window | None = None) -> MaterialMaps:
    """Bake the whole of that surface or a window of it."""
    with ExitStack() as scope:
        return settled(live(scope, receiver, uv_map).maps(window=window))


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


@pytest.fixture
def live_receiver(addon: Addon, receiver_uv: Receiver) -> Receiver:
    """Wear paint that metal shows through."""
    receiver, material, uv = receiver_uv
    settled(install_surface(material, worn_paint(uv.name), addon.manifest.id, method="BUMP"))
    return receiver, material, uv


# --- [TESTS] ----------------------------------------------------------------------------

# --- [SHADING]


def test_a_baked_surface_reaches_the_shader_in_the_units_of_the_scene(addon: Addon) -> None:
    """Convert meters, luminance, a reciprocal Abbe number and the cloudiness of a medium to what the node takes."""
    unit, white, radius, dispersion, thickness = 0.01, 250.0, (0.004, 0.002, 0.001), 0.02, 0.03
    maps = stored(
        transmission_color=(0.5, 0.6, 0.7, 0.8),
        transmission_depth=0.05,
        scattering=(0.1, 0.2, 0.3),
        dispersion=dispersion,
        subsurface_color=(0.8, 0.5, 0.4, 0.6),
        subsurface_radius_scale=radius,
        emission_color=(1.0, 0.5, 0.25, 500.0),
        thickness=thickness,
    )
    fields = SurfaceFields.from_maps(maps, name="Body", white_luminance=white)
    tree = settled(tree_of(settled(install_surface("Body", fields.outputs(unit), addon.manifest.id))))
    shader = only(tree, bpy.types.ShaderNodeBsdfOpenPBR)
    expected = {
        "Transmission Color": (0.5, 0.6, 0.7, 1.0),
        "Transmission Weight": 0.8,
        "Transmission Depth": 5.0,
        "Transmission Scatter": (-0.1 * math.log(0.5), -0.2 * math.log(0.6), -0.3 * math.log(0.7), 1.0),
        "Emission Color": (1.0, 0.5, 0.25, 1.0),
        "Emission Luminance": 2.0,
    }
    for name, value in expected.items():
        numpy.testing.assert_allclose(shown(shader, name), numpy.ravel(value), atol=1e-6, err_msg=name)
    numpy.testing.assert_allclose(shown(shader, "Subsurface Radius Scale")[:3] * shown(shader, "Subsurface Radius") * unit, radius, rtol=1e-5)
    numpy.testing.assert_allclose(shown(shader, "Transmission Dispersion Scale") / shown(shader, "Transmission Dispersion Abbe Number"), dispersion, rtol=1e-5)
    numpy.testing.assert_allclose(shown(only(tree, bpy.types.ShaderNodeOutputMaterial), "Thickness"), thickness / unit, rtol=1e-5)


def test_lobe_widths_and_medium_survive_the_node_conversion(receiver_uv: Receiver) -> None:
    """Return the authored roughness, anisotropy, extinction and scattering from images of them."""
    receiver, _, uv = receiver_uv
    roughness, anisotropy, depth = 0.55, 0.6, 0.04
    color, albedo = numpy.array((0.02, 0.3, 0.9)), numpy.array((0.9, 0.5, 0.2))
    narrowing = (1.0 - anisotropy) ** 2
    values = {
        "specular_roughness": roughness,
        "anisotropy": ((1.0 - narrowing) / (1.0 + narrowing), 0.0),
        "transmission_color": (*color, 1.0),
        "scattering": albedo,
        "transmission_depth": depth,
    }
    halved = numpy.tile(numpy.array((0.5, 1.0, 1.0, 1.0))[:, None, None], (1, 4, 1))
    placed = SurfaceFields.from_maps(stored(**{name: halved * numpy.ravel(value) for name, value in values.items()}), uv_map=uv.name, name="Lobe").outputs(1.0)
    names = ("specular_roughness", "specular_roughness_anisotropy", "transmission_color", "transmission_scatter", "transmission_depth")
    bakes = {name: Bake(image=(4, 4), source=source) for name in names if isinstance(source := placed[name], Expr)}
    images = settled(run_steps(bake_maps(bpy.context, receiver, bakes, uv_map=uv.name)))
    width, stretch, body, scattered, reach = (settled(read_pixels(images[name]))[2, 2, :3] for name in names)
    assert (width[0], stretch[0]) == pytest.approx((roughness, anisotropy), abs=2e-3)
    extinction = -numpy.log(color) / depth
    numpy.testing.assert_allclose(-numpy.log(body) / reach, extinction, rtol=1e-2)
    numpy.testing.assert_allclose(scattered / reach, albedo * extinction, rtol=1e-2)
    assert scattered.max() <= 1.0


def test_coat_color_deepens_with_the_height_laid_on_the_body() -> None:
    """Absorb by the coat's real depth."""
    color, reference, pooled = numpy.array((0.8, 0.5, 0.2)), 0.0005, 0.002
    glazed = SurfaceFields.from_maps(stored(coat_color=(*color, 1.0), coat_thickness=reference, height=0.01, coat_height=0.01 + pooled), name="Glaze")
    assert (glazed.coat_thickness, glazed.outputs(1.0)["mesh_height"]) == (pytest.approx(pooled, rel=1e-4), pytest.approx(0.01 + pooled, rel=1e-4))
    numpy.testing.assert_allclose(numpy.asarray(glazed.coat_color)[:3], color ** (pooled / reference), rtol=1e-3)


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
    for path in paths:
        assert OpenImageIO.ImageBuf(numpy.full((4, 4, 3), 0.25, dtype=numpy.float32)).write(str(path))
    setup, _ = settled(Textured.from_paths(paths))
    tree = settled(tree_of(settled(install_surface("Stone", setup.outputs(), addon.manifest.id))))
    shader = only(tree, bpy.types.ShaderNodeBsdfOpenPBR)
    (texture,) = (link.from_node for link in tree.links if link.to_socket == shader.inputs["Specular Roughness"])
    assert isinstance(texture, bpy.types.ShaderNodeTexImage)
    assert texture.image is not None
    assert (texture.image.colorspace_settings.is_data, {tile.number for tile in texture.image.tiles}) == (True, {1001, 1002})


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


def test_live_closures_share_every_texel_by_the_light_of_each(live_receiver: Receiver, scene: bpy.types.Scene) -> None:
    """Keep the colors of paint and metal apart, divide the highlight between them, and state relief in meters."""
    receiver, _, uv = live_receiver
    maps, unit = shaded(receiver, uv.name), scene.unit_settings.scale_length
    worn = (numpy.arange(8) + 0.5) / 8
    mirrored = 0.04 * (1.0 - worn)[:, None], worn[:, None] * (0.9, 0.7, 0.4)
    expected = {
        "base_color": numpy.tile((0.6, 0.1, 0.05, 1.0), (8, 1)),
        "conductor": numpy.column_stack((numpy.tile((0.9, 0.7, 0.4), (8, 1)), worn)),
        "specular_roughness": numpy.full((8, 1), 0.2),
        "haze_roughness": numpy.full((8, 1), 0.5),
        "coat_color": numpy.column_stack((numpy.ones((8, 3)), 0.8 * (1.0 - worn))),
        "coat_roughness": numpy.full((8, 1), 0.1),
        "height": 0.02 * (worn[:, None] ** 2 - 0.1) * unit,
    }
    for name, values in expected.items():
        numpy.testing.assert_allclose(numpy.broadcast_to(maps[name], (8, 8, values.shape[-1]))[4], values, rtol=3e-3, atol=1e-4 * min(unit, 1.0), err_msg=name)
    numpy.testing.assert_allclose((maps["haze"][..., :3] * maps["haze"][..., 3:])[4], mirrored[0] / (mirrored[0] + mirrored[1]), rtol=5e-3)
    numpy.testing.assert_allclose(maps["slope"][4, 1:-1, 0], 0.02 * worn[1:-1], rtol=5e-3)
    assert (maps.uv_map, maps.pitch) == (uv.name, pytest.approx(0.25 * unit, rel=1e-3))


def test_two_windows_of_a_live_material_meet(live_receiver: Receiver) -> None:
    """Read each part of a tile apart and find the texels of the whole, slopes at the cut included."""
    receiver, _, uv = live_receiver
    whole, *parts = (shaded(receiver, uv.name, window) for window in (None, Window(0, 0, 3, 8), Window(3, 0, 5, 8)))
    for name in ("conductor", "haze", "height", "slope"):
        numpy.testing.assert_allclose(numpy.concatenate([part[name] for part in parts], axis=1), whole[name], atol=1e-5, err_msg=name)


def test_a_live_bake_stopped_halfway_leaves_the_file_as_it_was(live_receiver: Receiver, scene: bpy.types.Scene) -> None:
    """Give the artist the object back at every step, and keep nothing once the bake is closed."""
    receiver, material, uv = live_receiver
    tree = settled(tree_of(material))

    def held() -> tuple[object, ...]:
        slot, wires = receiver.material_slots[0], {(link.from_socket, link.to_socket) for link in tree.links}
        return receiver.data, slot.material, slot.link, wires, len(receiver.modifiers), scene.render.engine, len(scene.view_layers), len(scene.collection.children)

    before, blocks = held(), len(tuple(bpy.data.all_ids))
    with ExitStack() as scope:
        steps = live(scope, receiver, uv.name).reading()
        assert 0.0 < next(steps) < 1.0
        assert held() == before
        steps.close()
    assert (held(), len(tuple(bpy.data.all_ids))) == (before, blocks)


def test_a_live_bake_keeps_the_sign_of_a_highlight_along_v(addon: Addon, live_receiver: Receiver) -> None:
    """Turn the stretch of the paint a quarter from U, which a color socket would store as 0."""
    receiver, material, uv = live_receiver
    brushed = {"Anisotropic": 0.5, "Anisotropic Rotation": 0.25, "Tangent": uv_frame(uv.name)[1]}
    settled(install_surface(material, worn_paint(uv.name, brushed), addon.manifest.id, method="BUMP"))
    narrow = (1.0 - 0.9 * 0.5) ** 2
    numpy.testing.assert_allclose(shaded(receiver, uv.name)["haze_anisotropy"][4, 4], ((narrow - 1.0) / (narrow + 1.0), 0.0), atol=2e-3)


def test_a_closure_nothing_describes_is_named_and_a_matte_body_bakes_for_it(addon: Addon, live_receiver: Receiver) -> None:
    """Lay hair over all of the paint and metal, whose own losses then show nowhere."""
    receiver, material, uv = live_receiver
    terms, shape = worn_paint(uv.name), bpy.types.NodeSocketShader
    hair = Expr.of(bpy.types.ShaderNodeBsdfHair, (0.2, 0.3, 0.4, 1.0), socket_type=shape)
    covered = Expr.of(bpy.types.ShaderNodeMixShader, 1.0, terms["surface"], hair, socket_type=shape)
    settled(install_surface(material, terms | {"surface": covered}, addon.manifest.id, method="BUMP"))
    (loss,) = node_losses((material, material))
    assert bpy.types.ShaderNodeBsdfHair.bl_rna.name in str(loss.cause)
    numpy.testing.assert_allclose(shaded(receiver, uv.name)["base_color"][0, 0], (0.2, 0.3, 0.4, 1.0), atol=1e-4)


def test_a_live_bake_shown_again_bakes_the_same(addon: Addon, live_receiver: Receiver) -> None:
    """Lose nothing between a live material, its maps and the material made from them."""
    receiver, _, uv = live_receiver
    first = shaded(receiver, uv.name)
    settled(run_steps(install_maps(bpy.context, first, receiver, name="Again", namespace=addon.manifest.id)))
    second = shaded(receiver, uv.name)
    for name in ("base_color", "conductor", "specular_color", "specular_roughness", "specular_ior", "coat_color", "coat_roughness", "geometry_opacity", "haze_roughness"):
        numpy.testing.assert_allclose(*numpy.broadcast_arrays(second[name], first[name]), rtol=5e-3, atol=2e-3, err_msg=name)
    given, taken = (maps["haze"][..., :3] * maps["haze"][..., 3:] for maps in (first, second))
    numpy.testing.assert_allclose(taken, given, atol=5e-3)


def test_a_layered_surface_states_what_a_bake_of_it_finds(addon: Addon, receiver_uv: Receiver) -> None:
    """Lay a patch over a varnished wall, more of it to the right, and read both by one set of rules."""
    receiver, material, uv = receiver_uv
    wall = SurfaceFields(uv_map=uv.name, base_color=(0.7, 0.6, 0.5, 1.0), specular_roughness=0.7, coat_weight=0.8, coat_roughness=0.1)
    patch = SurfaceFields(uv_map=uv.name, base_color=(0.2, 0.3, 0.4, 1.0), specular_roughness=0.3)
    placed = wall.outputs(1.0, layers=((uv_frame(uv.name)[0]["X"], patch),))
    settled(install_surface(material, placed, addon.manifest.id))
    maps = shaded(receiver, uv.name)
    baked = {"base_color": maps["base_color"][..., :3], "coat_weight": maps["coat_color"][..., 3:], "specular_roughness": maps["specular_roughness"], "haze_roughness": maps["haze_roughness"]}
    passes = {name: Bake(image=(8, 8), source=source) for name in baked if isinstance(source := placed[name], Expr)}
    images = settled(run_steps(bake_maps(bpy.context, receiver, passes, uv_map=uv.name)))
    for name, plane in baked.items():
        stated = settled(read_pixels(images[name]))[..., : plane.shape[-1]]
        numpy.testing.assert_allclose(stated, numpy.broadcast_to(plane, stated.shape), rtol=3e-3, atol=1e-4, err_msg=name)

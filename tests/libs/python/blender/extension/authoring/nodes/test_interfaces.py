"""Sockets a group declares, and the values each user of the group holds in them."""

from collections.abc import Callable
from enum import StrEnum
from typing import Annotated

import bpy
from expression import Some
import msgspec
import numpy
import pytest

from rasm.addons.addon import Addon
from rasm.datablocks.evaluation.geometry import evaluated_mesh
from rasm.nodes.expressions.values import combine_xyz, Expr
from rasm.nodes.expressions.zones import Closure
from rasm.nodes.geometry.evaluation import attach_modifier
from rasm.nodes.groups.definitions import group_input, NodeGroup
from rasm.nodes.groups.functions import node_group
from rasm.nodes.groups.graphs import Graph, Node
from rasm.nodes.interfaces.controls import decode_controls
from rasm.nodes.interfaces.menus import MenuItem, MenuItems
from rasm.nodes.interfaces.panels import Interface, InterfacePanel
from rasm.nodes.interfaces.sockets import Fixed, Socket
from rasm.nodes.settings.curves import CurvePoints
from rasm.nodes.trees.keys import KeyedTree
from rasm.records.faults import Reason
from rasm.testing.outcomes import refused, settled

# --- [TYPES] ----------------------------------------------------------------------------


class _Mask(msgspec.Struct, frozen=True, kw_only=True):
    key: Annotated[str, Fixed]
    opacity: Annotated[float, msgspec.Meta(ge=0.0, le=0.1)] = 0.1


class _Blend(msgspec.Struct, frozen=True, kw_only=True):
    masks: tuple[_Mask, ...]


class _Interpolation(StrEnum):
    NEAREST = "nearest"
    LINEAR = "linear"


# --- [TESTS] ----------------------------------------------------------------------------


def test_removing_the_first_record_leaves_the_others_their_sockets_and_values(addon: Addon, scene: bpy.types.Scene) -> None:
    """Keep the value of a second mask on its own socket once the first is gone."""

    def blend_group(*masks: str) -> NodeGroup:
        interface = Interface.from_record(_Blend(masks=tuple(_Mask(key=key) for key in masks)))
        return NodeGroup(key="blend", name="Blend", interface=interface, graph=Graph(kind=bpy.types.CompositorNodeTree))

    tree = settled(blend_group("sky", "ground").install(addon.manifest.id))
    effect = scene.compositor_effects.new("Blend")
    effect.node_group = tree
    assert settled(KeyedTree.of(tree, addon.manifest.id).write(effect, {"masks_sky_opacity": 0.0, "masks_ground_opacity": 0.0625}))

    settled(blend_group("ground").install(addon.manifest.id))
    keys = KeyedTree.of(tree, addon.manifest.id)
    assert tuple(keys.sockets.inputs) == ("masks_ground_opacity",)
    assert settled(keys.value(effect, "masks_ground_opacity")) == 0.0625


def test_a_limit_a_socket_rounds_up_reads_back_as_the_limit() -> None:
    """Single precision holds 0.1 a little above it, past the limit the record states. A value further out is refused."""
    mask = _Mask(key="sky", opacity=0.0)
    assert settled(decode_controls(mask, {"opacity": float(numpy.float32(0.1))})) == _Mask(key="sky", opacity=0.1)
    refused(decode_controls(mask, {"opacity": 0.2}), Reason.INVALID)


def test_each_user_of_a_group_holds_its_own_curve(addon: Addon, linked: Callable[[bpy.types.Mesh], bpy.types.Object]) -> None:
    """Change the curve of one modifier that runs a group, beside one that keeps the default. Blender evaluates the curve each user holds."""
    straight, bent = (CurvePoints(maps=(((0.0, 0.0), (0.5, middle), (1.0, 1.0)),)) for middle in (0.5, 0.125))
    source, result = (Socket(key=key, kind=bpy.types.NodeSocketGeometry) for key in ("source", "result"))
    response = Socket(key="response", kind=bpy.types.NodeSocketClosure, control=straight)
    height = Closure(value=group_input(response), arguments={"Value": 0.0}, results={"Value": 0.0})({"Value": 0.5})["Value"]
    lifted = Expr.of(bpy.types.GeometryNodeSetPosition, group_input(source), None, None, combine_xyz(z=height))
    group = settled(NodeGroup.of("lifted", Interface(inputs=(source, response), outputs=(result,)), {result.key: lifted}, bpy.types.GeometryNodeTree))
    point = bpy.data.meshes.new("Point")
    point.from_pydata([(0.0, 0.0, 0.0)], [], [])
    items = linked(point), linked(point)
    users = tuple(settled(attach_modifier(group, item, addon.manifest.id)) for item in items)

    keys = settled(KeyedTree.used_by(users[0], addon.manifest.id))
    assert settled(keys.write(users[0], {response.key: bent}))
    assert not settled(keys.write(users[0], {response.key: bent}))

    def lift(item: bpy.types.Object) -> float:
        with evaluated_mesh(item, bpy.context.evaluated_depsgraph_get()) as held:
            return settled(held).vertices[0].co.z

    assert [lift(item) for item in items] == pytest.approx([0.125, 0.5], abs=1e-5)
    curves = [settled(keys.value(user, response.key)) for user in users]
    assert [curve.maps for curve in curves if isinstance(curve, CurvePoints)] == [bent.maps, straight.maps]


def test_a_menu_no_output_reads_keeps_its_choices(addon: Addon) -> None:
    """Blender refuses a choice on a menu socket that leads to no Menu Switch. The function states the menu, its default and description, and the slider of its output."""

    @node_group(bpy.types.GeometryNodeTree)
    def sampling(_mode: Annotated[_Interpolation, msgspec.Meta(description="Interpolation method")] = _Interpolation.LINEAR) -> Annotated[float, bpy.types.NodeSocketFloatFactor]:
        return 0.375

    tree = settled(sampling.group.install(addon.manifest.id))
    (menu,) = (item for item in tree.interface.items_tree if isinstance(item, bpy.types.NodeTreeInterfaceSocketMenu))
    (switch,) = (node for node in tree.nodes if isinstance(node, bpy.types.GeometryNodeMenuSwitch))
    (output,) = (node for node in tree.nodes if isinstance(node, bpy.types.NodeGroupOutput))
    assert (menu.default_value, menu.description) == ("Linear", "Interpolation method")
    assert [item.name for item in switch.enum_items] == ["Nearest", "Linear"]
    result = output.inputs[0]
    assert isinstance(result, bpy.types.NodeSocketFloatFactor)
    assert result.default_value == 0.375


def test_a_panel_put_in_another_order_keeps_its_sockets(addon: Addon) -> None:
    """Blender keeps what every user set by socket identifier. The checkbox stays first in its panel, and the panel in the one around it."""

    def nested(*keys: str) -> NodeGroup:
        inner = InterfacePanel(key="inner", toggle=Some(True), inputs=tuple(Socket(key=key, kind=bpy.types.NodeSocketFloat) for key in keys))
        return NodeGroup(key="nested", name="Nested", interface=Interface(panels=(InterfacePanel(key="outer", panels=(inner,)),)), graph=Graph(kind=bpy.types.GeometryNodeTree))

    before = KeyedTree.of(settled(nested("strength", "opacity").install(addon.manifest.id)), addon.manifest.id).sockets
    keys = KeyedTree.of(settled(nested("opacity", "strength").install(addon.manifest.id)), addon.manifest.id)
    assert keys.sockets == before
    outer, inner = (settled(keys.item(key, bpy.types.NodeTreeInterfacePanel)) for key in ("outer", "inner"))
    assert inner.parent == outer
    shown = [item.identifier for item in inner.interface_items if isinstance(item, bpy.types.NodeTreeInterfaceSocket)]
    assert shown == [before.inputs[key] for key in ("inner", "opacity", "strength")]


def test_a_menu_put_in_another_order_keeps_the_sockets_of_its_items(addon: Addon) -> None:
    """Links and values of a menu's cases hang on their socket identifiers."""
    first, second, third = (MenuItem(name=name) for name in ("First", "Second", "Third"))

    def cases(*items: MenuItem) -> tuple[dict[str, str], str]:
        menu = Node(kind=bpy.types.GeometryNodeMenuSwitch, members={"data_type": "FLOAT"}, content=Some(MenuItems(items=items, selected=second)))
        tree = settled(NodeGroup(key="choice", name="Choice", graph=Graph(kind=bpy.types.CompositorNodeTree, nodes={"menu": menu})).install(addon.manifest.id))
        sockets = KeyedTree.of(tree, addon.manifest.id).nodes["menu"].inputs
        selector = sockets["Menu"]
        assert isinstance(selector, bpy.types.NodeSocketMenu)
        return {socket.name: socket.identifier for socket in sockets if isinstance(socket, bpy.types.NodeSocketFloat)}, selector.default_value

    before, _ = cases(first, second, third)
    after, chosen = cases(third, first, second)
    assert list(after) == ["Third", "First", "Second"]
    assert after == before
    assert chosen == second.name

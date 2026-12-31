"""What stands in a preview scene: the surface, the camera, the key light and the light around them."""

from collections.abc import Callable, Mapping
from contextlib import ExitStack
from enum import auto, Enum
from functools import partial
import math
from types import MappingProxyType
from typing import Final, Self

import bmesh
import bpy
from expression import Ok
import msgspec

from rasm.addons.addon import Addon
from rasm.datablocks.ids.ownership import Ownership, Persistence
from rasm.datablocks.ids.references import IdName
from rasm.datablocks.objects import acquire_object
from rasm.datablocks.rna.structs import context_member
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import write
from rasm.image_data.images import load_image
from rasm.nodes.expressions.values import Expr
from rasm.nodes.groups.graphs import Graph
from rasm.records.faults import Outcome, present
from rasm.records.fields import NonNegative
from rasm.records.names import label

# --- [TYPES] ----------------------------------------------------------------------------

# --- [OBJECTS]


class PreviewMesh(Enum):
    """Shader preview surface, named after the material preview type the host offers."""

    SPHERE = 1, (0.0, 0.0, 0.0), (1.0, 1.0, 1.0)
    CUBE = 2, (math.pi / 4.0, math.atan(math.sqrt(0.5)), 0.0), (0.98, 0.98, 0.98)
    FLAT = 3, (0.0, 0.0, 0.0), (1.04, 1.04, 1.0)

    rotation: tuple[float, float, float]
    scale: tuple[float, float, float]

    def __new__(cls, value: int, rotation: tuple[float, float, float], scale: tuple[float, float, float]) -> Self:
        """Pairs a surface with its integer value and resting transform."""
        member = object.__new__(cls)
        member._value_, member.rotation, member.scale = value, rotation, scale
        return member

    @property
    def rest(self) -> Mapping[str, Value]:
        """Members of the surface's object between renders: hidden at the origin, turned and scaled to fill the frame."""
        return {"location": (0.0, 0.0, 0.0), "rotation_euler": self.rotation, "scale": self.scale, "hide_render": True}

    def filled(self, mesh: bpy.types.Mesh) -> Outcome[bpy.types.Mesh]:
        """Fills a mesh with the surface's UV-mapped geometry and shading."""
        with ExitStack() as release:
            surface = bmesh.new()
            release.callback(surface.free)
            surface.loops.layers.uv.new("UVMap")
            match self:
                case PreviewMesh.FLAT:
                    bmesh.ops.create_grid(surface, x_segments=1, y_segments=1, size=1.0, calc_uvs=True)
                case PreviewMesh.SPHERE:
                    bmesh.ops.create_uvsphere(surface, u_segments=48, v_segments=24, radius=0.92, calc_uvs=True)
                case PreviewMesh.CUBE:
                    bmesh.ops.create_cube(surface, size=1.0, calc_uvs=True)
            surface.to_mesh(mesh)
        (mesh.shade_smooth if self is PreviewMesh.SPHERE else mesh.shade_flat)()
        return Ok(mesh)


class PreviewObject[D: bpy.types.Mesh | bpy.types.Camera | bpy.types.Light](msgspec.Struct, frozen=True, kw_only=True):
    """Owned preview object over owned data every preview render reuses."""

    data: Ownership[D]
    created: Callable[[bpy.types.BlendData, str], D]
    rest: Mapping[str, Value]
    seeded: Callable[[D], Outcome[D]] = Ok

    @property
    def objects(self) -> Ownership[bpy.types.Object]:
        """Ownership of the object, keyed as its data."""
        return Ownership(kind=bpy.types.Object, key=self.data.key, persistence=Persistence.RUNTIME)

    def placed(self, addon: Addon, scene: bpy.types.Scene) -> Outcome[tuple[bpy.types.Object, D]]:
        """Returns the owned object and data, the object linked into the scene once and placed at rest."""
        name = label(self.data.key)
        return acquire_object((self.objects, self.data), name, partial(self.created, bpy.data, name), scene.collection, addon.manifest.id, fill=self.seeded).bind(
            lambda pair: write(pair[0], self.rest).map(lambda _: pair)
        )


# --- [RIG]


class CameraPose(Enum):
    """Fixed preview camera: orthographic above the surface, panoramic at the world origin, or perspective from the front into a world volume."""

    TOP = auto()
    PANORAMA = auto()
    FRONT = auto()


class PreviewLighting(msgspec.Struct, frozen=True, kw_only=True):
    """Surface of a preview without a picture or an object of its own, and what lights it.

    Attributes:
        surface: Shape that fills the frame.
        ambient: Name of a world studio light of Blender, a world of the file, or `None` for uniform white.
        strength: Strength of the ambient light.
        key: Strength of the key sun.
        aim: Rotation of the key sun.
    """

    surface: PreviewMesh = PreviewMesh.SPHERE
    ambient: str | IdName | None = "forest.exr"
    strength: NonNegative = 1.0
    key: NonNegative = 2.0
    aim: tuple[float, float, float] = (0.9, 0.15, 0.5)

    def image(self) -> Outcome[bpy.types.Image | None]:
        """Loads the picture of the studio light, None for any other ambient light."""
        match self.ambient:
            case str(name):
                return context_member(bpy.context, bpy.types.Preferences).bind(
                    lambda preferences: present(preferences.studio_lights, name, next((held for held in preferences.studio_lights if held.name == name and held.type == "WORLD"), None)).bind(
                        lambda held: load_image(held.path)
                    )
                )
            case _:
                return Ok(None)

    def graph(self) -> Outcome[Graph]:
        """Builds the world of the studio light or of uniform white."""

        def lit(image: bpy.types.Image | None) -> Outcome[Graph]:
            color = (1.0, 1.0, 1.0, 1.0) if image is None else Expr(kind=bpy.types.ShaderNodeTexEnvironment, members={"image": IdName.of(image)}, socket="Color", socket_type=bpy.types.NodeSocketColor)
            background = Expr(kind=bpy.types.ShaderNodeBackground, inputs=(("Color", color), ("Strength", self.strength)), socket="Background")
            return Graph.of(bpy.types.ShaderNodeTree, Expr(kind=bpy.types.ShaderNodeOutputWorld, inputs=(("Surface", background),), members={"is_active_output": True}))

        return self.image().bind(lit)


# --- [VALUES] ---------------------------------------------------------------------------

FIXED_TRANSFORM: Final[Mapping[str, Value]] = MappingProxyType({"location": (0.0, 0.0, 0.0), "rotation_euler": (0.0, 0.0, 0.0), "scale": (1.0, 1.0, 1.0), "hide_render": False})

CAMERA_OBJECT: Final[PreviewObject[bpy.types.Camera]] = PreviewObject(
    data=Ownership(kind=bpy.types.Camera, key="preview_camera", persistence=Persistence.RUNTIME), created=lambda data, name: data.cameras.new(name), rest=FIXED_TRANSFORM
)

SUN_OBJECT: Final[PreviewObject[bpy.types.Light]] = PreviewObject(
    data=Ownership(kind=bpy.types.Light, key="preview_sun", persistence=Persistence.RUNTIME), created=lambda data, name: data.lights.new(name, type="SUN"), rest=FIXED_TRANSFORM
)

SURFACE_OBJECTS: Final[Mapping[PreviewMesh, PreviewObject[bpy.types.Mesh]]] = MappingProxyType({
    shape: PreviewObject(
        data=Ownership(kind=bpy.types.Mesh, key=f"preview_{shape.name.lower()}", persistence=Persistence.RUNTIME),
        created=lambda data, name: data.meshes.new(name),
        seeded=shape.filled,
        rest=shape.rest,
    )
    for shape in PreviewMesh
})

CAMERAS: Final[Mapping[tuple[CameraPose, str | None], tuple[Mapping[str, Value], Mapping[str, Value]]]] = MappingProxyType({
    (CameraPose.TOP, None): ({"type": "ORTHO", "ortho_scale": 2.0}, {"location": (0.0, 0.0, 2.0), "rotation_euler": (0.0, 0.0, 0.0)}),
    (CameraPose.PANORAMA, "CYCLES"): ({"type": "PANO", "panorama_type": "EQUIRECTANGULAR"}, {"location": (0.0, 0.0, 0.0), "rotation_euler": (math.pi / 2.0, 0.0, 0.0)}),
    (CameraPose.PANORAMA, None): ({"type": "PERSP", "lens": 12.0}, {"location": (0.0, 0.0, 0.0), "rotation_euler": (1.3, 0.0, 0.0)}),
    (CameraPose.FRONT, None): ({"type": "PERSP", "lens": 45.0}, {"location": (0.0, -4.0, 0.0), "rotation_euler": (math.pi / 2.0, 0.0, 0.0)}),
})

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["CameraPose", "PreviewLighting", "PreviewMesh"]

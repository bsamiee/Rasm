"""Surface, camera, and lighting objects for native preview scenes."""

from collections.abc import Callable, Mapping
from contextlib import ExitStack
from enum import auto, Enum
from functools import partial
import math
from types import MappingProxyType
from typing import Final

import bmesh
import bpy
from expression import Ok
import msgspec

from rasm.addons.lifecycle.identity import Identity
from rasm.datablocks.ids.ownership import Ownership, Persistence
from rasm.datablocks.rna.paths import RnaPath
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import assigned
from rasm.records.faults import Outcome
from rasm.records.names import label
from rasm.scene_editing.objects.creation import owned_object

# --- [VALUES] ---------------------------------------------------------------------------

FIXED_TRANSFORM: Final[Mapping[RnaPath, Value]] = MappingProxyType({("location",): (0.0, 0.0, 0.0), ("rotation_euler",): (0.0, 0.0, 0.0), ("scale",): (1.0, 1.0, 1.0), ("hide_render",): False})

# --- [TYPES] ----------------------------------------------------------------------------


class PreviewMesh(Enum):
    """Shader preview surface, named after the material preview type the host offers."""

    SPHERE = auto()
    CUBE = auto()
    FLAT = auto()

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

    @property
    def rest(self) -> Mapping[RnaPath, Value]:
        """Members of the surface's object between renders: hidden at the origin, turned and scaled to fill the frame."""
        match self:
            case PreviewMesh.SPHERE:
                rotation, scale = (0.0, 0.0, 0.0), (1.0, 1.0, 1.0)
            case PreviewMesh.CUBE:
                rotation, scale = (math.pi / 4.0, math.atan(math.sqrt(0.5)), 0.0), (0.98, 0.98, 0.98)
            case PreviewMesh.FLAT:
                rotation, scale = (0.0, 0.0, 0.0), (1.04, 1.04, 1.0)
        return {("location",): (0.0, 0.0, 0.0), ("rotation_euler",): rotation, ("scale",): scale, ("hide_render",): True}


class CameraPose(Enum):
    """Fixed preview camera: orthographic above the surface, panoramic at the world origin, or perspective from the front into a world volume."""

    TOP = auto()
    PANORAMA = auto()
    FRONT = auto()


CAMERAS: Final[Mapping[tuple[CameraPose, str | None], tuple[Mapping[RnaPath, Value], Mapping[RnaPath, Value]]]] = MappingProxyType({
    (CameraPose.TOP, None): ({("type",): "ORTHO", ("ortho_scale",): 2.0}, {("location",): (0.0, 0.0, 2.0), ("rotation_euler",): (0.0, 0.0, 0.0)}),
    (CameraPose.PANORAMA, "CYCLES"): ({("type",): "PANO", ("panorama_type",): "EQUIRECTANGULAR"}, {("location",): (0.0, 0.0, 0.0), ("rotation_euler",): (math.pi / 2.0, 0.0, 0.0)}),
    (CameraPose.PANORAMA, None): ({("type",): "PERSP", ("lens",): 12.0}, {("location",): (0.0, 0.0, 0.0), ("rotation_euler",): (1.3, 0.0, 0.0)}),
    (CameraPose.FRONT, None): ({("type",): "PERSP", ("lens",): 45.0}, {("location",): (0.0, -4.0, 0.0), ("rotation_euler",): (math.pi / 2.0, 0.0, 0.0)}),
})


class PreviewObject[D: bpy.types.Mesh | bpy.types.Camera | bpy.types.Light](msgspec.Struct, frozen=True, kw_only=True):
    """Owned preview object over owned data every preview render reuses."""

    data: Ownership[D]
    created: Callable[[bpy.types.BlendData, str], D]
    rest: Mapping[RnaPath, Value]
    seeded: Callable[[D], Outcome[D]] = Ok

    @property
    def objects(self) -> Ownership[bpy.types.Object]:
        """Ownership of the object, keyed as its data."""
        return Ownership(kind=bpy.types.Object, key=self.data.key, persistence=Persistence.RUNTIME)

    def placed(self, identity: Identity, scene: bpy.types.Scene) -> Outcome[tuple[bpy.types.Object, D]]:
        """Returns the owned object and data, the object linked into the scene once and placed at rest."""
        name = label(self.data.key)
        return owned_object((self.objects, self.data), name, partial(self.created, bpy.data, name), scene.collection, identity.manifest.id, seeded=self.seeded).bind(
            lambda pair: assigned(pair[0], self.rest).map(lambda _: pair)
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

CAMERA_OBJECT: Final[PreviewObject[bpy.types.Camera]] = PreviewObject(
    data=Ownership(kind=bpy.types.Camera, key="preview_camera", persistence=Persistence.RUNTIME), created=lambda data, name: data.cameras.new(name), rest=FIXED_TRANSFORM
)

SUN_OBJECT: Final[PreviewObject[bpy.types.Light]] = PreviewObject(
    data=Ownership(kind=bpy.types.Light, key="preview_sun", persistence=Persistence.RUNTIME), created=lambda data, name: data.lights.new(name, type="SUN"), rest=FIXED_TRANSFORM
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["CameraPose", "PreviewMesh"]

"""Asset selection from external Blender libraries."""

from pathlib import Path

import bpy

from rasm.blend_files.libraries.loading import LibraryContents, loaded
from rasm.testing.outcomes import settled

# --- [TESTS] ----------------------------------------------------------------------------


def test_asset_library_loads_selected_types_and_unmarked_dependencies(tmp_path: Path, scene: bpy.types.Scene) -> None:
    """Dependencies of selected assets must load even when unmarked."""
    mesh = bpy.data.meshes.new("Asset mesh")
    obj = bpy.data.objects.new("Asset object", mesh)
    scene.collection.objects.link(obj)
    material = bpy.data.materials.new("Asset material")
    unmarked = bpy.data.materials.new("Ordinary material")
    obj.asset_mark()
    material.asset_mark()
    path = tmp_path / "library.blend"
    bpy.data.libraries.write(str(path), {obj, material, unmarked})

    def selected(contents: LibraryContents) -> dict[type[bpy.types.ID], tuple[str, ...]]:
        assert not contents.names(bpy.types.Mesh)
        assert contents.names(bpy.types.Material) == (material.name,)
        return {kind: contents.names(kind) for kind in (bpy.types.Object, bpy.types.Material)}

    with bpy.data.temp_data(filepath="") as destination:
        blocks = settled(loaded(path, selected, data=destination, assets_only=True))
        imported = destination.objects[obj.name]
        assert blocks == {bpy.types.Object: (imported,), bpy.types.Material: (destination.materials[material.name],)}
        assert imported.data == destination.meshes[mesh.name]
        assert set(destination.materials.keys()) == {material.name}

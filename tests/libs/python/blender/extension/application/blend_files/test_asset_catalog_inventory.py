"""Asset selection from external Blender libraries."""

from pathlib import Path

import bpy

from rasm.blend_files.libraries import LibraryFile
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

    library = LibraryFile(path)
    contents = settled(library.contents(assets_only=True))
    assert not contents.names(bpy.types.Mesh)
    assert contents.names(bpy.types.Material) == (material.name,)

    with bpy.data.temp_data(filepath="") as destination:
        selection: dict[type[bpy.types.ID], tuple[str, ...]] = {kind: contents.names(kind) for kind in (bpy.types.Object, bpy.types.Material)}
        blocks = settled(library.append(selection, data=destination, assets_only=True))
        imported = destination.objects[obj.name]
        assert blocks == (imported, destination.materials[material.name])
        assert imported.data == destination.meshes[mesh.name]
        assert set(destination.materials.keys()) == {material.name}

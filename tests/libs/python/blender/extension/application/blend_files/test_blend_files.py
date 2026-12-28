"""Data-blocks, asset libraries, paths and projects of .blend files, as Blender holds them afterwards."""

from contextlib import ExitStack
from pathlib import Path
import struct
from urllib.parse import urlsplit
from uuid import uuid4

import bpy
from expression.collections import seq
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.lifecycle.telemetry import Telemetry
from rasm.addons.registration.declarations import Registration
from rasm.blend_files.assets.libraries import AssetLibrary
from rasm.blend_files.assets.publishing import AssetMetadata, publish_assets
from rasm.blend_files.libraries import create_override, LibraryFile, resync_overrides
from rasm.blend_files.paths import find_missing_files, missing_data, relocate_paths
from rasm.blend_files.projects import Project
from rasm.blend_files.registration import ExtensionLibrary
from rasm.blend_files.session import open_blend
from rasm.blender_host.plugin import BlendFile, Extension
from rasm.image_data.images import load_image
from rasm.records.faults import Outcome, Reason, shown
from rasm.records.progress import run_steps
from rasm.testing.outcomes import refused, settled

# --- [TESTS] ----------------------------------------------------------------------------

# --- [LIBRARIES]


def test_a_library_gives_assets_in_the_order_asked_with_what_they_depend_on(tmp_path: Path) -> None:
    """The mesh of a chair comes along unmarked. A material the file holds is refused by name where only assets are asked for."""
    chair = bpy.data.objects.new("Chair", bpy.data.meshes.new("Chair mesh"))
    oak, scrap = bpy.data.materials.new("Oak"), bpy.data.materials.new("Scrap")
    chair.asset_mark()
    oak.asset_mark()
    path = tmp_path / "library.blend"
    bpy.data.libraries.write(str(path), {chair, oak, scrap}, fake_user=True)

    library = LibraryFile(path)
    assert set(settled(library.contents()).names(bpy.types.Material)) == {"Oak", "Scrap"}
    assert settled(library.contents(assets_only=True)).names(bpy.types.Material) == ("Oak",)

    selection: dict[type[bpy.types.ID], tuple[str, ...]] = {bpy.types.Material: ("Oak",), bpy.types.Object: ("Chair",)}
    with bpy.data.temp_data(filepath="") as data:
        assert settled(library.append(selection, data=data, assets_only=True)) == (data.materials["Oak"], data.objects["Chair"])
        assert data.objects["Chair"].data == data.meshes["Chair mesh"]
        refused(library.append({bpy.types.Material: ("Scrap",)}, data=data, assets_only=True), Reason.ABSENT, subject=str(path))


def test_an_asset_published_again_keeps_the_others_and_never_links_itself(tmp_path: Path, blend_file: BlendFile) -> None:
    """A file holds a chair and a table of one wood. An artist who linked the chair changes a copy of it, whose mesh and wood still come from that file."""
    wood, folder = bpy.data.materials.new("Wood"), tmp_path / "library"

    def published(blocks: tuple[bpy.types.ID, ...], *, replace: bool = False) -> Outcome[Path]:
        for block in blocks:
            block.preview_ensure().is_image_custom = True
        return run_steps(publish_assets(folder, "furniture", dict.fromkeys(blocks, AssetMetadata(catalog="Furniture")), namespace="studio", replace=replace))

    def furniture(name: str) -> bpy.types.Object:
        mesh = bpy.data.meshes.new(name)
        mesh.materials.append(wood)
        return bpy.data.objects.new(name, mesh)

    path = settled(published((furniture("Chair"), furniture("Table"))))
    bpy.ops.wm.read_homefile(use_empty=True, use_factory_startup=True)
    blend_file.save()
    chair = settled(LibraryFile(path).link({bpy.types.Object: ("Chair",)}))[0].copy()
    chair.name = "Chair"

    faults = refused(published((chair,)), Reason.UNMET, subject=str(path))
    assert [fault.member for fault in faults] == ["objects Table"]
    settled(published((chair,), replace=True))

    held = settled(LibraryFile(path).contents())
    assert (held.libraries, held.names(bpy.types.Object), held.names(bpy.types.Material)) == ((), ("Chair",), ("Wood",))
    assert [library.filepath for library in bpy.data.libraries] == [str(path)]


def test_a_shot_opens_without_what_it_lacks_and_takes_back_what_is_found(tmp_path: Path, blend_file: BlendFile, scene: bpy.types.Scene) -> None:
    """The chairs and the wood were moved, and a newer Blender saved the lamps. The artist's change of the chair stands throughout."""
    props, moved = tmp_path / "props", tmp_path / "archive" / "props"
    props.mkdir()
    bpy.data.libraries.write(str(props / "chairs.blend"), {bpy.data.objects.new("Seat", bpy.data.meshes.new("Seat"))})
    bpy.data.libraries.write(str(props / "lamps.blend"), {bpy.data.materials.new("Brass")})
    tile = bpy.data.images.new("Tile", width=2, height=2)
    for number in (1001, 1002):
        tile.save(filepath=str(props / f"wood.{number}.png"), save_copy=True)
    blend_file.save()

    chair = settled(create_override(settled(LibraryFile(props / "chairs.blend").link({bpy.types.Object: ("Seat",)}, relative=True))[0]))
    chair.name, chair.location.x = "Chair", 3.0
    mesh = bpy.data.meshes.new("Rail")
    mesh.materials.append(settled(LibraryFile(props / "lamps.blend").link({bpy.types.Material: ("Brass",)}))[0])
    seq.iter(scene.collection.objects.link)((chair, bpy.data.objects.new("Rail", mesh)))
    wood = settled(load_image("//props/wood.<UDIM>.png"))
    wood.name, wood.use_fake_user = "Wood", True
    blend_file.save()

    lamps = bytearray((props / "lamps.blend").read_bytes())
    struct.pack_into("<h", lamps, lamps.index(b"GLOB") + 32 + 6, 9900)
    (props / "lamps.blend").write_bytes(lamps)
    moved.mkdir(parents=True)
    for name in ("chairs.blend", "wood.1001.png", "wood.1002.png"):
        (props / name).rename(moved / name)

    def lacking() -> set[tuple[str, str]]:
        return {(fault.reason.name, fault.member or fault.subject) for fault in missing_data()}

    unread = ("UNREADABLE", str(props / "lamps.blend"))
    settled(open_blend(blend_file.path))
    assert lacking() == {unread, *(("ABSENT", str(props / name)) for name in ("chairs.blend", "wood.1001.png", "wood.1002.png"))}

    settled(resync_overrides(bpy.data.scenes[0]))
    assert find_missing_files(tmp_path / "archive").refused == ()
    assert lacking() == {unread}
    own = bpy.data.objects["Chair"].override_library
    assert own is not None
    assert own.reference is not None
    assert not own.reference.is_missing
    assert bpy.data.objects["Chair"].location.x == 3.0
    assert bpy.data.images["Wood"].filepath == "//archive/props/wood.<UDIM>.png"
    assert {library.filepath for library in bpy.data.libraries} == {"//archive/props/chairs.blend", str(props / "lamps.blend")}


def test_an_extension_lists_its_asset_library_while_it_is_enabled(extension: Extension, addon: Addon) -> None:
    """Blender saves the preferences before it disables an extension at quit, so the next session finds the row there already and takes it over."""
    library = ExtensionLibrary(name="Studio Assets", folder="studio_assets")
    folder = addon.folder / "assets" / library.folder
    preferences = bpy.context.preferences
    assert preferences is not None
    rows = preferences.filepaths.asset_libraries

    def enabled() -> list[str]:
        with Registration(extension.package, (library,), log=Telemetry).opened() as opened:
            settled(opened)
            return [row.name for row in rows if isinstance(row, bpy.types.PreferencesAssetLibrary) and Path(row.path) == folder]

    before = len(rows)
    assert enabled() == ["Studio Assets"]
    assert folder.is_dir()
    assert len(rows) == before

    rows.new(name="Renamed by the user", directory=str(folder))
    assert enabled() == ["Renamed by the user"]
    assert len(rows) == before


# --- [PATHS]


def test_relocated_paths_keep_their_spelling_and_return_on_undo(blend_file: BlendFile) -> None:
    """A path relative to the file stays relative, an absolute one absolute, and one outside the folder is left alone."""
    blend_file.save()
    source, target = (blend_file.path.parent / folder for folder in ("textures", "relocated"))
    originals = ("//textures/wood.png", str(source / "mask.png"), "//other/reference.png")
    images = tuple(bpy.data.images.new(Path(path).stem, width=2, height=2) for path in originals)
    for image, path in zip(images, originals, strict=True):
        image.source, image.filepath = "FILE", path

    edits = relocate_paths(source, target)
    assert tuple(image.filepath for image in images) == ("//relocated/wood.png", str(target / "mask.png"), originals[2])

    edits.undo()
    assert tuple(image.filepath for image in images) == originals


# --- [PROJECTS]


def test_a_refused_change_leaves_a_project_as_it_was_and_an_accepted_one_is_saved(tmp_path: Path) -> None:
    """The refusal comes after a variable changed its type. The variable returns to its place, and the project has nothing to save."""
    library = AssetLibrary(name="Props", source=tmp_path / "props", uuid=uuid4())
    declared = Project(name="Sequence", root=tmp_path / "sequence", variables={"shot": (12, "Slate"), "plates": tmp_path / "plates"}, libraries=(library,))
    changed = msgspec.structs.replace(declared, variables={"shot": "12A", "scale": 0.5})
    online = msgspec.structs.replace(library, source=urlsplit("https://assets.example.org/props/"))

    def held() -> tuple[list[tuple[str, object]], tuple[AssetLibrary, ...]]:
        project = Project.current()
        assert project is not None
        return list(project.variables.items()), project.libraries

    with ExitStack() as session:
        current = settled(declared.create())
        session.callback(bpy.ops.project.close, skip_save_check=True, use_factory_startup=True)
        variables, libraries = held()
        assert variables == [("shot", (12, "Slate")), ("plates", (tmp_path / "plates", ""))]

        refused(msgspec.structs.replace(changed, libraries=(online,)).apply(), Reason.INVALID, subject=shown(library.uuid))
        assert held() == (variables, libraries)
        assert not current.is_dirty

        settled(changed.apply())
        bpy.ops.project.close(skip_save_check=True, use_factory_startup=True)
        assert Project.current() is None
        settled(Project(name=declared.name, root=declared.root).open())
        assert held() == ([("shot", ("12A", "Slate")), ("plates", (tmp_path / "plates", "")), ("scale", (0.5, ""))], libraries)

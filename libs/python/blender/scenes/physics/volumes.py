"""Solved smoke and fire in a scene: a volume in the place of its box, the frames it shows, and the material it is seen in."""

from collections.abc import Generator, Iterable
from contextlib import contextmanager, ExitStack
from functools import partial
from pathlib import Path, PurePosixPath
import re
from typing import Final

import bpy
from expression import NOTHING, Nothing, Ok, Option, Some
from mathutils import Matrix
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.lifecycle.resources import Resource
from rasm.addons.settings.attachments import Attachment
from rasm.addons.settings.definitions import reconciling
from rasm.datablocks.errors import bpy_call
from rasm.datablocks.ids.ownership import Ownership, Persistence
from rasm.datablocks.ids.references import IdReference
from rasm.datablocks.objects import acquire_object, ObjectState
from rasm.datablocks.rna.values import length_scale
from rasm.datablocks.rna.writes import write
from rasm.datablocks.snapshots.storage import RecordProperty
from rasm.nodes.expressions.values import Expr
from rasm.nodes.trees.editing import emptied
from rasm.nodes.trees.reconciliation import reconcile_tree
from rasm.physics.settings import FluidDomain, FluidFuel, SmokeLook
from rasm.physics.shading import smoke_volume
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.files import atomic_write, remove_file, remove_folder
from rasm.records.transactions import commit

# --- [VALUES] ---------------------------------------------------------------------------

_KEY: Final = "fluid_volume"
_SOLVED: Final = re.compile(r"[0-9a-f]{32}")
_SHOWN: Final = ".shown"
OBJECTS: Final = Ownership(kind=bpy.types.Object, key=_KEY, persistence=Persistence.USED)
VOLUMES: Final = Ownership(kind=bpy.types.Volume, key=_KEY, persistence=Persistence.USED)
MATERIALS: Final = Ownership(kind=bpy.types.Material, key=_KEY, persistence=Persistence.USED)

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [FOLDERS]


def frames_folder(domain: bpy.types.Object, settings: FluidDomain, /) -> Outcome[PurePosixPath]:
    """Names the folder this file solves a box into: the one its settings state, or one beside the file under the name of the box, and in it one by the name of the file, as a copy of a file states the same.

    Returns:
        Folder, which starts at the blend file with `//` where the settings say so, or a fault where that file has no place yet.
    """
    stated = settings.folder or f"//smoke/{bpy.path.clean_name(domain.name)}"
    saved = bool(bpy.data.filepath) or not stated.startswith("//")
    return Ok(PurePosixPath(stated, Path(bpy.data.filepath).stem or "untitled")).filter_with(
        lambda _: saved, lambda _: Fault.of(Reason.UNMET, domain, member="a saved file, as its frames lie beside it")
    )


def shown_folder(addon: Addon, domain: bpy.types.Object, /) -> Option[Path]:
    """Finds the folder whose frames show in a box, which is another file's where this one was saved as a copy of it."""
    return VOLUMES.find(addon.manifest.id, source=domain).bind(_read_from)


def _read_from(volume: bpy.types.Volume, /) -> Option[Path]:
    """Folder a volume reads its frames from."""
    return Some(Path(bpy.path.abspath(volume.filepath, library=volume.library)).parent).filter(lambda _: bool(volume.filepath))


def _solves(folder: Path, /) -> Iterable[Path]:
    """Lists the solves in the folder of a box."""
    return (held for held in folder.glob("*/") if _SOLVED.fullmatch(held.name))


def _shown(volumes: Iterable[bpy.types.Volume], /) -> frozenset[Path]:
    """Lists the solves that volumes show."""
    return frozenset(path for volume in volumes for path in _read_from(volume).to_list() if _SOLVED.fullmatch(path.name))


def note_frames(addon: Addon, path: str, /) -> Outcome[None]:
    """Notes beside its frames that the file just saved at `path` shows a solve, and takes the note back from those it shows no longer. A linked volume is noted by the file it is linked from."""
    shown, note = _shown(volume for volume in bpy.data.volumes if volume.library is None), f"{Path(path).stem or 'untitled'}{_SHOWN}"
    left = (held / note for folder in FOLDERS[addon] for held in _solves(folder) if held not in shown)
    return combined(accumulated(map(remove_file, left)), accumulated(atomic_write(held / note, b"") for held in shown if held.is_dir())).map(lambda *_: None)


def clear_frames(folders: set[Path], /) -> Outcome[None]:
    """Removes the solves in some folders that neither a volume nor a saved file shows, and empties the set. For when the file closes, as an undo may show any again until then, and Blender goes on taking a file it once missed for missing."""
    shown = _shown(bpy.data.volumes)
    gone = tuple(held for folder in folders for held in _solves(folder) if held not in shown and next(held.glob(f"*{_SHOWN}"), None) is None)
    folders.clear()
    return accumulated(map(remove_folder, gone)).map(lambda _: None)


@contextmanager
def _worked_in(addon: Addon) -> Generator[set[Path]]:
    """Holds the folders boxes were solved into or cleared in, which are tidied as the extension is disabled, and so as Blender closes."""
    folders = set[Path]()
    try:
        yield folders
    finally:
        addon.log.faults(clear_frames(folders))


# --- [VOLUMES]


def show_frames(addon: Addon, scene: bpy.types.Scene, domain: bpy.types.Object, settings: FluidDomain, folder: PurePosixPath, frames: int, quantities: tuple[str, ...], /) -> Outcome[bpy.types.Object]:
    """Shows solved frames in the place of their box, in a volume made once, whose settings and material an artist can change.

    Args:
        addon: Owner of the volume.
        scene: Scene whose first frame shows the first file.
        domain: Box the frames were solved in, which the volume moves with.
        settings: Look of the smoke.
        folder: Folder of the files, which starts at the blend file with `//`.
        frames: Count of files.
        quantities: What they hold, by the names of the solver.

    Returns:
        Object of the volume, or a fault that leaves the scene as it was.
    """
    namespace, name = addon.manifest.id, f"{domain.name} Smoke"
    collection = domain.users_collection[0] if domain.users_collection else scene.collection

    with ExitStack() as rollback:

        def begun(volume: bpy.types.Volume) -> Outcome[bpy.types.Volume]:
            hidden = write(domain, {"display_type": "BOUNDS", "hide_render": True}, scope=rollback)
            return hidden.bind(lambda _: write(volume, {"render.space": "WORLD", "velocity_unit": "SECOND"})).map(lambda _: volume)

        def filled(item: bpy.types.Object, volume: bpy.types.Volume) -> Outcome[bpy.types.Object]:
            shown = {"filepath": str(folder / "0001.vdb"), "is_sequence": True, "sequence_mode": "CLIP", "frame_start": scene.frame_start, "frame_duration": frames, "frame_offset": 0}
            return (
                write(volume, shown, scope=rollback)
                .bind(lambda _: _shaded(domain, volume, settings, namespace, rollback, quantities))
                .bind(lambda _: ObjectState(values={"parent": domain}, placement=Matrix.Identity(4)).apply(item))
                .bind(lambda _: _held(namespace).write(volume, quantities))
                .map(lambda _: item)
            )

        made = acquire_object((OBJECTS, VOLUMES), name, partial(bpy.data.volumes.new, name), collection, namespace, source=domain, scope=rollback, fill=begun)
        done = commit(made.bind(lambda pair: filled(*pair)), rollback)
    FOLDERS[addon].update(done.map(lambda _: Path(bpy.path.abspath(str(folder.parent)))).to_option().to_list())
    return done


def forget_frames(addon: Addon, domain: bpy.types.Object, settings: FluidDomain, /) -> Outcome[int]:
    """Removes the volume of a box and its material where nothing else wears it. Its frames go as the file closes, once it was saved without them."""
    namespace = addon.manifest.id
    FOLDERS[addon].update(frames_folder(domain, settings).map(lambda folder: Path(bpy.path.abspath(str(folder)))).to_option().to_list())
    return (
        OBJECTS
        .remove(namespace, source=domain)
        .bind(lambda count: VOLUMES.remove(namespace, source=domain).map(lambda _: count))
        .bind(lambda count: MATERIALS.remove(namespace, source=domain, unused=True).map(lambda _: count))
    )


# --- [MATERIAL]


def _shaded(domain: bpy.types.Object, volume: bpy.types.Volume, settings: FluidDomain, namespace: str, scope: ExitStack, quantities: tuple[str, ...], /) -> Outcome[None]:
    """Builds the material of a volume from the look of its box, and lays it on where the volume wears none."""
    name = volume.name
    if any(volume.materials) and MATERIALS.find(namespace, source=domain).filter(lambda owned: owned in tuple(volume.materials)).is_none():
        return Ok(None)

    def shaped() -> Outcome[Expr]:
        fuel = FluidFuel(settings.fuel) if "burning" in quantities else None
        shown = {"dyed": "color" in quantities, "density": settings.density, "brightness": settings.brightness, "scale": length_scale(_scene_of(domain))}
        return smoke_volume(SmokeLook(settings.look), fuel, **shown)

    def written(shader: Expr) -> Outcome[bpy.types.Material]:
        output = Expr(kind=bpy.types.ShaderNodeOutputMaterial, inputs=(("Volume", shader),), members={"is_active_output": True})

        def fill(material: bpy.types.Material) -> Outcome[bpy.types.Material]:
            return reconcile_tree(output, material, namespace, scope=scope).map(lambda _: material)

        return MATERIALS.acquire(namespace, lambda: bpy_call(name, bpy.data.materials.new, name).bind(emptied), source=domain, fill=fill, scope=scope)

    def worn(material: bpy.types.Material) -> Outcome[None]:
        return Ok(None) if any(volume.materials) else bpy_call(volume, volume.materials.append, material).map(lambda _: None)

    return shaped().bind(written).bind(worn)


def _reshaded(reference: IdReference[bpy.types.Object], addon: Addon, /) -> Outcome[Option[str]]:
    """Follows an edit of the look, where the box shows frames already."""
    namespace = addon.manifest.id

    def shaded(domain: bpy.types.Object, settings: FluidDomain) -> Outcome[Option[str]]:
        match VOLUMES.find(namespace, source=domain):
            case Some(volume):
                with ExitStack() as rollback:
                    changed = _held(namespace).read(volume).bind(lambda held: _shaded(domain, volume, settings, namespace, rollback, held.default_value(())))
                    return commit(changed, rollback).map(lambda _: NOTHING)
            case Nothing():
                return Ok(NOTHING)

    return reference.resolve().bind(lambda domain: DOMAIN.read(addon, domain).bind(partial(shaded, domain)))


def _held(namespace: str, /) -> RecordProperty[tuple[str, ...]]:
    """What the files of a volume hold, kept on it."""
    return RecordProperty.of(namespace, _KEY, msgspec.msgpack.Decoder(tuple[str, ...]))


def _scene_of(item: bpy.types.Object, /) -> bpy.types.Scene | None:
    return next(iter(item.users_scene), None)


# --- [COMPOSITION] ----------------------------------------------------------------------

FOLDERS: Final[Resource[set[Path]]] = Resource(made=_worked_in)
DOMAIN: Final[Attachment[FluidDomain]] = Attachment(key="fluid_domain", form=FluidDomain, owner=bpy.types.Object, update=reconciling(bpy.types.Object, _reshaded))

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["DOMAIN", "forget_frames", "frames_folder", "show_frames", "shown_folder"]

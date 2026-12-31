"""Solved smoke and fire in a scene: a volume in the place of its box, the frames it shows, and the material it is seen in."""

from collections.abc import Generator
from contextlib import contextmanager, ExitStack
from dataclasses import dataclass, field
from datetime import timedelta
from functools import partial
from itertools import starmap
from os import fsdecode, fsencode, getpid
from os.path import abspath
from pathlib import Path, PurePosixPath
import re
from typing import Final

import bpy
from expression import Error, NOTHING, Nothing, Ok, Option, Some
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
from rasm.physics.grids import Quantity
from rasm.physics.settings import FluidDomain, FluidFuel, FluidRole, PART, SmokeLook
from rasm.physics.shading import smoke_volume
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.files import atomic_write, read_with, RecordFile, remove_file, remove_folder
from rasm.records.hashes import content_hash
from rasm.records.iterables import grouped
from rasm.records.locks import hold_lock, with_lock
from rasm.records.transactions import commit

# --- [VALUES] ---------------------------------------------------------------------------

_KEY: Final = "fluid_volume"
_SOLVED: Final = re.compile(r"[0-9a-f]{32}")
_SHOWN: Final = ".shown"
_LOCK: Final = ".smoke.lock"

OBJECTS: Final = Ownership(kind=bpy.types.Object, key=_KEY, persistence=Persistence.USED)
VOLUMES: Final = Ownership(kind=bpy.types.Volume, key=_KEY, persistence=Persistence.USED)
MATERIALS: Final = Ownership(kind=bpy.types.Material, key=_KEY, persistence=Persistence.USED)

# --- [TYPES] ----------------------------------------------------------------------------


@dataclass(slots=True, eq=False)
class _Frames:
    """Solves read or made while a file is open, including those an undo can still bring back."""

    loaded: bool = False
    held: set[Path] = field(default_factory=set)
    missing: set[Path] = field(default_factory=set)
    readers: ExitStack = field(default_factory=ExitStack)
    roots: set[Path] = field(default_factory=set)

    def using(self, root: Path, /) -> Outcome[None]:
        """Keeps a second Blender from reclaiming a solve while this file can still show it."""
        if root in self.roots:
            return Ok(None)
        locked = hold_lock(self.readers, root / _LOCK, shared=True)
        if locked.is_ok():
            self.roots.add(root)
            self.readers.callback(self.roots.discard, root)
        return locked

    def opened(self, addon: Addon, path: str, /) -> Outcome[None]:
        """Retains a copy's frames before releasing those the last file never saved."""
        self.loaded = True
        volumes = _shown(addon)
        self.missing = {folder for folder, count in volumes.items() if not {f"{frame:04}.vdb" for frame in range(1, count + 1)}.issubset(file.name for file in folder.glob("*.vdb"))}
        former, self.held = self.held, set(volumes)
        with self.readers:
            self.readers, self.roots = ExitStack(), set()
            locked = accumulated(self.using(root) for root in {folder.parent for folder in volumes} if root.is_dir())
            noted = _noted(path, self.held, set()) if path and path == bpy.data.filepath else Ok(None)
        if bpy.data.filepath:
            domains = combined(DOMAIN.bound(addon), PART.bound(addon)).outcome
            roots = {folder.parent for folder in volumes if folder.parent.name == _file(bpy.data.filepath)} | {
                absolute_folder(folder)
                for settings, parts in domains.to_option().to_list()
                for box in bpy.data.objects
                if box.library is None and (settings.stored(box) or (parts.stored(box) and parts.struct(box).role == FluidRole.DOMAIN))
                for folder in frames_folder(box, settings.struct(box)).to_option().to_list()
            }
            self.held.update(folder for root in roots for folder in root.glob("*/") if _SOLVED.fullmatch(folder.name) and not folder.is_symlink())
        return combined(locked, noted, _released(former - self.held)).map(lambda *_: None)

    def saved(self, addon: Addon, path: str, /) -> Outcome[None]:
        """Leaves a note for this file alone at each solve it saved and withdraws its earlier notes."""
        shown = set(_shown(addon))
        self.held.update(shown)
        return _noted(path, shown, self.held - shown) if path else Ok(None)

    def closing(self, addon: Addon, /, *, recover: bool) -> Outcome[None]:
        """Keeps unsaved volumes for Recover Last Session until Blender replaces that session."""

        def released(folders: set[Path]) -> Outcome[None]:
            self.readers.close()
            return _released(folders)

        if not recover:
            return released(self.held)
        shown = set(_shown(addon))
        last = RecordFile(path=addon.folder / "smoke.json", decoder=msgspec.json.Decoder(tuple[str, ...]))
        if not shown and not last.path.exists():
            return released(self.held)

        def replaced(before: tuple[str, ...]) -> Outcome[None]:
            former = set(map(Path, before)) - shown
            return _noted(str(last.path), shown, former).bind(lambda _: released((former | self.held) - shown))

        return last.update(lambda _: Ok(tuple(map(str, shown))), initial=()).bind(lambda change: replaced(change.before))

    def status(self, volume: bpy.types.Volume, /) -> str:
        """Reports an incomplete sequence without reading the drive while a panel draws."""
        if volume.grids.error_message or _read_from(volume).filter(self.missing.__contains__).is_some():
            return "Missing smoke frames. Solve again on a Mac"
        return f"Solved from frame {volume.frame_start} to {volume.frame_start + volume.frame_duration - 1}"


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [FOLDERS]


def frames_folder(domain: bpy.types.Object, settings: FluidDomain, /) -> Outcome[PurePosixPath]:
    """Folder this file solves a box into, relative to the blend file where the settings start with `//`."""
    stated = settings.folder or f"//smoke/{bpy.path.clean_name(domain.name)}"
    owner = _file(bpy.data.filepath) if bpy.data.filepath else content_hash(FluidDomain, getpid(), domain.session_uid).hex()
    return Ok(PurePosixPath(stated, owner)).filter_with(
        lambda _: bool(bpy.data.filepath) or not stated.startswith("//"), lambda _: Fault.of(Reason.UNMET, domain, member="a saved file or an absolute folder for its smoke frames")
    )


def absolute_folder(folder: PurePosixPath, /) -> Path:
    """Resolves a blend-relative folder and normalizes parent components for locks and path comparisons."""
    return Path(abspath(bpy.path.abspath(str(folder))))


def shown_folder(addon: Addon, domain: bpy.types.Object, /) -> Option[Path]:
    """Finds the folder whose frames show in a box, which is another file's where this one was saved as a copy of it."""
    return VOLUMES.find(addon.manifest.id, source=domain).bind(_read_from)


def _file(path: str, /) -> str:
    """Identity of a file, including where it lies when two of the same name solve into one folder."""
    return content_hash(FluidDomain, abspath(path)).hex()


def _read_from(volume: bpy.types.Volume, /) -> Option[Path]:
    """Folder a volume reads its frames from."""
    return Some(Path(abspath(bpy.path.abspath(volume.filepath, library=volume.library))).parent).filter(lambda _: bool(volume.filepath))


def _shown(addon: Addon, /) -> dict[Path, int]:
    """Sequences of the add-on's local volumes that still have users."""
    return {
        path: volume.frame_duration
        for volume, _ in VOLUMES.blocks(addon.manifest.id)
        if volume.users and volume.library is None
        for path in _read_from(volume).to_list()
        if _SOLVED.fullmatch(path.name)
    }


def _noted(owner: str, shown: set[Path], left: set[Path], /) -> Outcome[None]:
    note, data = _file(owner) + _SHOWN, fsencode(abspath(owner))
    kept = accumulated(atomic_write(path / note, data) for path in shown if path.is_dir() and read_with(Path.read_bytes, path / note).default_value(b"") != data)
    return kept.bind(lambda _: accumulated(remove_file(path / note) for path in left)).map(lambda _: None)


def _released(folders: set[Path], /) -> Outcome[None]:
    """Reclaims known solves once no file or session shows them. A missing drive tells nothing about its files."""

    def stale(data: bytes) -> bool:
        owner = Path(fsdecode(data))
        match read_with(Path.stat, owner):
            case Error((Fault(cause=FileNotFoundError()), *_)):
                return owner.is_absolute() and owner.parent.is_dir()
            case _:
                return False

    def cleared(path: Path) -> Outcome[object]:
        notes = read_with(lambda folder: tuple(note for note in folder.iterdir() if note.suffix == _SHOWN), path)

        def removed(found: tuple[Path, ...]) -> Outcome[object]:
            gone = tuple(note for note in found if read_with(Path.read_bytes, note).to_option().filter(stale).is_some())
            return remove_folder(path) if gone == found else accumulated(map(remove_file, gone))

        return notes.bind(removed)

    def unused(root: Path, paths: tuple[Path, ...]) -> Outcome[None]:
        released = with_lock(root / _LOCK, lambda: accumulated(map(cleared, paths)), timeout=timedelta())
        return Ok(None) if isinstance(released, Error) and released.error[0].reason is Reason.LOCKED else released.map(lambda _: None)

    roots = grouped((path.parent, path) for path in folders if _SOLVED.fullmatch(path.name) and path.is_dir() and not path.is_symlink())
    return accumulated(starmap(unused, roots.items())).map(lambda _: None)


@contextmanager
def _worked_in(addon: Addon) -> Generator[_Frames]:
    """Keeps volumes still in view if the extension is turned off with a file open."""
    frames = _Frames()
    try:
        yield frames
    finally:
        frames.readers.close()
        if frames.held and hasattr(bpy.data, "filepath"):
            addon.log.faults(_released(frames.held.difference(_shown(addon))))


# --- [VOLUMES]


def show_frames(
    addon: Addon, scene: bpy.types.Scene, domain: bpy.types.Object, settings: FluidDomain, folder: PurePosixPath, frames: int, quantities: tuple[Quantity, ...], /
) -> Outcome[bpy.types.Object]:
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
    if done.is_ok():
        FOLDERS[addon].missing.discard(absolute_folder(folder))
    return done


def forget_frames(addon: Addon, domain: bpy.types.Object, /) -> Outcome[int]:
    """Removes the volume of a box and its material where nothing else wears it. Its frames go as the file closes, once it was saved without them."""
    namespace = addon.manifest.id
    FOLDERS[addon].held.update(shown_folder(addon, domain).to_list())
    return (
        OBJECTS
        .remove(namespace, source=domain)
        .bind(lambda count: VOLUMES.remove(namespace, source=domain).map(lambda _: count))
        .bind(lambda count: MATERIALS.remove(namespace, source=domain, unused=True).map(lambda _: count))
    )


# --- [MATERIALS]


def _shaded(domain: bpy.types.Object, volume: bpy.types.Volume, settings: FluidDomain, namespace: str, scope: ExitStack, quantities: tuple[Quantity, ...], /) -> Outcome[None]:
    """Builds the material of a volume from the look of its box, and lays it on where the volume wears none."""
    name, materials = volume.name, tuple(volume.materials)
    if any(materials) and MATERIALS.find(namespace, source=domain).filter(materials.__contains__).is_none():
        return Ok(None)

    def written(shader: Expr) -> Outcome[bpy.types.Material]:
        output = Expr(kind=bpy.types.ShaderNodeOutputMaterial, inputs=(("Volume", shader),), members={"is_active_output": True})

        def fill(material: bpy.types.Material) -> Outcome[bpy.types.Material]:
            return reconcile_tree(output, material, namespace, scope=scope).map(lambda _: material)

        return MATERIALS.acquire(namespace, lambda: bpy_call(name, bpy.data.materials.new, name).bind(emptied), source=domain, fill=fill, scope=scope)

    def worn(material: bpy.types.Material) -> Outcome[None]:
        if any(materials):
            return Ok(None)
        return bpy_call(volume, volume.materials.append, material).map(lambda _: scope.callback(volume.materials.pop, index=len(materials))).map(lambda _: None)

    fuel = FluidFuel(settings.fuel) if Quantity.BURNING in quantities else None
    scale = length_scale(next(iter(domain.users_scene), None))
    shader = smoke_volume(SmokeLook(settings.look), fuel, dyed=Quantity.COLOR in quantities, density=settings.density, brightness=settings.brightness, scale=scale)
    return shader.bind(written).bind(worn)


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


def _held(namespace: str, /) -> RecordProperty[tuple[Quantity, ...]]:
    """What the files of a volume hold, kept on it."""
    return RecordProperty.of(namespace, _KEY, msgspec.msgpack.Decoder(tuple[Quantity, ...]))


# --- [COMPOSITION] ----------------------------------------------------------------------

FOLDERS: Final[Resource[_Frames]] = Resource(made=_worked_in)
DOMAIN: Final[Attachment[FluidDomain]] = Attachment(key="fluid_domain", form=FluidDomain, owner=bpy.types.Object, update=reconciling(bpy.types.Object, _reshaded))

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["DOMAIN", "forget_frames", "frames_folder", "show_frames", "shown_folder"]

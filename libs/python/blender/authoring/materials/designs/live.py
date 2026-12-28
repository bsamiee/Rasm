"""Changes of a design shown on what wears it as an artist makes them: the active object at once and coarse, then whole, then every other one."""

from collections.abc import Callable, Generator, Iterable
from contextlib import closing, contextmanager
from dataclasses import dataclass, field
from itertools import accumulate
import time
from typing import Final

import bpy
from expression import Error, Ok
from expression.collections import seq

from rasm.addons.addon import Addon
from rasm.addons.lifecycle.callbacks import Handler, Subscription
from rasm.addons.lifecycle.resources import Resource
from rasm.addons.operators.jobs import JOBS
from rasm.addons.registration.declarations import Declarations
from rasm.materials.baking.objects import ObjectBake
from rasm.materials.baking.positions import KEPT_TEXELS
from rasm.materials.baking.surfaces import pack_session_images, ShownMaps
from rasm.materials.designs.definitions import LIBRARY
from rasm.materials.designs.materials import MaterialDesign
from rasm.materials.designs.nodes import GroupNode
from rasm.materials.designs.trees import design_trees, DesignTree
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.progress import run_steps
from rasm.textures.materials.library import MaterialLibrary

# --- [VALUES] ---------------------------------------------------------------------------

_WAIT: Final = 0.25
_REST: Final = 1.0

# --- [TYPES] ----------------------------------------------------------------------------


@dataclass(slots=True, eq=False)
class LiveDesigns:
    """Objects as their designs change.

    Opening a file forms nothing. The active object is formed once somebody edits a design, its paint or its mesh, or once
    it becomes active and shows an older state of its designs. A coarse bake runs to its end, so that a control
    somebody drags keeps showing, and a full one gives way to the next change. Every other object that shows an older
    state of what was edited follows, and those `form` is asked for. Where something moved beside an object whose designs follow
    their surroundings, that object follows once the scene has rested. None makes an undo step, and an undo forms the design that came back.
    """

    addon: Addon
    message: str = ""
    _window: int = 0
    _object: int = -1
    _edited: bool = False
    _changed: set[int] = field(default_factory=set)
    _asked: set[int] = field(default_factory=set)
    _heard: int = 0
    _met: int = 0
    _deaf: bool = False
    _quiet: float = 0.0
    _rests: float | None = None
    _follows: bool | None = None
    _bakes: dict[int, ObjectBake] = field(default_factory=dict)
    _read_from: dict[int, frozenset[int]] = field(default_factory=dict)
    _course: Generator[float] | None = None
    _written: dict[int, str] = field(default_factory=dict)

    # --- [LISTENING]

    def notice(self, depsgraph: bpy.types.Depsgraph, /, *, frame: bool = False) -> Outcome[None]:
        """Has objects formed where an edit reached a design of theirs, what it reads, or the paint or mesh of the active one, a new `frame` moving that mesh without an edit. A field somebody named counts as an input at once."""
        if self._deaf or depsgraph.mode == "RENDER":
            return Ok(None)
        item, found = bpy.context.active_object, ((update.id.original, update) for update in depsgraph.updates if update.id is not None)
        changed = {block: (update.is_updated_geometry, update.is_updated_transform) for block, update in found if block is not None}
        moved = frozenset(block for block, (shaped, placed) in changed.items() if shaped or placed)
        around = _moves_shelter(moved)
        self._forget(moved, around=around)
        if any(isinstance(block, bpy.types.Material | DesignTree) for block in changed):
            self._follows = None
        seq.iter(DesignTree.offer)(block for block in changed if isinstance(block, DesignTree))
        uid = 0 if item is None else item.session_uid
        opened, activated, self._object = self._object >= 0, uid != self._object, uid
        reshaped = item is not None and any(block in changed and changed[block][0] for block in (item, item.data) if block is not None)
        read = {row.item for tree in design_trees() for row in tree.reads} if any(isinstance(block, bpy.types.Image | bpy.types.Object) for block in changed) else ()
        spread = {block.session_uid for block in changed if isinstance(block, DesignTree) or block in read}
        designs = () if item is None else _live_designs(item)
        edited = bool(designs) and ((reshaped and not frame) or any(not design.reads.isdisjoint(changed) for design in designs))
        asked = bool(spread) or edited or (activated and bool(designs))
        beside = opened and not frame and around and self._sheltered()
        if beside:
            self._rests = time.monotonic() + _REST
        if opened and (asked or beside):
            self._edited, self._changed = not activated and (edited or self._edited), self._changed | spread
            self._ask(_REST if not asked else _WAIT if reshaped else 0.0)
        return Ok(None)

    def _sheltered(self) -> bool:
        """Whether any design of the file follows its surroundings."""
        if self._follows is None:
            self._follows = any(design.use_surroundings for material in bpy.data.materials if (design := MaterialDesign.held(material)) is not None)
        return self._follows

    def visibility(self) -> Outcome[None]:
        """Hears a change of what a render shows, which the dependency graph reports like a change of selection."""
        if not self._deaf:
            self._forget(frozenset(), around=True)
            if self._sheltered():
                self._rests = time.monotonic() + _REST
                self._ask(_REST)
        return Ok(None)

    def _forget(self, moved: frozenset[bpy.types.ID], /, *, around: bool) -> None:
        """Has objects read again at their next bake that moved or changed their shape, and those that follow their surroundings where anything `around` them may have changed, come or gone."""
        gone = {block.session_uid for block in moved} if self._read_from else set[int]()
        self._read_from = {uid: read for uid, read in self._read_from.items() if read.isdisjoint(gone) and not (around and self._bakes[uid].settings.surroundings is not None)}

    def read(self, item: bpy.types.Object, /) -> ObjectBake | None:
        """What was last read of an object, for a bake somebody presses for to go on from."""
        return self._bakes.get(item.session_uid)

    def keep(self, bake: ObjectBake, /) -> None:
        """Keeps what was read of the active object and those that follow their surroundings for their next bake."""
        item = bake.unwrapped.receiver
        if item != bpy.context.active_object and bake.settings.surroundings is None:
            return
        self._bakes.pop(item.session_uid, None)
        self._bakes[item.session_uid] = bake
        read = frozenset(block.session_uid for block in (item, item.data) if block is not None)
        self._read_from[item.session_uid] = read
        self._trim()

    def _trim(self) -> None:
        """Keeps the newest readings that fit, counting every tile measured, drafts included."""
        item = bpy.context.active_object
        active = None if item is None else item.session_uid
        total = accumulate(bake.unwrapped.kept_texels for bake in reversed(self._bakes.values()))
        small = {uid for uid, count in zip(reversed(self._bakes), total, strict=True) if count <= KEPT_TEXELS}
        self._bakes = {uid: bake for uid, bake in self._bakes.items() if uid in small and (uid == active or bake.settings.surroundings is not None)}
        self._read_from = {uid: read for uid, read in self._read_from.items() if uid in self._bakes}

    def form(self, items: Iterable[bpy.types.Object], /) -> None:
        """Has objects show their designs whether or not they show a bake yet, the active one first and those that wait for a press of Bake left out."""
        self._asked.update(item.session_uid for item in items)
        self._ask(0.0)

    def revert(self) -> Outcome[None]:
        """Forms the designs an undo brought back, on an object somebody edited or baked before and on every one whose images show a later state."""
        layer = bpy.context.view_layer
        for item in () if layer is None else layer.objects:
            formed = next((design.formed for design in worn_designs(item) if design.in_place), "")
            if formed and self._written.get(item.session_uid, formed) != formed:
                self._written[item.session_uid] = ""
                self._asked.add(item.session_uid)
        if self._sheltered():
            self._rests = time.monotonic() + _REST
        self._ask(_WAIT)
        return fit_designs()

    def _ask(self, quiet: float, /) -> None:
        window = bpy.context.window
        self._heard, self._quiet = self._heard + 1, time.monotonic() + quiet
        self._window = self._window if window is None else window.as_pointer()
        self.addon.scheduler.repeat(self.advance, persistent=False)

    def _noticed(self) -> bool:
        """Whether something changed since the pass at work began."""
        return self._met != self._heard

    # --- [FORMING]

    def advance(self) -> Outcome[float | None]:
        """Takes one step, in the window the last edit was made in or, once that is closed, in the first one."""
        manager = bpy.context.window_manager
        windows = {} if manager is None else {window.as_pointer(): window for window in manager.windows}
        window = windows.get(self._window) or next(iter(windows.values()), None)
        if window is None:
            self.stop()
            return Ok(None)
        self._course = self._course or self._forming()
        with bpy.context.temp_override(window=window), self._unheard():
            try:
                return Ok(next(self._course))
            except StopIteration:
                self._course = None
                return Ok(None)
            except (ReferenceError, RuntimeError) as error:
                self.stop()
                self.message = str(error)
                return Error(Fault.of(Reason.FAILED, "live design", error))

    @contextmanager
    def _unheard(self) -> Generator[None]:
        """Reads and changes the file without taking that for an edit, once what somebody changed just before is heard."""
        layer = bpy.context.view_layer
        if layer is not None:
            layer.update()
        self._deaf = True
        try:
            yield
            if layer is not None:
                layer.update()
        finally:
            self._deaf = False

    def _forming(self) -> Generator[float]:
        """Forms the active object until it shows its designs as they stand, then the others an edit reached.

        Yields:
            Seconds to the next step.
        """
        while self._noticed():
            while self._occupied() or time.monotonic() < self._quiet:
                yield _WAIT
            self._met, item = self._heard, bpy.context.active_object
            designs = () if item is None else _live_designs(item)
            if item is not None and designs and (self._edited or item.session_uid in self._asked or any(design.formed for design in designs)):
                yield from self._formed(item, active=True)
            done = set() if item is None else {item.session_uid}
            while self._rests is not None and not self._noticed() and time.monotonic() < self._rests:
                yield _WAIT
            while not self._noticed() and (other := self._stale(done)) is not None:
                done.add(other.session_uid)
                yield from self._formed(other, active=False)
                yield 0.0
            if not self._noticed():
                self._changed.clear()
                self._asked.clear()
                self._edited = False
                self._rests = None

    def _stale(self, done: set[int], /) -> bpy.types.Object | None:
        """The next object somebody asked for, or that shows a bake of its designs an edit, or a move beside it, reached since."""

        def waits(item: bpy.types.Object, /) -> bool:
            designs, asked = _live_designs(item), item.session_uid in self._asked
            beside = self._rests is not None and any(design.use_surroundings for design in designs)
            reached = beside or any(block.session_uid in self._changed for design in designs for block in design.reads)
            return bool(designs) and (asked or (reached and any(design.formed for design in designs)))

        layer = bpy.context.view_layer
        return next((item for item in (() if layer is None else layer.objects) if item.session_uid not in done and waits(item)), None)

    def _formed(self, item: bpy.types.Object, /, *, active: bool) -> Generator[float]:
        """Shows the full bake where the object does not show it yet, on the active one and those asked for after a coarse bake. A bake that goes into files stays coarse until somebody presses Bake.

        Yields:
            Seconds to the next step.
        """
        materials, uid = {design.material for design in _live_designs(item)}, item.session_uid

        def read(library: MaterialLibrary, /) -> Outcome[tuple[ObjectBake, str]]:
            bake = ObjectBake.of(bpy.context, item, library, slots=materials.__contains__, earlier=self._bakes.get(uid), unchanged=uid in self._read_from)
            return bake.bind(lambda held: held.identity().map(lambda full: (held, full)))

        match LIBRARY[self.addon]().bind(read):
            case Error(faults):
                self.message = faults[0].message
            case Ok((bake, full)):
                self.message, shows, coarse = "", self.shows(item), draft_of(full)
                self.keep(bake)
                if (active or bake.filed or uid in self._asked) and shows not in {full, coarse}:
                    yield from self._baking(bake.draft, coarse, whole=True)
                rested = time.monotonic() + (_REST if active else 0.0)
                while shows != full and not self._noticed() and time.monotonic() < rested:
                    yield _WAIT
                if shows != full and not self._noticed() and not bake.filed:
                    yield from self._baking(bake, full, whole=False)

    def _baking(self, bake: ObjectBake, identity: str, /, *, whole: bool) -> Generator[float]:
        """Bakes an object into images of this session, or into files beside the .blend file where they are many or large, and shows it, `whole` even where another change waits.

        The files have a name of their own, so the ones somebody baked by hand stay as they are.

        Yields:
            Seconds to the next step.
        """
        item = bake.unwrapped.receiver
        with closing(bake.show(packed=False, name=f"{item.name} Preview" if bake.filed else None)) as steps:
            for share in steps:
                if share >= 1.0:
                    break
                yield 0.0
                while self._occupied():
                    yield _WAIT
                if self._noticed() and not whole:
                    return
            shown: Outcome[ShownMaps] = run_steps(steps)
        match shown:
            case Ok(held):
                self.message = " ".join(map(copied_material, held.apart.items()))
                self.note(item, held, identity, in_place=True)
            case Error(faults):
                self.message = faults[0].message

    # --- [SHOWN]

    def note(self, item: bpy.types.Object, shown: ShownMaps, identity: str, /, *, in_place: bool) -> None:
        """Notes on the materials of an object which bake they show, `in_place` where the next one goes into the same images."""
        self._written[item.session_uid] = identity
        self._trim()
        for material in dict.fromkeys(shown.materials.values()):
            for design in MaterialDesign.of(material).to_option().to_list():
                design.formed, design.in_place = identity, in_place

    def shows(self, item: bpy.types.Object, /) -> str:
        """The bake an object shows, blank where its materials differ or where an undo left a later one in the images they share. What nobody baked since the file was opened stands as it was saved."""
        held = {(design.formed, design.in_place) for design in worn_designs(item)}
        formed, in_place = next(iter(held), ("", False))
        return formed if len(held) == 1 and (not in_place or self._written.get(item.session_uid, formed) == formed) else ""

    def _occupied(self) -> bool:
        """Whether a job runs, the scene plays or the mesh is being edited."""
        item = bpy.context.active_object
        return JOBS[self.addon].running is not None or self.addon.scheduler.playing or (item is not None and item.mode == "EDIT" and isinstance(item.data, bpy.types.Mesh))

    # --- [LIFECYCLE]

    def stop(self) -> None:
        """Drops what is being formed and what was read of the objects, before a change of the file takes them away."""
        if self._course is not None:
            self._course.close()
        self._bakes.clear()
        self._read_from.clear()
        self._follows = None
        self._course, self._rests, self._met = None, None, self._heard


@contextmanager
def _live(addon: Addon, /) -> Generator[LiveDesigns]:
    held = LiveDesigns(addon)
    try:
        yield held
    finally:
        held.stop()


# --- [OPERATIONS] -----------------------------------------------------------------------


def live_updates(addon: Addon, /) -> Declarations:
    """Listens for edits, undo, saves, designs from other files and new scene units while the extension is enabled."""
    events = bpy.app.handlers

    def edited(_scene: bpy.types.Scene, depsgraph: bpy.types.Depsgraph, /) -> Outcome[None]:
        return LIVE[addon].notice(depsgraph)

    def played(_scene: bpy.types.Scene, depsgraph: bpy.types.Depsgraph, /) -> Outcome[None]:
        return LIVE[addon].notice(depsgraph, frame=True)

    def imported(found: bpy.types.BlendImportContext, /) -> Outcome[None]:
        brought = {item.id for item in found.import_items}
        return _fitted(tuple(tree for tree in design_trees() if tree in brought))

    def heard(act: Callable[[LiveDesigns], Outcome[None]], /) -> Callable[[], Outcome[None]]:
        return lambda: act(LIVE[addon])

    return (
        LIVE,
        Handler(events.depsgraph_update_post, edited),
        Handler(events.frame_change_post, played),
        *(Handler(event, heard(lambda live: Ok(live.stop()))) for event in (events.undo_pre, events.redo_pre, events.load_pre)),
        *(Handler(event, heard(LiveDesigns.revert)) for event in (events.undo_post, events.redo_post)),
        Handler(events.save_pre, pack_session_images),
        Handler(events.load_post, fit_designs),
        Handler(events.blend_import_post, imported),
        Subscription(bpy.types.UnitSettings, ("scale_length", "system"), fit_designs),
        Subscription(bpy.types.Object, ("hide_render",), heard(LiveDesigns.visibility)),
        Subscription(bpy.types.Collection, ("hide_render",), heard(LiveDesigns.visibility)),
        Subscription(bpy.types.LayerCollection, ("exclude",), heard(LiveDesigns.visibility)),
    )


def fit_designs() -> Outcome[None]:
    """Brings every design to the units of the scene, each length as long as before, and every node that lays one to the names of its fields."""
    return _fitted(design_trees())


def worn_designs(item: bpy.types.Object, /) -> tuple[MaterialDesign, ...]:
    """Designs an object wears, each once, those of materials that a modifier puts on it included."""
    layer = bpy.context.view_layer
    graph = None if layer is None else layer.depsgraph
    mesh = None if graph is None else item.evaluated_get(graph).data
    added = (material.original for material in mesh.materials if material is not None) if isinstance(mesh, bpy.types.Mesh) else ()
    return tuple(design for material in dict.fromkeys((*(slot.material for slot in item.material_slots), *added)) if (design := MaterialDesign.held(material)) is not None)


def _moves_shelter(moved: frozenset[bpy.types.ID], /) -> bool:
    """Whether something that can hide the sky moved, changed shape or, as a collection tells, came or went."""
    return any(
        isinstance(block, bpy.types.Collection | bpy.types.Scene | bpy.types.Mesh | bpy.types.Curve | bpy.types.MetaBall)
        or (isinstance(block, bpy.types.Object) and (block.is_instancer or isinstance(block.data, bpy.types.Curve | bpy.types.Mesh | bpy.types.MetaBall)))
        for block in moved
    )


def draft_of(identity: str, /) -> str:
    """Tells a bake at a quarter of the size from the whole one, blank for one nothing tells apart."""
    return identity and f"{identity} draft"


def wearers(context: bpy.types.Context, /) -> tuple[bpy.types.Object, ...]:
    """Objects of the view layer that show a bake of their designs."""
    layer = context.view_layer
    return () if layer is None else tuple(item for item in layer.objects if any(design.formed for design in worn_designs(item)))


def copied_material(pair: tuple[bpy.types.Material, bpy.types.Material], /) -> str:
    """Tells that other objects keep a material as it was."""
    prior, held = pair
    return f"{prior.name} is worn elsewhere too, so this object now has its own copy, {held.name}"


def _fitted(trees: tuple[DesignTree, ...], /) -> Outcome[None]:
    for tree in trees:
        if tree.settle():
            tree.update_tag()
    seq.iter(GroupNode.arrange)(node for tree in trees if not tree.is_linked for node in tree.nodes if isinstance(node, GroupNode))
    return Ok(None)


def _live_designs(item: bpy.types.Object, /) -> tuple[MaterialDesign, ...]:
    """Designs of an object, none where one of them waits for a press of Bake."""
    designs = worn_designs(item)
    return designs if all(design.use_live for design in designs) else ()


# --- [COMPOSITION] ----------------------------------------------------------------------

LIVE: Final = Resource[LiveDesigns](made=_live, renewed=lambda held: LiveDesigns(held.addon))

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()

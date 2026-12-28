"""Changes of a design shown on what wears it as an artist makes them: the active object at once and coarse, then whole, then every other one."""

from collections.abc import Callable, Generator, Iterable
from contextlib import closing, contextmanager
from dataclasses import dataclass, field
import math
import time
from typing import Final

import bpy
from expression import Error, Ok

from rasm.addons.addon import Addon
from rasm.addons.lifecycle.callbacks import Handler, Subscription
from rasm.addons.lifecycle.resources import Resource
from rasm.addons.lifecycle.scheduler import CapturedContext
from rasm.addons.operators.jobs import JOBS
from rasm.addons.registration.declarations import Declarations
from rasm.datablocks.rna.values import length_scale
from rasm.materials.baking.objects import ObjectBake
from rasm.materials.baking.surfaces import pack_session_images, ShownMaps
from rasm.materials.designs.definitions import LIBRARY
from rasm.materials.designs.materials import MaterialDesign
from rasm.materials.designs.trees import design_trees, DesignTree
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.progress import run_steps

# --- [VALUES] ---------------------------------------------------------------------------

_WAIT: Final = 0.25

# --- [TYPES] ----------------------------------------------------------------------------


@dataclass(slots=True, eq=False)
class LiveDesigns:
    """Objects as their designs change.

    Opening a file forms nothing. The active object is formed once somebody edits a design, its paint or its mesh, or once
    it becomes active and shows an older state of its designs. A coarse bake runs to its end, so that a control
    somebody drags keeps showing, and a full one gives way to the next change. Every other object that shows an older
    state of what was edited follows, and those `form` is asked for. None makes an undo step, and an undo forms the design that came back.
    """

    addon: Addon
    message: str = ""
    _object: int = -1
    _edited: bool = False
    _changed: set[int] = field(default_factory=set)
    _asked: set[int] = field(default_factory=set)
    _heard: int = 0
    _met: int = 0
    _deaf: bool = False
    _quiet: float = 0.0
    _bake: ObjectBake | None = None
    _captured: CapturedContext | None = None
    _course: Generator[float] | None = None
    _written: dict[int, str] = field(default_factory=dict)

    # --- [LISTENING]

    def notice(self, depsgraph: bpy.types.Depsgraph, /) -> Outcome[None]:
        """Has objects formed where an edit reached a design of theirs, what it reads, or the paint or mesh of the active one."""
        item, changed = bpy.context.active_object, {block: update.is_updated_geometry for update in depsgraph.updates if update.id is not None and (block := update.id.original) is not None}
        if self._deaf:
            return Ok(None)
        uid = 0 if item is None else item.session_uid
        opened, activated, self._object = self._object >= 0, uid != self._object, uid
        designs = () if item is None else _live_designs(item)
        reshaped = item is not None and any(changed.get(block, False) for block in (item, item.data) if block is not None)
        edited = bool(designs) and (reshaped or any(not design.reads.isdisjoint(changed) for design in designs))
        read = {row.item for tree in design_trees() for row in tree.reads}
        spread = {block.session_uid for block in changed if isinstance(block, DesignTree) or block in read}
        self._bake = None if reshaped or activated else self._bake
        if opened and (spread or edited or (activated and designs)):
            self._edited, self._changed = not activated and (edited or self._edited), self._changed | spread
            self._ask(_WAIT if reshaped else 0.0)
        return Ok(None)

    def form(self, items: Iterable[bpy.types.Object], /) -> None:
        """Has objects show their designs whether or not they show a bake yet, the active one first and those that wait for a press of Bake left out."""
        self._asked.update(item.session_uid for item in items)
        self._ask(0.0)

    def revert(self) -> Outcome[None]:
        """Forms the designs an undo brought back, on an object somebody edited or baked before."""
        self._ask(_WAIT)
        return fit_designs()

    def _ask(self, quiet: float, /) -> None:
        self._heard, self._quiet = self._heard + 1, time.monotonic() + quiet
        self._captured = self.addon.scheduler.captured() or self._captured
        self.addon.scheduler.repeat(self.advance, persistent=False)

    @property
    def _noticed(self) -> bool:
        """Whether something changed since the pass at work began."""
        return self._met != self._heard

    # --- [FORMING]

    def advance(self) -> Outcome[float | None]:
        """Takes one step, in the window the last edit was made in."""
        override = None if self._captured is None else self._captured.override(editor=False)
        if override is None:
            self.stop()
            return Ok(None)
        self._course = self._course or self._forming()
        with override, self._unheard():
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
        while self._noticed:
            while self._occupied() or time.monotonic() < self._quiet:
                yield _WAIT
            self._met, item = self._heard, bpy.context.active_object
            if item is not None and (self._edited or item.session_uid in self._asked or any(design.formed for design in _live_designs(item))):
                yield from self._formed(item, active=True)
            done = set() if item is None else {item.session_uid}
            while not self._noticed and (other := self._stale(done)) is not None:
                done.add(other.session_uid)
                yield from self._formed(other, active=False)
            if not self._noticed:
                self._changed.clear()
                self._asked.clear()

    def _stale(self, done: set[int], /) -> bpy.types.Object | None:
        """The next object somebody asked for, or that shows a bake of its designs an edit reached since."""

        def waits(item: bpy.types.Object, /) -> bool:
            designs, asked = _live_designs(item), item.session_uid in self._asked
            reached = any(design.formed for design in designs) and any(block.session_uid in self._changed for design in designs for block in design.reads)
            return bool(designs) and (asked or reached)

        layer = bpy.context.view_layer
        return next((item for item in (() if layer is None else layer.objects) if item.session_uid not in done and waits(item)), None)

    def _formed(self, item: bpy.types.Object, /, *, active: bool) -> Generator[float]:
        """Shows the full bake where the object does not show it yet, on the active one and those asked for after a coarse bake. An object on several tiles stays coarse until somebody presses Bake.

        Yields:
            Seconds to the next step.
        """
        materials = {design.material for design in _live_designs(item)}
        slots = tuple(index for index, slot in enumerate(item.material_slots) if slot.material in materials)

        def identified(bake: ObjectBake, /) -> Outcome[tuple[ObjectBake, str, str]]:
            return bake.identity().bind(lambda full: bake.draft.identity().map(lambda coarse: (bake, full, coarse)))

        match LIBRARY[self.addon]().bind(lambda library: ObjectBake.of(bpy.context, item, library, slots=slots, earlier=self._bake)).bind(identified):
            case Error(faults):
                self.message = faults[0].message
            case Ok((bake, full, coarse)):
                self.message, shows = "", self.shows(item)
                self._bake = bake if active else self._bake
                if (active or item.session_uid in self._asked) and shows not in {full, coarse}:
                    yield from self._baking(bake.draft, coarse, whole=True)
                rested = time.monotonic() + (4.0 * _WAIT if active else 0.0)
                while shows != full and not self._noticed and time.monotonic() < rested:
                    yield _WAIT
                if shows != full and not self._noticed and len(bake.tiles) == 1:
                    yield from self._baking(bake, full, whole=False)

    def _baking(self, bake: ObjectBake, identity: str, /, *, whole: bool) -> Generator[float]:
        """Bakes an object into images of this session, or into files beside the .blend file for several tiles, and shows it, `whole` even where another change waits.

        The files have a name of their own, so the ones somebody baked by hand stay as they are.

        Yields:
            Seconds to the next step.
        """
        item = bake.unwrapped.receiver
        with closing(bake.show(packed=False, name=f"{item.name} Preview" if bake.filed else None)) as steps:
            for share in steps:
                if share >= 1.0:
                    break
                if self._noticed and not whole:
                    return
                yield 0.0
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
        for material in dict.fromkeys(shown.materials.values()):
            for design in MaterialDesign.of(material).to_option().to_list():
                design.formed, design.in_place = identity, in_place

    def shows(self, item: bpy.types.Object, /) -> str:
        """The bake an object shows, blank where its materials differ or where an undo left a later one in the images they share."""
        held = {(design.formed, design.in_place) for design in _designs(item)}
        formed, in_place = next(iter(held), ("", False))
        return formed if len(held) == 1 and (not in_place or self._written.get(item.session_uid) == formed) else ""

    def _occupied(self) -> bool:
        """Whether a job runs, the scene plays or the mesh is being edited, none of which leaves the object still."""
        item, manager = bpy.context.active_object, bpy.context.window_manager
        playing = manager is not None and any(window.screen.is_animation_playing for window in manager.windows)
        return JOBS[self.addon].running is not None or playing or (item is not None and item.mode == "EDIT")

    # --- [LIFECYCLE]

    def stop(self) -> None:
        """Drops what is being formed and what was read of the object, before a change of the file takes it away."""
        if self._course is not None:
            self._course.close()
        self._course, self._bake, self._met = None, None, self._heard

    def store(self) -> Outcome[None]:
        """Packs the images of this session before a save, so the file opens with what it shows now."""

        def kept() -> None:
            for material in bpy.data.materials:
                for design in MaterialDesign.of(material).to_option().to_list():
                    if design.in_place:
                        design.in_place = False
            self._written.clear()

        return pack_session_images().map(lambda _: kept())


@contextmanager
def _live(addon: Addon, /) -> Generator[LiveDesigns]:
    held = LiveDesigns(addon)
    try:
        yield held
    finally:
        held.stop()


# --- [OPERATIONS] -----------------------------------------------------------------------


def live_updates(addon: Addon, /) -> Declarations:
    """Listens for edits, undo, saves and new scene units while the extension is enabled."""
    events = bpy.app.handlers

    def edited(_scene: bpy.types.Scene, depsgraph: bpy.types.Depsgraph, /) -> Outcome[None]:
        return LIVE[addon].notice(depsgraph)

    def heard(act: Callable[[LiveDesigns], Outcome[None]], /) -> Callable[[], Outcome[None]]:
        return lambda: act(LIVE[addon])

    return (
        LIVE,
        Handler(events.depsgraph_update_post, edited),
        *(Handler(event, heard(lambda live: Ok(live.stop()))) for event in (events.undo_pre, events.redo_pre, events.load_pre)),
        *(Handler(event, heard(LiveDesigns.revert)) for event in (events.undo_post, events.redo_post)),
        Handler(events.save_pre, heard(LiveDesigns.store)),
        Handler(events.load_post, fit_designs),
        Subscription(bpy.types.UnitSettings, ("scale_length", "system"), fit_designs),
    )


def fit_designs() -> Outcome[None]:
    """Holds the lengths of every design in the units of the scene, each as long as before."""
    unit = length_scale(bpy.context.scene)
    for tree in design_trees():
        if tree.library is None and not math.isclose(tree.unit, unit, rel_tol=1e-6):
            tree.rescale(unit)
    return Ok(None)


def wearers(context: bpy.types.Context, /) -> tuple[bpy.types.Object, ...]:
    """Objects of the view layer that show a bake of their designs."""
    layer = context.view_layer
    return () if layer is None else tuple(item for item in layer.objects if any(design.formed for design in _designs(item)))


def copied_material(pair: tuple[bpy.types.Material, bpy.types.Material], /) -> str:
    """Tells that other objects keep a material as it was."""
    prior, held = pair
    return f"{prior.name} is worn elsewhere too, so this object now has its own copy, {held.name}"


def _designs(item: bpy.types.Object, /) -> tuple[MaterialDesign, ...]:
    """Designs an object wears, each once."""
    materials = dict.fromkeys(slot.material for slot in item.material_slots if slot.material is not None)
    return tuple(design for material in materials for design in MaterialDesign.of(material).to_option().to_list() if design.design_tree is not None)


def _live_designs(item: bpy.types.Object, /) -> tuple[MaterialDesign, ...]:
    """Designs of an object, none where one of them waits for a press of Bake."""
    designs = _designs(item)
    return designs if all(design.use_live for design in designs) else ()


# --- [COMPOSITION] ----------------------------------------------------------------------

LIVE: Final = Resource[LiveDesigns](made=_live, renewed=lambda held: LiveDesigns(held.addon))

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()

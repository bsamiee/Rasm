"""Smoke and fire in panels: what an object takes part as, the box they are solved in, and the commands that add, solve and remove them."""

from collections.abc import Callable, Generator, Iterable
from contextlib import ExitStack, nullcontext
from functools import partial
from itertools import product
from os.path import abspath
from pathlib import Path, PurePosixPath
from typing import Annotated, Final

from bl_ui.properties_physics_common import PHYSICS_PT_add
from bl_ui.space_view3d import VIEW3D_MT_volume_add
import bpy
from cachetools import LRUCache
from expression import Error, Ok, Option, option
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.addons.addon import Addon
from rasm.addons.layout.buttons import Button
from rasm.addons.layout.forms import Form, properties
from rasm.addons.layout.items import Label, Layout
from rasm.addons.layout.properties import DataPath, Property
from rasm.addons.lifecycle.callbacks import Handler, Startup
from rasm.addons.lifecycle.resources import Resource
from rasm.addons.menus import Append
from rasm.addons.operators.dialogs import Popup
from rasm.addons.operators.jobs import JOBS
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Cancelled, Finished, OperatorResult
from rasm.addons.panels import EditorRegion, Panel, StructReader
from rasm.addons.registration.declarations import Declarations
from rasm.datablocks.collections import active_collection
from rasm.datablocks.errors import bpy_call
from rasm.datablocks.evaluation.depsgraph import evaluated_depsgraph
from rasm.datablocks.evaluation.geometry import bound_corners
from rasm.datablocks.ids.blocks import build_id
from rasm.datablocks.ids.references import IdReference
from rasm.datablocks.meshes import write_mesh
from rasm.datablocks.objects import create_object
from rasm.datablocks.rna.conditions import ACTIVE_OBJECT
from rasm.datablocks.rna.enums import enum_items
from rasm.datablocks.rna.structs import bpy_type, BpyStruct, context_member
from rasm.datablocks.rna.values import length_scale
from rasm.datablocks.rna.writes import write
from rasm.physics.recording import recorded, Recording
from rasm.physics.settings import BODY, BoxSide, FluidDomain, FluidRole, Medium, PART, SmokeLook, SOURCE, SourceKind
from rasm.physics.solving import FluidSolver
from rasm.physics.volumes import DOMAIN, FOLDERS, forget_frames, frames_folder, MATERIALS, OBJECTS, show_frames, shown_folder, VOLUMES
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.progress import continued, portion, threaded
from rasm.records.transactions import commit

# --- [VALUES] ---------------------------------------------------------------------------

SOLVERS: Final[Resource[LRUCache[IdReference[bpy.types.Object], FluidSolver]]] = Resource(made=lambda _addon: nullcontext(LRUCache(2)), renewed=lambda _held: LRUCache(2))
"""The boxes this Mac solved last, which hold up to a gigabyte of the GPU each, until another file opens."""

_AROUND: Final = 1.5
_ABOVE: Final = 6.0
_LOOKS: Final = {SourceKind.FIRE: SmokeLook.SOOT, SourceKind.INK: SmokeLook.INK}

# --- [TYPES] ----------------------------------------------------------------------------


class SmokeAround(bpy.types.PropertyGroup):
    """What the selected objects give, in a new box around them."""

    kind: Annotated[str, bpy.props.EnumProperty(name="Gives", description="What the selected objects give", items=enum_items(SourceKind), default=SourceKind.SMOKE)]


class _Solve(msgspec.Struct, frozen=True, eq=False):
    """One solve of a box: the scene read, the solver run on a thread of its own, and the frames shown."""

    addon: Addon
    scene: IdReference[bpy.types.Scene]
    box: IdReference[bpy.types.Object]
    path: Path
    start: int
    earlier: tuple[Path, ...]

    def steps(self, reading: Generator[float, None, Outcome[Recording]], /) -> Generator[float, None, Outcome[OperatorResult]]:
        """Reads, solves and shows, the last as one undo step."""
        recording = yield from portion(reading, start=0.0, share=0.1)
        if isinstance(recording, Error):
            return recording
        solver = SOLVERS[self.addon].setdefault(self.box, FluidSolver())
        folders = FOLDERS[self.addon]
        locked = folders.using(self.path)
        if isinstance(locked, Error):
            return locked
        solved = yield from portion(threaded(solver.frames(recording.ok, self.path, *self.earlier, remember=folders.held.add)), start=0.1, share=0.9)
        yield 1.0
        return combined(self.scene.resolve(), self.box.resolve(), solved).bind(partial(self._shown, recording.ok))

    def _shown(self, recording: Recording, scene: bpy.types.Scene, box: bpy.types.Object, path: Path, /) -> Outcome[OperatorResult]:
        count = len(recording.frames)

        def shown(settings: FluidDomain, folder: PurePosixPath) -> Outcome[OperatorResult]:
            if scene.frame_start != self.start or Path(abspath(bpy.path.abspath(str(folder)))) != self.path or _role(self.addon, box) is not FluidRole.DOMAIN:
                return Error(Fault.of(Reason.UNMET, box, member="the box, start frame and folder of this solve"))
            made = show_frames(self.addon, scene, box, settings, folder / path.name, count, recording.quantities)
            return made.map(lambda _: Finished(reports=(("INFO", f"Solved {count} frames"),)))

        return DOMAIN.read(self.addon, box).bind(lambda settings: frames_folder(box, settings).bind(partial(shown, settings)))


class SmokeAndFire(msgspec.Struct, frozen=True, kw_only=True):
    """Settings, commands and panel of solved smoke and fire. The panel stands in the Physics tab and at each further place in `at`."""

    at: tuple[EditorRegion, ...] = ()

    def declarations(self, addon: Addon) -> Outcome[Declarations]:
        """Returns what objects keep, the volumes made and their folders, the commands with their Add menu entry, and the panel at its places."""

        def closing(*, recover: bool) -> Outcome[None]:
            JOBS[addon].close()
            return FOLDERS[addon].closing(addon, recover=recover)

        def opened(path: str) -> Outcome[None]:
            return FOLDERS[addon].opened(addon, path)

        def saved(path: str) -> Outcome[None]:
            return FOLDERS[addon].saved(addon, path)

        folders = (
            FOLDERS,
            Handler(bpy.app.handlers.load_post, opened),
            Startup(lambda: Ok(None) if FOLDERS[addon].loaded else opened("" if bpy.data.is_dirty else bpy.data.filepath)),
            Handler(bpy.app.handlers.save_post, saved),
            Handler(bpy.app.handlers.exit_pre, lambda recover: closing(recover=recover)),
        )
        return bpy_type(bpy.types.Menu, VIEW3D_MT_volume_add.__name__).map(
            lambda menu: (
                PART,
                SOURCE,
                BODY,
                DOMAIN,
                OBJECTS,
                VOLUMES,
                MATERIALS,
                SOLVERS,
                *folders,
                Append(target=menu, items=(Button(smoke_add),)),
                self.panel.placed(EditorRegion.of(PHYSICS_PT_add), *self.at),
            )
        )

    @property
    def panel(self) -> Panel:
        """Commands over the part the active object takes and its settings."""
        return Panel(
            key="smoke_and_fire",
            items=(
                Layout.row(Button(smoke_add, text="Add..."), Button(smoke_solve, text="Solve"), Button(smoke_remove, text="", icon="TRASH"), align=True),
                Label(_status),
                Property(DataPath(PART, "role", owner=_active)),
                Panel(key="smoke_source", title="Source", data=_taking(FluidRole.SOURCE), items=(Form(SOURCE),)),
                Panel(key="smoke_body", title="In the Way", data=_taking(FluidRole.BODY), items=(Form(BODY),)),
                Panel(
                    key="smoke_box",
                    title="Box",
                    data=_taking(FluidRole.DOMAIN),
                    header=(Form(DOMAIN).panel_header,),
                    items=(
                        *properties(DOMAIN, "cells", "refinement", "medium", "closed", "wind"),
                        _group("motion", "drag", "buoyancy", "swirl", "fading", "cooling"),
                        _group("look", "look", "density", "fuel", "brightness", closed=False),
                        _group("frames", "lead", "substeps", "objects", "use_velocity", "folder"),
                    ),
                ),
            ),
            default_closed=True,
        )


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [LOOKUPS]


def _group(key: str, /, *names: str, closed: bool = True) -> Panel:
    return Panel(key=f"smoke_{key}", title=key.title(), items=properties(DOMAIN, *names), default_closed=closed)


def _active(_addon: Addon, context: bpy.types.Context) -> Option[bpy.types.Object]:
    return context_member(context, bpy.types.ViewLayer).to_option().bind(lambda layer: option.of_optional(layer.objects.active))


def _role(addon: Addon, item: bpy.types.Object, /) -> FluidRole:
    return PART.read(addon, item).map(lambda part: FluidRole(part.role)).default_value(FluidRole.NONE)


def _taking(role: FluidRole, /) -> Callable[[Addon], Outcome[StructReader]]:
    """Finds the active object where it takes one part."""

    def read(addon: Addon, context: bpy.types.Context, _data: BpyStruct) -> tuple[BpyStruct, ...]:
        return tuple(_active(addon, context).filter(lambda item: _role(addon, item) is role).to_list())

    return lambda addon: Ok(partial(read, addon))


def _near(addon: Addon, context: bpy.types.Context, /) -> Option[bpy.types.Object]:
    """Finds the active object where it is a box, or the box whose smoke it is."""
    held = _active(addon, context).to_list()
    return option.of_optional(next((item for active in held for item in (active, active.parent) if item is not None and _role(addon, item) is FluidRole.DOMAIN), None))


def _box(addon: Addon, context: bpy.types.Context, /) -> Outcome[bpy.types.Object]:
    """Finds the box a command works on: the one that is active, or the only one the view layer holds."""

    def only(layer: bpy.types.ViewLayer) -> Outcome[bpy.types.Object]:
        boxes = tuple(item for item in layer.objects if _role(addon, item) is FluidRole.DOMAIN)
        return Ok(boxes[0]) if len(boxes) == 1 else Error(Fault.of(Reason.UNMET, layer, member="a box of smoke as the active object"))

    return _near(addon, context).map(Ok).default_with(lambda: context_member(context, bpy.types.ViewLayer).bind(only))


def _status(addon: Addon, context: bpy.types.Context) -> Iterable[str]:
    """States how fine the box is, and which frames are solved."""

    def lines(box: bpy.types.Object, settings: FluidDomain) -> tuple[str, ...]:
        size = numpy.asarray(box.dimensions) * length_scale(context.scene)
        cell = float(size.max()) / settings.cells
        if cell <= 0.0:
            return (f"{box.name} has no volume",)
        across, down, up = numpy.maximum(numpy.rint(size / cell), 1.0).astype(int).tolist()
        smoke = across * down * up * settings.refinement**3 / 1e6
        fine = f"{across} by {down} by {up} cells of {100.0 * cell:.3g} cm, {smoke:,.1f} million of smoke"
        shown = VOLUMES.find(addon.manifest.id, source=box).map(FOLDERS[addon].status)
        return (fine, shown.default_value("Not solved yet"))

    return _near(addon, context).bind(lambda box: DOMAIN.read(addon, box).map(partial(lines, box)).to_option()).default_value(())


# --- [COMMANDS]


@Operator.of(SmokeAround, invoke=Popup[SmokeAround].dialog(), condition=ACTIVE_OBJECT, icon="OUTLINER_DATA_VOLUME")
def smoke_add(call: Call[SmokeAround]) -> Outcome[OperatorResult]:
    """Have the selected objects give smoke, fire, fog, ink or wind, in a new box around them."""
    addon, kind = call.addon, SourceKind(call.properties.kind)

    def added(scene: bpy.types.Scene, layer: bpy.types.ViewLayer) -> Outcome[OperatorResult]:
        chosen = tuple(item for item in layer.objects.selected if _role(addon, item) is not FluidRole.DOMAIN)
        if not chosen:
            return Error(Fault.of(Reason.UNMET, layer, member="a selected object that gives the smoke"))
        corners = evaluated_depsgraph(layer).map(lambda graph: bound_corners(chosen, graph))
        return corners.bind(partial(boxed, scene, layer, chosen))

    def boxed(scene: bpy.types.Scene, layer: bpy.types.ViewLayer, chosen: tuple[bpy.types.Object, ...], corners: NDArray[numpy.float64]) -> Outcome[OperatorResult]:
        held = corners if len(corners) else numpy.asarray([(*item.matrix_world.translation,) for item in chosen])
        low, high = held.min(axis=0), held.max(axis=0)
        width = max(float((high - low).max()), 0.1 / length_scale(scene))
        first, last = low - _AROUND * width, high + _AROUND * width
        first[2], last[2] = low[2], high[2] + _ABOVE * width
        half, middle, name = (last - first) / 2.0, (last + first) / 2.0, "Smoke Box"

        def giving(item: bpy.types.Object) -> Outcome[None]:
            values = {"kind": kind, **({"flame_height": 2.5 * width, "patches": 0.2 * width} if kind is SourceKind.FIRE else {})}
            return combined(PART.read(addon, item), SOURCE.read(addon, item)).bind(
                lambda part, source: combined(write(part, {"role": FluidRole.SOURCE}, scope=rollback), write(source, values, scope=rollback)).map(lambda *_: None)
            )

        def meshed(mesh: bpy.types.Mesh) -> Outcome[bpy.types.Object]:
            faces = ((0, 1, 3, 2), (4, 6, 7, 5), (0, 4, 5, 1), (2, 3, 7, 6), (0, 2, 6, 4), (1, 5, 7, 3))
            shaped = write_mesh(mesh, numpy.asarray(tuple(product((-1.0, 1.0), repeat=3))) * half, faces)
            return combined(shaped, active_collection(layer)).bind(lambda _, collection: create_object(name, mesh, collection, configure=configured, scope=rollback))

        def configured(item: bpy.types.Object) -> Outcome[object]:
            water: dict[str, str | tuple[str, ...]] = {"medium": Medium.WATER, "closed": tuple(side.value for side in BoxSide)} if kind is SourceKind.INK else {}
            settings = {"look": _LOOKS.get(kind, SmokeLook.SMOKE), "folder": f"//smoke/{bpy.path.clean_name(item.name)}", **water}
            placed = write(item, {"location": tuple(middle.tolist()), "display_type": "BOUNDS", "hide_render": True})
            parts = combined(PART.read(addon, item), DOMAIN.read(addon, item))
            return placed.bind(lambda _: parts.bind(lambda part, domain: combined(write(part, {"role": FluidRole.DOMAIN}), write(domain, settings)).outcome))

        with ExitStack() as rollback:
            made = accumulated(map(giving, chosen)).bind(lambda _: build_id(bpy_call(name, bpy.data.meshes.new, name), Ok, rollback).bind(meshed))
            return commit(made.bind(lambda box: write(layer, {"objects.active": box}, scope=rollback)), rollback).map(lambda _: Finished())

    return combined(context_member(call.context, bpy.types.Scene), context_member(call.context, bpy.types.ViewLayer)).bind(added)


@Operator.of(icon="PLAY")
def smoke_solve(call: Call) -> Generator[float, None, Outcome[OperatorResult]]:
    """Solve the smoke and fire of the box on this Mac, on from the first frame that changed.

    Blender waits while it reads a scene with an unbaked simulation or a Geometry Nodes simulation zone. You can work again while the solver runs.

    Returns:
        Count of the frames shown, or the fault of a scene that cannot be read, a machine without Metal or a file without a place.

    Yields:
        Share of the work done.
    """
    addon, context = call.addon, call.context

    def prepared(scene: bpy.types.Scene, layer: bpy.types.ViewLayer, box: bpy.types.Object) -> Outcome[Generator[float, None, Outcome[OperatorResult]]]:
        def steps(folder: PurePosixPath) -> Generator[float, None, Outcome[OperatorResult]]:
            path = Path(abspath(bpy.path.abspath(str(folder))))
            solve = _Solve(addon, IdReference.of(scene), IdReference.of(box), path, scene.frame_start, tuple(shown_folder(addon, box).to_list()))
            return solve.steps(recorded(addon, scene, layer, box))

        return DOMAIN.read(addon, box).bind(lambda settings: frames_folder(box, settings)).map(steps)

    held = combined(context_member(context, bpy.types.Scene), context_member(context, bpy.types.ViewLayer), _box(addon, context))
    return (yield from continued(held.bind(prepared), lambda steps: steps))


@Operator.of()
def smoke_remove(call: Call) -> Outcome[OperatorResult]:
    """Remove the smoke of the box, and leave the box and its settings. Its frames go as the file closes, once it was saved without them."""

    def removed(box: bpy.types.Object) -> Outcome[OperatorResult]:
        SOLVERS[call.addon].pop(IdReference.of(box), None)
        forgotten = forget_frames(call.addon, box)
        return forgotten.map(lambda count: Finished() if count else Cancelled(reason=f"{box.name} shows no frames"))

    return _box(call.addon, call.context).bind(removed)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["SmokeAndFire"]

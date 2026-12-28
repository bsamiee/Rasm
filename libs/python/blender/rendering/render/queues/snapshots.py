"""Publishes scoped Blend snapshots and their render queue from a captured file."""

from contextlib import ExitStack
import datetime
from pathlib import Path
import posixpath
from string import Formatter

import bpy
from expression import Error, Ok, option, Some
from expression.collections import seq
from expression.extra.result import catch
import msgspec

from rasm.datablocks.operators import call_operator
from rasm.datablocks.rna.structs import context_member
from rasm.datablocks.rna.writes import write
from rasm.nodes.trees.traversal import nested
from rasm.records.faults import accumulated, combined, Faults, Outcome
from rasm.records.files import move, RecordFile
from rasm.records.locks import with_lock
from rasm.render.capture.results import RENDER_ORIGINS
from rasm.render.paths.templates import OutputPath
from rasm.render.queues.jobs import hold_scope, job_name, JobOutput, save_job
from rasm.render.queues.plans import JobScope, Plan, PLAN_DECODER, scene_of
from rasm.render.queues.queue import Dispatcher
from rasm.render.queues.records import no_trailing, PrepareArguments, Refused
from rasm.render.queues.versions import reserved
from rasm.render.resolution.controls import FrameSize
from rasm.render.view_layers.selection import layer_of
from rasm.render_jobs.outputs import NumberKey, Output
from rasm.render_jobs.queues.files import QueueFiles, RunFile
from rasm.render_jobs.queues.inventory import Job, RenderQueue
from rasm.render_jobs.workers.commands import RunCommand
from rasm.render_jobs.workers.targets import MachinePool, SUBMISSION_DECODER

# --- [OPERATIONS] -----------------------------------------------------------------------


def prepared(dispatcher: Dispatcher, arguments: PrepareArguments, trailing: tuple[str, ...]) -> Outcome[int]:
    """Writes each scope's job file and records its submission or refusal."""
    capture = arguments.capture.default_with(lambda: Path(bpy.data.filepath))
    source = Path(arguments.source or bpy.data.filepath).absolute()
    arguments = msgspec.structs.replace(arguments, source=str(source))
    staging = arguments.staging(source)
    host = dispatcher.state.host

    def configure() -> Outcome[None]:
        return (
            option
            .of_optional(arguments.output_directory)
            .map(
                lambda directory: context_member(bpy.context, bpy.types.Preferences).bind(lambda preferences: write(preferences.filepaths, {"render_output_directory": directory})).map(lambda _: None)
            )
            .default_value(Ok(None))
        )

    def planned(plan: Plan) -> Outcome[tuple[Job, ...]]:
        return reserved(plan, dispatcher.routing.pathed, source=Some(source)).bind(
            lambda held: accumulated(snapshot_job(dispatcher, capture, source, staging, held.moment.astimezone().date(), part, scope) for part, scope in enumerate(held.scopes))
        )

    def sent(jobs: tuple[Job, ...]) -> Outcome[tuple[Path, ...]]:
        """Submits the queue. One for other machines too is saved beside the job files, where each of them and anyone who opens this file finds it."""
        queue = RenderQueue(jobs=jobs, blender=bpy.app.version_string, extension=dispatcher.addon.manifest.version)
        folder = staging.with_name(arguments.plan)
        beside = QueueFiles(folder=folder.parent)
        match arguments.target:
            case MachinePool(machines=machines, folder=None) as target if any(machine.command for machine in machines):
                submit, stores = msgspec.structs.replace(target, folder=str(beside.folder)).submit, (host.files, beside)
            case target:
                submit, stores = target.submit, (host.files,)
        return (
            move(staging, folder)
            .bind(lambda _: submit(queue, host))
            .bind(lambda submission: accumulated(RecordFile(path=files.path(arguments.plan, RunFile.SENT), decoder=SUBMISSION_DECODER).write(submission) for files in stores))
        )

    def refused(faults: Faults) -> Outcome[tuple[Path, ...]]:
        return dispatcher.state.refused(arguments.plan, Refused(messages=tuple(fault.message for fault in faults))).bind(lambda _: Error(faults))

    def held() -> Outcome[int]:
        with ExitStack() as cleanup:
            cleanup.callback(dispatcher.addon.log.logging_faults(arguments.released))
            return (
                no_trailing(RunCommand.PREPARE, trailing)
                .bind(lambda _: configure())
                .bind(lambda _: RecordFile(path=host.files.path(arguments.plan, RunFile.PLAN), decoder=PLAN_DECODER).read())
                .bind(planned)
                .bind(sent)
                .or_else_with(refused)
                .map(lambda _: 0)
            )

    return with_lock(host.files.queue(arguments.plan).lease(host.machine), held, timeout=datetime.timedelta())


def snapshot_job(dispatcher: Dispatcher, capture: Path, source: Path, staging: Path, day: datetime.date, part: int, scope: JobScope, /) -> Outcome[Job]:
    """Opens the captured file, sets up what the job renders and where it writes, and saves the job's file."""
    addon, file = dispatcher.addon, staging / job_name(part, scope)

    def opened(scene: bpy.types.Scene) -> Outcome[Job]:
        def routed(placed: OutputPath, active: bpy.types.ViewLayer) -> Outcome[Job]:
            if scope.raw_source is not None:
                scope_effect_outputs(dispatcher, scene)
            prepares = dispatcher.render.prepares(addon, scene).bind(lambda required: Ok(True) if required else RENDER_ORIGINS[addon].finishes_animation(scene, addon))
            texts = accumulated(placed.text(active.name, output) for output in Output)
            return combined(prepares, texts).bind(
                lambda required, held: save_job(
                    scene,
                    scope,
                    file,
                    staging.with_name(staging.name.removeprefix(".")) / file.name,
                    JobOutput(root=str(placed.base), templates={output: posixpath.join(placed.root, text) for output, text in zip(Output, held, strict=True)}, extension_render=required),
                    source=str(source),
                    namespace=addon.manifest.id,
                )
            )

        def located(active: bpy.types.ViewLayer) -> Outcome[Job]:
            with bpy.context.temp_override(view_layer=active):
                return (
                    FrameSize
                    .grow(addon, scene)
                    .bind(lambda _: dispatcher.routing.pathed.path(scene, day, Some(source)))
                    .bind(lambda path: dispatcher.routing.placed(scene, versioned(path, scope.version).copied))
                    .bind(lambda placed: routed(placed, active))
                )

        with ExitStack() as held, bpy.context.temp_override(scene=scene):
            return hold_scope(held, scene, scope).bind(lambda _: layer_of(scene, scope.layer) if scope.layer is not None else context_member(bpy.context, bpy.types.ViewLayer)).bind(located)

    return call_operator(bpy.ops.wm.open_mainfile, {"filepath": str(capture)}).bind(lambda _: scene_of(scope.scene)).bind(opened)


def versioned(path: OutputPath, version: int | None, /) -> OutputPath:
    """Returns the output path under a version, or as it is without one."""
    return path if version is None else msgspec.structs.replace(path, fields=msgspec.structs.replace(path.fields, numbers={**path.fields.numbers, NumberKey.VERSION: version}))


def scope_effect_outputs(dispatcher: Dispatcher, scene: bpy.types.Scene, /) -> None:
    formatter = Formatter()
    managed = dispatcher.routing.held(scene).to_optional()
    effects = nested(entry.node_group for entry in scene.compositor_effects if entry.enable_for_render and entry.node_group is not None and entry.node_group != managed)

    def scoped(node: bpy.types.CompositorNodeOutputFile) -> None:
        templates = catch(lambda: (*formatter.parse(node.directory), *formatter.parse(node.file_name)), exception=ValueError)().default_value(())
        if ("blend_name", "", None) not in (piece[1:] for piece in templates):
            node.directory = posixpath.join(node.directory, "{blend_name}")

    seq.iter(scoped)(node for tree in effects for node in tree.nodes if isinstance(node, bpy.types.CompositorNodeOutputFile))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()

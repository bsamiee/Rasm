"""Publishes scoped Blend snapshots and their render queue from a captured file."""

from contextlib import ExitStack
import datetime
from functools import partial
from hashlib import file_digest
from pathlib import Path
import posixpath
from string import Formatter

import bpy
from expression import Error, Ok, option, Some
from expression.collections import seq
from expression.extra.result import catch
import msgspec

from rasm.blend_files.session import save_blend
from rasm.datablocks.ids.references import IdName
from rasm.datablocks.operators import call_operator
from rasm.datablocks.rna.structs import context_member, struct_at
from rasm.datablocks.rna.writes import write
from rasm.nodes.trees.traversal import nested
from rasm.records.faults import accumulated, combined, Fault, Faults, Outcome, Reason
from rasm.records.files import RecordFile
from rasm.records.locks import with_lock
from rasm.render.capture.frames import source_file
from rasm.render.capture.results import RENDER_ORIGINS
from rasm.render.execution.samples import samples
from rasm.render.paths.templates import OutputPath
from rasm.render.queues.plans import JobScope, Plan, PLAN_DECODER, ranged, scene_of
from rasm.render.queues.queue import Dispatcher
from rasm.render.queues.records import no_trailing, PrepareArguments, Refused
from rasm.render.queues.versions import reserved
from rasm.render.resolution.controls import FrameSize
from rasm.render.view_layers.passes import PassFlags
from rasm.render.view_layers.selection import assign_use, layer_of, solo_uses, used
from rasm.render_jobs.outputs import NumberKey, Output
from rasm.render_jobs.queues.files import QueueFiles, RunFile
from rasm.render_jobs.queues.inventory import FixedCamera, Job, RenderQueue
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
            catch(staging.rename, exception=OSError)(folder)
            .map_error(partial(Fault.of, Reason.UNWRITABLE, folder))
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
    def opened(scene: bpy.types.Scene) -> Outcome[Job]:
        def located(active: bpy.types.ViewLayer) -> Outcome[Job]:
            seq.iter(assign_use)(solo_uses(active) if scope.layer is not None else ())
            with bpy.context.temp_override(view_layer=active):
                return FrameSize.grow(dispatcher.addon, scene).bind(
                    lambda framing: dispatcher.routing.pathed.path(scene, day, Some(source)).bind(
                        lambda path: write_job(dispatcher, scene, active, source, staging, part, scope, path, framing.picture_size)
                    )
                )

        with bpy.context.temp_override(scene=scene):
            camera = scope.camera
            return (
                option
                .of_optional(scope.values)
                .map(lambda snapshot: snapshot.apply(scene).outcome)
                .default_value(Ok(None))
                .bind(
                    lambda _: (
                        write(scene, {"camera": IdName(name=camera.camera), **{f"timeline_markers[{index}].camera": None for index in range(len(scene.timeline_markers))}})
                        if isinstance(camera, FixedCamera)
                        else Ok(None)
                    )
                )
                .bind(lambda _: layer_of(scene, scope.layer) if scope.layer is not None else context_member(bpy.context, bpy.types.ViewLayer))
                .bind(located)
            )

    return call_operator(bpy.ops.wm.open_mainfile, {"filepath": str(capture)}).bind(lambda _: scene_of(scope.scene)).bind(opened)


def write_job(
    dispatcher: Dispatcher, scene: bpy.types.Scene, active: bpy.types.ViewLayer, source: Path, staging: Path, part: int, scope: JobScope, path: OutputPath, pixels: tuple[int, int], /
) -> Outcome[Job]:
    version = scope.version
    numbers = {**path.fields.numbers, NumberKey.VERSION: version} if version is not None else path.fields.numbers
    selected = msgspec.structs.replace(path, fields=msgspec.structs.replace(path.fields, numbers=numbers)).copied
    camera = scope.camera.camera if isinstance(scope.camera, FixedCamera) else None
    name = " ".join(bpy.path.clean_name(held) for held in (scope.scene, scope.layer, camera) if held is not None)
    take = f" v{version}" if scope.raw_frames or scope.raw_source is not None else ""
    file = staging / f"{part}_{name}{take}.blend"

    def routed(placed: OutputPath) -> Outcome[Job]:
        if scope.raw_source is not None:
            scope_effect_outputs(dispatcher, scene)
        layers = used(scene)
        counts = tuple(count for held in layers for count in samples(scene, held).to_list())
        descriptors = PassFlags.of().every
        passes = tuple(sorted({descriptor.path for held in layers for _, descriptor in descriptors for owner in struct_at(held, descriptor.owner).to_list() if descriptor.read(owner) is True}))

        def inventoried(texts: tuple[str, ...], digest: bytes, *, extension_render: bool) -> Job:
            return Job(
                file=str(staging.with_name(staging.name.removeprefix(".")) / file.name),
                digest=digest,
                scene=scene.name,
                layer=scope.layer,
                engine=scene.render.engine,
                frames=ranged(scene),
                camera=scope.camera,
                pixels=pixels,
                samples=sum(counts) if counts and len(counts) == len(layers) else None,
                output_root=str(placed.base),
                outputs={output: posixpath.join(placed.root, template) for output, template in zip(Output, texts, strict=True)},
                passes=passes,
                whole_output=scene.render.is_movie_format and scene.render.save_output,
                prerequisites=scope.prerequisites,
                raw_frames=scope.raw_frames,
                raw_source=scope.raw_source,
                extension_render=extension_render,
            )

        addon = dispatcher.addon
        extension = dispatcher.render.prepares(addon, scene).bind(lambda required: Ok(True) if required else RENDER_ORIGINS[addon].finishes_animation(scene, addon))
        return extension.bind(
            lambda required: save_blend(file, copy=True, compress=True).bind(
                lambda written: combined(
                    accumulated(placed.text(active.name, output) for output in Output), catch(blend_digest, exception=OSError)(written).map_error(partial(Fault.of, Reason.UNREADABLE, written))
                ).map(partial(inventoried, extension_render=required))
            )
        )

    return combined(dispatcher.routing.placed(scene, selected), source_file(dispatcher.addon.manifest.id).write(scene, str(source))).bind(lambda placed, _: routed(placed))


def scope_effect_outputs(dispatcher: Dispatcher, scene: bpy.types.Scene, /) -> None:
    formatter = Formatter()
    managed = dispatcher.routing.held(scene).to_optional()
    effects = nested(entry.node_group for entry in scene.compositor_effects if entry.enable_for_render and entry.node_group is not None and entry.node_group != managed)

    def scoped(node: bpy.types.CompositorNodeOutputFile) -> None:
        templates = catch(lambda: (*formatter.parse(node.directory), *formatter.parse(node.file_name)), exception=ValueError)().default_value(())
        if ("blend_name", "", None) not in (piece[1:] for piece in templates):
            node.directory = posixpath.join(node.directory, "{blend_name}")

    seq.iter(scoped)(node for tree in effects for node in tree.nodes if isinstance(node, bpy.types.CompositorNodeOutputFile))


def blend_digest(path: Path) -> bytes:
    """Computes SHA-256 digest of a snapshot blend file via stdlib `hashlib.file_digest`."""
    with path.open("rb") as stream:
        return file_digest(stream, "sha256").digest()


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()

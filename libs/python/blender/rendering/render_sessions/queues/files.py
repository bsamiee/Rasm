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

from rasm.blend_files.storage.sessions import saved
from rasm.datablocks.ids.references import IdName
from rasm.datablocks.operators import called
from rasm.datablocks.rna.edits import assigned
from rasm.datablocks.rna.paths import rna, rooted, struct_at
from rasm.nodes.trees.traversal import nested
from rasm.records.faults import accumulated, combined, Fault, Faults, Outcome, Reason
from rasm.records.stores import RecordFile
from rasm.render_jobs.outputs import NumberKey, Output
from rasm.render_jobs.queues.files import RunFile
from rasm.render_jobs.queues.inventory import FixedCamera, Job, RenderQueue
from rasm.render_jobs.queues.leases import leased
from rasm.render_jobs.workers.commands import RunCommand
from rasm.render_outputs.paths.templates import OutputPath
from rasm.render_outputs.view_layers.passes import PassFlags
from rasm.render_outputs.view_layers.selection import assign_use, layer_of, solo_uses, used
from rasm.render_sessions.capture.results import RENDER_ORIGINS
from rasm.render_sessions.execution.render import native
from rasm.render_sessions.execution.sample_counts import samples
from rasm.render_sessions.queues.dispatcher import Dispatcher
from rasm.render_sessions.queues.plans import JobScope, Plan, PLAN_DECODER, ranged, scene_of
from rasm.render_sessions.queues.records import no_trailing, PrepareArguments, Refused, Sent, SENT_DECODER
from rasm.render_sessions.queues.reservations import reserved
from rasm.render_sessions.staging.render import StagedRender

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
            .map(lambda directory: rooted(bpy.types.Preferences, bpy.context).bind(lambda preferences: assigned(preferences.filepaths, {("render_output_directory",): directory})))
            .default_value(Ok(None))
        )

    def planned(plan: Plan) -> Outcome[tuple[Job, ...]]:
        if dispatcher.temporal.is_some() and any(scope.prerequisites and scope.raw_source is None for scope in plan.scopes):
            return Error(Fault.of(Reason.OUTSIDE, capture, member="dispatch a new temporal queue from the source blend file"))
        return reserved(plan, dispatcher.routing.pathed, source=Some(source)).bind(
            lambda held: accumulated(snapshot_job(dispatcher, capture, source, staging, held.moment.astimezone().date(), part, scope) for part, scope in enumerate(held.scopes))
        )

    def sent(jobs: tuple[Job, ...]) -> Outcome[Path]:
        queue = RenderQueue(jobs=jobs, blender=bpy.app.version_string, extension=dispatcher.identity.manifest.version)
        folder = staging.with_name(arguments.plan)
        receipt = RecordFile(path=host.files.path(arguments.plan, RunFile.SENT), decoder=SENT_DECODER)
        return (
            catch(staging.rename, exception=OSError)(folder)
            .map_error(partial(Fault.of, Reason.UNWRITABLE, folder))
            .bind(lambda _: arguments.target.sent(queue, host))
            .bind(lambda issued: receipt.written(Sent(queue=queue, target=arguments.target, issued=(issued,))))
        )

    def refused(faults: Faults) -> Outcome[Path]:
        return dispatcher.state.refused(arguments.plan, Refused(messages=tuple(fault.message for fault in faults))).bind(lambda _: Error(faults))

    def held() -> Outcome[int]:
        with ExitStack() as cleanup:
            cleanup.callback(dispatcher.identity.telemetry.reported(arguments.released))
            return (
                no_trailing(RunCommand.PREPARE, trailing)
                .bind(lambda _: configure())
                .bind(lambda _: RecordFile(path=host.files.path(arguments.plan, RunFile.PLAN), decoder=PLAN_DECODER).read())
                .bind(planned)
                .bind(sent)
                .or_else_with(refused)
                .map(lambda _: 0)
            )

    return leased(host.files.lease(arguments.plan), held)


def snapshot_job(dispatcher: Dispatcher, capture: Path, source: Path, staging: Path, day: datetime.date, part: int, scope: JobScope, /) -> Outcome[Job]:
    def opened(scene: bpy.types.Scene) -> Outcome[Job]:
        def located(active: bpy.types.ViewLayer) -> Outcome[Job]:
            seq.iter(assign_use)(solo_uses(active) if scope.layer is not None else ())
            with bpy.context.temp_override(view_layer=active):
                return dispatcher.framed.grown(scene).bind(
                    lambda framing: dispatcher.routing.pathed.path(scene, day, Some(source)).bind(lambda path: write_job(dispatcher, scene, active, source, staging, part, scope, path, framing[1]))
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
                        assigned(scene, {("camera",): IdName(name=camera.camera), **{("timeline_markers", index, "camera"): None for index in range(len(scene.timeline_markers))}})
                        if isinstance(camera, FixedCamera)
                        else Ok(None)
                    )
                )
                .bind(lambda _: layer_of(scene, scope.layer) if scope.layer is not None else rooted(bpy.types.ViewLayer, bpy.context))
                .bind(located)
            )

    return called(bpy.ops.wm.open_mainfile, {"filepath": str(capture)}).bind(lambda _: scene_of(scope.scene)).bind(opened)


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
        passes = tuple(sorted({rna(descriptor.path) for held in layers for _, descriptor in descriptors for owner in struct_at(held, descriptor.owner).to_list() if descriptor.read(owner) is True}))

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
                snapshot_root=str(source.parent) if source.parent != placed.base else None,
                extension_render=extension_render,
            )

        renderer = dispatcher.render
        identity = dispatcher.identity
        staged = renderer.targets(identity, scene).map(bool) if isinstance(renderer, StagedRender) else Ok(renderer is not native)
        extension = staged.bind(lambda required: Ok(True) if required else RENDER_ORIGINS[identity].finishes_animation(scene, identity))
        return extension.bind(
            lambda required: saved(file, bpy.ops.wm.save_as_mainfile, copy=True, compress=True, relative_remap=True).bind(
                lambda written: combined(
                    partial(inventoried, extension_render=required),
                    accumulated(placed.text(active.name, output) for output in Output),
                    catch(blend_digest, exception=OSError)(written).map_error(partial(Fault.of, Reason.UNREADABLE, written)),
                )
            )
        )

    return dispatcher.routing.placed(scene, selected).bind(routed)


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

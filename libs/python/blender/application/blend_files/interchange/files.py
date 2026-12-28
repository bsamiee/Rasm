"""Files of other programs brought in and written out, once or by what a collection stores, with what each one lost on the way."""

from collections import Counter
from collections.abc import Callable, Iterable, Iterator, Mapping
from contextlib import ExitStack
from functools import partial
from itertools import chain, starmap
from pathlib import Path
import re
from tempfile import TemporaryDirectory
from types import MappingProxyType

import bpy
from expression import Error, identity, Ok, option
from expression.collections import seq
from expression.extra.result import catch
import mathutils
import msgspec

from rasm.blend_files.interchange.usd import by_translation, register_hook, UsdHookFactory, write_layer
from rasm.blend_files.session import reported
from rasm.datablocks.errors import bpy_call
from rasm.datablocks.ids.blocks import remove_ids
from rasm.datablocks.operators import call_operator, operator_idname, operator_type, OperatorFunction, OperatorValue
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.structs import BpyStruct, context_member, owning_id, rna_definition
from rasm.datablocks.rna.values import storable_text, Value
from rasm.datablocks.rna.writes import write
from rasm.records.faults import accumulated, combined, completed, Fault, Faults, Outcome, Reason
from rasm.records.files import atomic_write, make_folder
from rasm.records.iterables import grouped
from rasm.records.transactions import commit, remove_on_exit, unwrap

# --- [TYPES] ----------------------------------------------------------------------------


class ImportedFile(msgspec.Struct, frozen=True, kw_only=True):
    """Data-blocks a file became, and the warnings the importer gave.

    A USD hook adds its materials by prim path: `translated` holds what Blender could not hold of each it made editable, `untranslated` the faults of each left to Blender's importer.
    """

    path: Path
    blocks: tuple[bpy.types.ID, ...]
    warnings: tuple[str, ...] = ()
    translated: Mapping[str, tuple[Fault, ...]] = MappingProxyType({})
    untranslated: Mapping[str, Faults] = MappingProxyType({})


class ExportedFile(msgspec.Struct, frozen=True, kw_only=True):
    """What an export wrote, the file asked for last, and the warnings the exporter gave.

    `contents` counts what each exported object and material held. `translated` holds what a USD layer could not hold of each material a hook translated, by prim path.
    """

    files: tuple[Path, ...]
    contents: Mapping[str, Counter[str]]
    warnings: tuple[str, ...] = ()
    translated: Mapping[str, tuple[Fault, ...]] = MappingProxyType({})

    @property
    def path(self) -> Path:
        """The file others open, under the suffix its exporter gave it."""
        return self.files[-1]

    def losses(self, importer: OperatorFunction, /, *, hook: UsdHookFactory | None = None, **options: OperatorValue) -> Outcome[Mapping[str, tuple[Fault, ...]]]:
        """Reads the file back into a scene of its own, removed again, and names what it no longer holds.

        Args:
            importer: Importer of the format (`bpy.ops.import_scene.gltf`).
            hook: Translation of USD materials.
            **options: Options of the importer.

        Returns:
            A fault for each lost layer, group, modifier, custom property or surface input by object and material, and one naming the file for each it lost whole.
        """

        def lost(held: Mapping[str, Counter[str]], name: str, counted: Counter[str]) -> tuple[Fault, ...]:
            return tuple(fault for part in counted - held[name] for fault in Fault.of(Reason.ABSENT, name, member=part)) if name in held else Fault.of(Reason.ABSENT, self.path, member=name)

        def compared(read: ImportedFile) -> Outcome[Mapping[str, tuple[Fault, ...]]]:
            held = _contents(read.blocks)
            rows = {name: faults for name, counted in self.contents.items() if (faults := lost(held, name, counted))}
            return remove_ids(read.blocks).map(lambda _: MappingProxyType(rows))

        with ExitStack() as scope:
            scene = bpy.data.scenes.new(self.path.stem)
            scope.callback(bpy.data.scenes.remove, scene)
            return import_file(importer, self.path, view_layer=scene.view_layers[0], hook=hook, **options).bind(compared)


class HandlerSettings(msgspec.Struct, frozen=True, kw_only=True):
    """File handler a collection imports or exports through (`IO_FH_usd`), its file, and the options of its operator."""

    handler: str
    filepath: str
    properties: Mapping[str, Value] = MappingProxyType({})


# --- [OPERATIONS] -----------------------------------------------------------------------


def export_collection(
    operator: OperatorFunction, collection: bpy.types.Collection, path: Path, /, *, view_layer: bpy.types.ViewLayer | None = None, hook: UsdHookFactory | None = None, **options: OperatorValue
) -> Outcome[ExportedFile]:
    """Exports a collection with an export operator that takes a `collection`, under the operator's own options.

    Args:
        operator: Exporter of the format (`bpy.ops.wm.usd_export`, `bpy.ops.export_scene.gltf`).
        collection: Collection to export. A scene's own collection exports the whole scene.
        path: File to write, its folder created. It and the files beside it take their places once all of them are written.
        view_layer: View layer to evaluate, the context's by default.
        hook: Translation of materials for USD. Blender's own networks are written without one.
        **options: Options of the operator.

    Returns:
        The files, or the faults of the exporter and of each material the hook refused, with whatever stood at `path` left as it was.
    """

    def exported(scene: bpy.types.Scene, layer: bpy.types.ViewLayer, settings: Mapping[str, object]) -> Outcome[ExportedFile]:
        values: dict[str, OperatorValue] = {"collection": "" if collection == scene.collection else collection.name, **options}

        def run(target: Path) -> Outcome[object]:
            return call_operator(operator, {**values, "filepath": str(target)}, override=bpy.context.temp_override(scene=scene, view_layer=layer))

        return _export(operator_idname(operator), path, settings, run, scene=scene, objects=collection.all_objects, hook=hook)

    return combined(_scene_layer(view_layer), _settings(operator, options, bpy.ops.wm.usd_export, hook)).bind(lambda held, settings: exported(*held, settings))


def import_file(operator: OperatorFunction, path: Path, /, *, view_layer: bpy.types.ViewLayer | None = None, hook: UsdHookFactory | None = None, **options: OperatorValue) -> Outcome[ImportedFile]:
    """Imports a file with an import operator under the operator's own options, removing what a failed import created.

    Args:
        operator: Importer of the format (`bpy.ops.wm.usd_import`, `bpy.ops.import_scene.gltf`).
        path: File to read.
        view_layer: View layer whose active collection takes the objects, the context's by default.
        hook: Translation of USD materials. Blender's importer reads each one it leaves.
        **options: Options of the operator.

    Returns:
        The data-blocks created and what became of the materials, or the importer's faults.
    """
    reports: dict[str, Outcome[tuple[Fault, ...]]] = {}
    before = frozenset(bpy.data.all_ids)

    def imported(scene: bpy.types.Scene, layer: bpy.types.ViewLayer, settings: Mapping[str, object]) -> Outcome[object]:
        with ExitStack() as scope:
            ready = register_hook(scope, hook, scene, settings, reports.__setitem__) if hook is not None and settings["import_materials"] else Ok(None)
            return ready.bind(lambda _: call_operator(operator, {**options, "filepath": str(path)}, override=bpy.context.temp_override(scene=scene, view_layer=layer)))

    ready = combined(_scene_layer(view_layer), _settings(operator, options, bpy.ops.wm.usd_import, hook))
    answer, _, warnings = reported(lambda: ready.bind(lambda held, settings: imported(*held, settings)))
    created = tuple(block for block in bpy.data.all_ids if block not in before)
    translated, untranslated = by_translation(reports)
    return answer.map(lambda _: ImportedFile(path=path, blocks=created, warnings=warnings, translated=translated, untranslated=untranslated)).map_error(
        lambda faults: (*faults, *remove_ids(created).swap().default_value(()))
    )


# --- [COLLECTIONS]


def configure_exporters(collection: bpy.types.Collection, exporters: Mapping[str, HandlerSettings], /) -> Outcome[None]:
    """Gives a collection these exporters by name, in this order and in place of any it had, leaving it as it was on a fault."""
    held, earlier, active = collection.exporters, tuple(collection.exporters), collection.active_exporter_index or 0
    shown = next((row.name for row in earlier[active:]), "")
    name_field = Descriptor.of(bpy.types.CollectionExport, "name", bpy.types.StringProperty).prop

    def added(rollback: ExitStack, name: str, settings: HandlerSettings) -> Outcome[bpy.types.CollectionExport]:
        def requested(_: str) -> Outcome[object]:
            return call_operator(bpy.ops.collection.exporter_add, {"name": settings.handler}, override=bpy.context.temp_override(collection=collection), accept=frozenset({"FINISHED"}))

        made = storable_text(name_field, name).bind(requested).map(lambda _: held[-1])
        return remove_on_exit(rollback, held.remove, made).bind(lambda row: _configured(row, settings).map(lambda _: row))

    def replaced(rows: tuple[bpy.types.CollectionExport, ...]) -> None:
        seq.iter(held.remove)(earlier)
        seq.iter(lambda pair: setattr(pair[0], "name", pair[1]))(zip(rows, exporters, strict=True))
        collection.active_exporter_index = max(held.find(shown), 0)

    def configured() -> Outcome[None]:
        with ExitStack() as rollback:
            rollback.callback(setattr, collection, "active_exporter_index", active)
            return commit(accumulated(starmap(partial(added, rollback), exporters.items())).map(replaced), rollback)

    return bpy_call(collection, configured).bind(identity)


def run_exporters(
    collection: bpy.types.Collection, name: str | None = None, /, *, view_layer: bpy.types.ViewLayer | None = None, hook: UsdHookFactory | None = None
) -> Outcome[Mapping[str, ExportedFile]]:
    """Runs a collection's exporters in order up to the first fault, or the one of a name.

    Each file takes its place once all of its export is written. An exporter without a file of its own writes where Blender names one, as Blender does.

    Args:
        collection: Collection holding the exporters.
        name: Exporter to run alone.
        view_layer: View layer to evaluate, the context's by default.
        hook: Translation of the materials of USD ones, which then need a file of their own, as Blender names one only while it writes.

    Returns:
        What each exporter wrote, by its name, or the faults of the first that failed.
    """

    def exported(scene: bpy.types.Scene, layer: bpy.types.ViewLayer, index: int) -> Outcome[tuple[str, ExportedFile]]:
        item = collection.exporters[index]
        properties, label, filepath = item.export_properties, item.name, item.filepath
        if properties is None:
            return Error(Fault.of(Reason.ABSENT, item, member="export_properties"))
        operator = rna_definition(properties).identifier.replace("_OT_", ".").lower()
        if not filepath and hook is not None and operator == operator_idname(bpy.ops.wm.usd_export):
            return Error(Fault.of(Reason.ABSENT, item, member="filepath"))

        def run(target: Path) -> Outcome[object]:
            with ExitStack() as temporary:
                placed = write(item, {"filepath": str(target)}, scope=temporary) if filepath else Ok({})
                override = bpy.context.temp_override(collection=collection, scene=scene, view_layer=layer)
                return placed.bind(lambda _: call_operator(bpy.ops.collection.exporter_export, {"index": index}, override=override))

        settings = {prop.identifier: getattr(properties, prop.identifier) for prop in rna_definition(properties).properties}
        return _export(operator, Path(filepath) if filepath else None, settings, run, scene=scene, objects=collection.all_objects, hook=hook).map(lambda file: (label, file))

    match range(len(collection.exporters)) if name is None else (collection.exporters.find(name),):
        case (-1,):
            return Error(Fault.of(Reason.ABSENT, collection, member=name))
        case indices:
            return _scene_layer(view_layer).bind(lambda held: completed(map(partial(exported, *held), indices))).map(lambda rows: MappingProxyType(dict(rows)))


def configure_importer(collection: bpy.types.Collection, settings: HandlerSettings, /, *, view_layer: bpy.types.ViewLayer | None = None, replace: bool = False) -> Outcome[bpy.types.CollectionImport]:
    """Sets the file a collection is filled from. `replace` lets another handler take over, which removes what the present one imported."""

    def within(scene: bpy.types.Scene, layer: bpy.types.ViewLayer) -> Outcome[bpy.types.CollectionImport]:
        def run(operator: OperatorFunction, owner: bpy.types.Collection, **options: OperatorValue) -> Outcome[object]:
            return call_operator(operator, options, override=bpy.context.temp_override(collection=owner, scene=scene, view_layer=layer))

        def configured(owner: bpy.types.Collection) -> Outcome[bpy.types.CollectionImport]:
            """Adds the importer, which Blender leaves as it is on a collection holding one of that handler."""
            with ExitStack() as rollback:
                if owner.importer is None:
                    rollback.callback(lambda: unwrap(run(bpy.ops.collection.importer_remove, owner)) if owner.importer is not None else None)
                added = run(bpy.ops.collection.importer_add, owner, name=settings.handler)
                found = added.bind(lambda _: option.of_optional(owner.importer).to_result_with(lambda: Fault.of(Reason.ABSENT, owner, member="importer")))
                return commit(found.bind(lambda item: _configured(item, settings).map(lambda _: item)), rollback)

        def replaced(_: Faults) -> Outcome[bpy.types.CollectionImport]:
            """Proves the settings on a collection of their own before the present importer goes."""
            with ExitStack() as temporary:
                candidate = bpy.data.collections.new(settings.handler)
                temporary.callback(bpy.data.collections.remove, candidate)
                return configured(candidate).bind(lambda _: run(bpy.ops.collection.importer_remove, collection)).bind(lambda _: configured(collection))

        return configured(collection).or_else_with(replaced) if replace and collection.importer is not None else configured(collection)

    return _scene_layer(view_layer).bind(lambda held: within(*held))


def _configured(item: bpy.types.CollectionImport | bpy.types.CollectionExport, settings: HandlerSettings, /) -> Outcome[object]:
    """Writes the operator's options, then the file, both or neither."""
    group = item.import_properties if isinstance(item, bpy.types.CollectionImport) else item.export_properties
    with ExitStack() as changes:
        found = option.of_optional(group).to_result_with(lambda: Fault.of(Reason.ABSENT, item, member=settings.handler))
        written = found.bind(lambda held: write(held, settings.properties, scope=changes)) if settings.properties else Ok(None)
        return commit(written.bind(lambda _: write(item, {"filepath": settings.filepath}, scope=changes)), changes)


# --- [WRITING]


def _export(
    operator: str,
    path: Path | None,
    settings: Mapping[str, object],
    run: Callable[[Path], Outcome[object]],
    /,
    *,
    scene: bpy.types.Scene,
    objects: Iterable[bpy.types.Object],
    hook: UsdHookFactory | None,
) -> Outcome[ExportedFile]:
    """Publishes what `run` writes at the path it is given, `None` leaving the place to an exporter of a collection, which names it as it ends."""
    held = tuple(objects)
    contents = _contents((*held, *dict.fromkeys(slot.material for item in held for slot in item.material_slots if slot.material is not None)))
    if path is None:
        done, printed, warnings = reported(lambda: run(Path()))
        files = tuple(map(Path, re.findall(r"(?m)Exported '(.+)'$", printed)))
        return done.bind(lambda _: Ok(ExportedFile(files=files, contents=contents, warnings=warnings)) if files else Error(Fault.of(Reason.ABSENT, operator, member="exported file")))
    asked = Path(bpy.path.abspath(str(path))).absolute()

    def written(folder: Path) -> Outcome[tuple[tuple[Path, ...], Mapping[str, tuple[Fault, ...]]]]:
        target = folder.resolve() / asked.name
        if operator == operator_idname(bpy.ops.wm.usd_export):
            return write_layer(target, settings, run, scene=scene, hook=hook)
        return _write_files(target, run).map(lambda files: (files, MappingProxyType({})))

    answer, _, warnings = reported(lambda: make_folder(asked.parent).bind(written))
    return answer.map(lambda parts: ExportedFile(files=parts[0], contents=contents, warnings=warnings, translated=parts[1]))


def _write_files(path: Path, run: Callable[[Path], Outcome[object]], /) -> Outcome[tuple[Path, ...]]:
    """Runs an exporter in a hidden folder beside the folder of `path`, then gives each file it wrote its place, the one asked for last.

    A relative reference holds in both folders alike, as they share a parent. The root of a drive shares none, so there the exporter writes in place.

    Returns:
        The files in their places, or the faults of `run`, an `ABSENT` one where it ended without a file.
    """
    absent, beside = Fault.of(Reason.ABSENT, path, member="exported file"), catch(TemporaryDirectory[str], exception=OSError)
    neighbor = None if path.parent.is_mount() else beside(dir=path.parent.parent, prefix=".", ignore_cleanup_errors=True).to_option().to_optional()
    if neighbor is None:
        return run(path).bind(lambda _: Ok((path,)) if path.is_file() else Error(absent))

    def place(stage: Path) -> Outcome[Path]:
        return atomic_write(path.parent / stage.relative_to(neighbor.name), lambda target: Ok(stage.replace(target)))

    with neighbor as folder:
        staged = run(Path(folder, path.name)).map(lambda _: sorted((file for file in Path(folder).rglob("*") if file.is_file()), key=lambda file: (file.name == path.name, file)))
        return staged.bind(lambda files: completed(map(place, files))).filter_with(bool, lambda _: absent)


# --- [CONTEXT]


def _scene_layer(view_layer: bpy.types.ViewLayer | None, /) -> Outcome[tuple[bpy.types.Scene, bpy.types.ViewLayer]]:
    """Returns a view layer, the context's when none is given, after the scene holding it."""
    held = Ok(view_layer) if view_layer is not None else context_member(bpy.context, bpy.types.ViewLayer)
    return held.bind(lambda layer: owning_id(layer, bpy.types.Scene).to_result_with(lambda: Fault.of(Reason.ABSENT, layer, member="scene")).map(lambda scene: (scene, layer)))


def _settings(operator: OperatorFunction, options: Mapping[str, OperatorValue], usd: OperatorFunction, hook: UsdHookFactory | None, /) -> Outcome[Mapping[str, object]]:
    """Returns every setting an operator runs with, its own defaults under the options given, or refuses a hook for an operator other than the USD one."""
    if hook is not None and operator_idname(operator) != operator_idname(usd):
        return Error(Fault.of(Reason.OUTSIDE, "hook", operator_idname(operator), member="USD operator"))
    return operator_type(operator).map(lambda definition: {prop.identifier: options.get(prop.identifier, getattr(prop, "default", None)) for prop in definition.properties})


# --- [CONTENTS]


def _contents(blocks: Iterable[bpy.types.ID], /) -> Mapping[str, Counter[str]]:
    """Counts the parts of each object and material by its name: its layers, groups, modifiers, slots and custom properties, and the inputs of its surface."""
    rows = grouped((_key(block.name), tuple(_parts(block))) for block in blocks if isinstance(block, bpy.types.Object | bpy.types.Material))
    return MappingProxyType({name: Counter(chain.from_iterable(parts)) for name, parts in rows.items()})


def _key(name: str, /) -> str:
    """Reads a name as every format spells it, without the number Blender adds to one already taken."""
    return re.sub(r"\W+", "_", re.sub(r"\.\d{3,}$", "", name))


def _parts(block: bpy.types.Object | bpy.types.Material, /) -> Iterator[str]:
    match block:
        case bpy.types.Object(type=kind, data=data):
            yield f"{kind.capitalize()} data"
            yield from chain.from_iterable(map(_named, filter(None, (block, data, getattr(data, "shape_keys", None)))))
            yield from map("custom property {}".format, block.keys())
            if (motion := block.animation_data) is not None and (motion.action is not None or motion.nla_tracks or motion.drivers):
                yield "animation"
        case bpy.types.Material(node_tree=bpy.types.NodeTree() as tree) if (output := tree.get_output_node("ALL")) is not None:
            for link in output.inputs[0].links or ():
                for socket in link.from_node.inputs if link.from_node is not None else ():
                    yield f"texture or node at {socket.name}" if socket.is_linked else f"{socket.name} {_shown(getattr(socket, 'default_value', None))}"
        case _:
            return


def _named(struct: BpyStruct, /) -> Iterator[str]:
    """Names each item of a struct's collections, a UV map or color as the attribute it is."""
    collections = (
        (prop.identifier, prop.fixed_type)
        for prop in rna_definition(struct).properties
        if isinstance(prop, bpy.types.CollectionProperty) and not prop.is_runtime and prop.fixed_type is not None and prop.fixed_type.name_property is not None
    )
    rows = dict.fromkeys(
        (kind.name, item.name)
        for member, kind in collections
        if not issubclass(type(kind), bpy.types.ID)
        for item in getattr(struct, member)
        if item is not None and item.name and not item.name.startswith(".")
    )
    attribute = rna_definition(bpy.types.Attribute).name
    return (f"{kind} {_key(name)}" for kind, name in rows if kind == attribute or (attribute, name) not in rows)


def _shown(value: object, /) -> str:
    """Rounds a value to what a text format keeps."""
    match value:
        case float():
            return f"{value:.3g}"
        case mathutils.Vector() | mathutils.Euler() | bpy.types.bpy_prop_array():
            return " ".join(map(_shown, value[:]))
        case _:
            return str(value)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ExportedFile", "HandlerSettings", "ImportedFile", "configure_exporters", "configure_importer", "export_collection", "import_file", "run_exporters"]

"""Files of other programs brought in and written out, with what each one lost on the way."""

from collections import Counter
from collections.abc import Callable, Iterable, Iterator, Mapping
from contextlib import ExitStack, redirect_stdout
from io import StringIO
from itertools import chain
from pathlib import Path
import re
import sys
from tempfile import TemporaryDirectory
from types import MappingProxyType

import bpy
from expression import Error, Ok
import mathutils
import msgspec

from rasm.blend_files.interchange.usd import by_translation, register_hook, UsdHookFactory, write_layer
from rasm.datablocks.ids.blocks import remove_ids
from rasm.datablocks.operators import call_operator, operator_idname, operator_type, OperatorFunction, OperatorValue
from rasm.datablocks.rna.structs import BpyStruct, context_member, owning_id, rna_definition
from rasm.records.faults import completed, Fault, Faults, Outcome, Reason
from rasm.records.files import atomic_write, make_folder
from rasm.records.iterables import grouped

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
        with ExitStack() as scope:
            scene = bpy.data.scenes.new(self.path.stem)
            scope.callback(bpy.data.scenes.remove, scene)

            def compared(held: ImportedFile) -> Outcome[Mapping[str, tuple[Fault, ...]]]:
                lost = lost_parts(self.path, self.contents, held_parts(held.blocks))
                return remove_ids(held.blocks).map(lambda _: lost)

            return import_file(importer, self.path, view_layer=scene.view_layers[0], hook=hook, **options).bind(compared)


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
    if hook is not None and operator_idname(operator) != operator_idname(bpy.ops.wm.usd_export):
        return Error(Fault.of(Reason.OUTSIDE, "hook", operator_idname(operator), member="USD operator"))

    def exported(scene: bpy.types.Scene, layer: bpy.types.ViewLayer, settings: Mapping[str, object]) -> Outcome[ExportedFile]:
        values: dict[str, OperatorValue] = {"collection": "" if collection == scene.collection else collection.name, **options}

        def run(target: Path) -> Outcome[object]:
            return call_operator(operator, {**values, "filepath": str(target)}, override=bpy.context.temp_override(scene=scene, view_layer=layer))

        return write_export(operator_idname(operator), path, settings, run, scene=scene, objects=collection.all_objects, hook=hook)

    return operator_settings(operator, options).bind(lambda settings: scene_layer(view_layer).bind(lambda held: exported(*held, settings)))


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
    if hook is not None and operator_idname(operator) != operator_idname(bpy.ops.wm.usd_import):
        return Error(Fault.of(Reason.OUTSIDE, "hook", operator_idname(operator), member="USD operator"))
    reports: dict[str, Outcome[tuple[Fault, ...]]] = {}
    before = frozenset(bpy.data.all_ids)

    def imported(settings: Mapping[str, object], scene: bpy.types.Scene, layer: bpy.types.ViewLayer) -> Outcome[object]:
        with ExitStack() as scope:
            ready = register_hook(scope, hook, scene, settings, reports.__setitem__) if hook is not None and settings["import_materials"] else Ok(None)
            return ready.bind(lambda _: call_operator(operator, {**options, "filepath": str(path)}, override=bpy.context.temp_override(scene=scene, view_layer=layer)))

    answer, _, warnings = _reported(lambda: scene_layer(view_layer).bind(lambda held: operator_settings(operator, options).bind(lambda settings: imported(settings, *held))))
    created = tuple(block for block in bpy.data.all_ids if block not in before)
    match answer:
        case Error(faults):
            return Error((*faults, *remove_ids(created).swap().default_value(())))
        case _:
            translated, untranslated = by_translation(reports)
            return Ok(ImportedFile(path=path, blocks=created, warnings=warnings, translated=translated, untranslated=untranslated))


# --- [WRITING]


def write_export(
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
    contents = held_parts((*held, *dict.fromkeys(slot.material for item in held for slot in item.material_slots if slot.material is not None)))
    if path is None:
        done, printed, warnings = _reported(lambda: run(Path()))
        files = tuple(map(Path, re.findall(r"(?m)Exported '(.+)'$", printed)))
        return done.bind(lambda _: Ok(ExportedFile(files=files, contents=contents, warnings=warnings)) if files else Error(Fault.of(Reason.ABSENT, operator, member="exported file")))
    asked = Path(bpy.path.abspath(str(path))).absolute()

    def written(folder: Path) -> Outcome[tuple[tuple[Path, ...], Mapping[str, tuple[Fault, ...]]]]:
        target = folder.resolve() / asked.name
        if operator == operator_idname(bpy.ops.wm.usd_export):
            return write_layer(target, settings, run, scene=scene, hook=hook)
        return _write_files(target, run).map(lambda files: (files, MappingProxyType({})))

    answer, _, warnings = _reported(lambda: make_folder(asked.parent).bind(written))
    return answer.map(lambda parts: ExportedFile(files=parts[0], contents=contents, warnings=warnings, translated=parts[1]))


def _write_files(path: Path, run: Callable[[Path], Outcome[object]], /) -> Outcome[tuple[Path, ...]]:
    """Runs an exporter in a hidden folder beside the folder of `path`, then gives each file it wrote its place, the one asked for last.

    A relative reference holds in both folders alike, as they share a parent. The root of a drive shares none, so there the exporter writes in place.

    Returns:
        The files in their places, or the faults of `run`, an `ABSENT` one where it ended without a file.
    """
    absent = Fault.of(Reason.ABSENT, path, member="exported file")
    try:
        neighbor = None if path.parent.is_mount() else TemporaryDirectory(dir=path.parent.parent, prefix=".", ignore_cleanup_errors=True)
    except OSError:
        neighbor = None
    if neighbor is None:
        return run(path).bind(lambda _: Ok((path,)) if path.is_file() else Error(absent))

    def place(stage: Path) -> Outcome[Path]:
        return atomic_write(path.parent / stage.relative_to(neighbor.name), lambda beside: Ok(stage.replace(beside)))

    with neighbor as folder:
        staged = run(Path(folder, path.name)).map(lambda _: sorted((file for file in Path(folder).rglob("*") if file.is_file()), key=lambda file: (file.name == path.name, file)))
        return staged.bind(lambda files: completed(map(place, files))).filter_with(bool, lambda _: absent)


def _reported[T](run: Callable[[], Outcome[T]], /) -> tuple[Outcome[T], str, tuple[str, ...]]:
    """Returns what `run` answers, what Blender printed meanwhile, and the warnings in it and in the window manager's list, which holds those of an operator another one ran."""
    manager = bpy.context.window_manager
    earlier = {row.session_uid for row in manager.reports} if manager is not None else set()
    with redirect_stdout(StringIO()) as printed:
        answer = run()
    if sys.stdout is not None:
        sys.stdout.write(printed.getvalue())
    label = re.escape(bpy.app.translations.pgettext_rpt("Warning"))
    listed = (row.message for row in (manager.reports if manager is not None else ()) if row.type == "WARNING" and row.session_uid not in earlier)
    return answer, printed.getvalue(), tuple(dict.fromkeys(chain(re.findall(rf"(?m)^(?:{label}|[\d:]+ \| WARNING): (.+)$", printed.getvalue()), listed)))


# --- [CONTEXT]


def scene_layer(view_layer: bpy.types.ViewLayer | None, /) -> Outcome[tuple[bpy.types.Scene, bpy.types.ViewLayer]]:
    """Returns a view layer, the context's when none is given, after the scene holding it."""
    held = Ok(view_layer) if view_layer is not None else context_member(bpy.context, bpy.types.ViewLayer)
    return held.bind(lambda layer: owning_id(layer, bpy.types.Scene).to_result_with(lambda: Fault.of(Reason.ABSENT, layer, member="scene")).map(lambda scene: (scene, layer)))


def operator_settings(operator: OperatorFunction, options: Mapping[str, OperatorValue], /) -> Outcome[Mapping[str, object]]:
    """Returns every setting an operator runs with, its own defaults under the options given."""
    return operator_type(operator).map(lambda definition: {prop.identifier: options.get(prop.identifier, getattr(prop, "default", None)) for prop in definition.properties})


# --- [LOSSES]


def held_parts(blocks: Iterable[bpy.types.ID], /) -> Mapping[str, Counter[str]]:
    """Counts the parts of each object and material by its name: its layers, groups, modifiers, slots and custom properties, and the inputs of its surface."""
    rows = grouped((_key(block.name), tuple(_parts(block))) for block in blocks if isinstance(block, bpy.types.Object | bpy.types.Material))
    return MappingProxyType({name: Counter(chain.from_iterable(parts)) for name, parts in rows.items()})


def lost_parts(path: Path, exported: Mapping[str, Counter[str]], held: Mapping[str, Counter[str]], /) -> Mapping[str, tuple[Fault, ...]]:
    """Returns what was exported and is not in what a file gave back, by the name of the object or material."""
    lost = {name: tuple(parts - held[name]) if name in held else None for name, parts in exported.items()}
    return MappingProxyType({
        name: Fault.of(Reason.ABSENT, path, member=name) if missing is None else tuple(fault for part in missing for fault in Fault.of(Reason.ABSENT, name, member=part))
        for name, missing in lost.items()
        if missing != ()
    })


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

__all__ = ["ExportedFile", "ImportedFile", "export_collection", "import_file"]

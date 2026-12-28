"""Material designs as documents that state every value, with the stages, controls and fields they hold."""

from collections.abc import Iterator, Mapping
import ctypes
from enum import auto, StrEnum
from functools import cached_property, partial, reduce
from itertools import chain, count, starmap, takewhile
from os.path import relpath
from pathlib import Path
import re
from types import MappingProxyType
from typing import Self

from expression import Ok
from expression.extra.result import catch
import msgspec
import numpy
import OpenImageIO

from rasm.bindings.library import Handle
from rasm.bindings.listing import Choice
from rasm.bindings.metal import Texture
from rasm.rasters.files.formats import Storage
from rasm.rasters.files.images import ImageFile
from rasm.records.faults import accumulated, combined, completed, Fault, Outcome, Reason
from rasm.records.files import atomic_write
from rasm.records.hashes import content_hash, ContentHash, file_hash
from rasm.textures.materials.library import MaterialLibrary
from rasm.textures.materials.listing import Control, ControlValue, joined, Part, path_steps, Plane, Role, Slot, Stage, stated
from rasm.textures.materials.programs import Program
from rasm.textures.materials.texture_sets import color_config, read_plane

# --- [TYPES] ----------------------------------------------------------------------------

# --- [CONTROLS]


class Varying(msgspec.Struct, frozen=True, omit_defaults=True):
    """A control that follows a field, held in place of its value. What is left out takes the library's own default.

    - `field`: Name of one in the design, or the field itself where one control alone uses it
    - `knots`: Field values, each in its unit, with the value the control has there. None passes the field through
    - `blend`: Way between two knots
    - `measure`: What a knot stands at, a value of the field or a share of the surface or of the pieces below it
    - `lane`: Channel of the field, or `each` for one of its own to every lane of the control
    - `reach`: Whether the field is read for a texel, a whole piece or an element
    - `value`: What the control has when it stops following, and has now where `follows` is false
    """

    field: str | Mapping[str, object]
    knots: tuple[tuple[float, ControlValue], ...] = ()
    blend: str | None = None
    measure: str | None = None
    lane: str | None = None
    reach: str | None = None
    value: ControlValue | None = None
    follows: bool = True


class Entry(msgspec.Struct, frozen=True):
    """Name, preset and source a design states for a record."""

    name: str | None = None
    base: str | None = None
    source: str | None = None


# --- [STEPS]


class Step(msgspec.Struct, frozen=True, kw_only=True, eq=False, dict=True):
    """One stage of a design at its `place` in the text, `before` and `second` the steps that made the surfaces it takes."""

    place: str
    stage: Stage
    document: Mapping[str, object]
    before: int | None = None
    second: int | None = None

    @cached_property
    def _lists(self) -> Mapping[str, tuple[Part, object]]:
        """The stage and every entry of the lists its document states, by path, each after the one it lies in."""

        def inside(part: Part, document: object, path: str, /) -> Iterator[tuple[str, tuple[Part, object]]]:
            yield path, (part, document)
            for slot in part.slots:
                if slot.record is not None and isinstance(rows := stated(document, slot.path), list):
                    yield from chain.from_iterable(inside(slot.record, row, joined(path, f"{slot.path}[{index}]")) for index, row in enumerate(rows))

        return dict(inside(self.stage, self.document, ""))

    @cached_property
    def parts(self) -> Mapping[str, Part]:
        """The stage at an empty path and every record inside it by its own, the entries its document lists included, each after the one it lies in."""
        inside = ((joined(path, place), part) for path, (whole, _) in self._lists.items() for place, part in (("", whole), *((member.path, member.record) for member in whole.parts)))
        return {path: part for path, part in inside if part is not None}

    @cached_property
    def slots(self) -> Mapping[str, Slot]:
        """Everything the stage holds that is no number and no record, by its path, that of the entries its document lists included."""
        return {joined(path, slot.path): slot for path, (part, _) in self._lists.items() for slot in part.slots}

    @cached_property
    def _records(self) -> Mapping[str, tuple[Part, object]]:
        """Every record the document states something of, with what it states."""
        held = ((path, part, stated(self.document, path)) for path, part in self.parts.items())
        return {path: (part, document) for path, part, document in held if isinstance(document, Mapping)}

    @cached_property
    def entries(self) -> Mapping[str, Entry]:
        """What the design states of the stage, at an empty path, and of each record inside it, by path."""
        return {path: msgspec.convert(held, Entry) for path, (_, held) in self._records.items()}

    @property
    def name(self) -> str | None:
        """What later stages call the surface it makes."""
        return self.entries[""].name

    @property
    def base(self) -> str | None:
        """Preset the stage stands on."""
        return self.entries[""].base

    @cached_property
    def _stated(self) -> Mapping[str, tuple[Control, object]]:
        """What the document holds for each control, apart for each lane of one that varies in some of them."""

        def lanes(path: str, control: Control, held: object, /) -> Iterator[tuple[str, tuple[Control, object]]]:
            match held:
                case None:
                    return
                case list() | tuple() if any(isinstance(lane, Mapping) for lane in held):
                    alone = msgspec.structs.replace(control, lanes=1)
                    yield from ((f"{path}[{index}]", (alone, lane)) for index, lane in enumerate(held))
                case _:
                    yield path, (control, held)

        held = ((joined(path, control.path), control, stated(document, control.path)) for path, (part, document) in self._lists.items() for control in part.controls)
        return dict(chain.from_iterable(starmap(lanes, held)))

    @cached_property
    def values(self) -> Mapping[str, ControlValue]:
        """What every control has that follows no field now, by its path, a choice by its name, and `color[1]` for one lane where another varies."""

        def fixed(control: Control, held: object, /) -> ControlValue:
            match held:
                case str():
                    return held
                case [single] if control.lanes == 1:
                    return control.number(msgspec.convert(single, float))
                case list() | tuple():
                    return tuple(map(control.number, msgspec.convert(held, tuple[float, ...])))
                case _:
                    number = control.number(msgspec.convert(held, float))
                    return (number,) * control.lanes if control.lanes > 1 else number

        following = {path for path, varying in self.varying.items() if varying.follows}
        held = {path: (control, value.get("value") if isinstance(value, Mapping) else value) for path, (control, value) in self._stated.items() if path not in following}
        return {path: fixed(control, value) for path, (control, value) in held.items() if value is not None}

    @cached_property
    def varying(self) -> Mapping[str, Varying]:
        """Every control with a field, by its path or that of its lane, one that keeps its field for later among the `values` too."""
        return {path: msgspec.convert(held, Varying) for path, (_, held) in self._stated.items() if isinstance(held, Mapping) and "field" in held}

    @cached_property
    def controls(self) -> Mapping[str, Control]:
        """Every control the stage has by its path, those of the entries its document lists included. One that names an entry has those of its list as its choices, counted from 1."""

        def chosen(path: str, control: Control, /) -> tuple[Choice, ...]:
            steps = path.split(".")[:-1]
            lists = (joined(".".join(steps[:held]), control.entries) for held in range(len(steps), -1, -1))
            place = next((place for place in lists if place in self.slots or f"{place}[0]" in self.parts), "")
            names = (self.entries.get(entry, Entry()).name or "" for entry in takewhile(self.parts.__contains__, (f"{place}[{index}]" for index in count())))
            return Choice(name="", value=0, title="None"), *(Choice(name=name, value=number, title=name or str(number)) for number, name in enumerate(names, 1))

        held = ((joined(path, control.path), control) for path, (part, _) in self._lists.items() for control in part.controls)
        return {path: msgspec.structs.replace(control, cases=chosen(path, control)) if control.entries else control for path, control in held}

    @cached_property
    def standard(self) -> Mapping[str, ControlValue]:
        """Every control as the presets give it, those the records inside the stage stand on included, as they start where none says anything and left out where one gives it a field. A lane that varies alone stands beside its whole."""

        def given(held: tuple[Mapping[str, ControlValue | None], Mapping[str, str]], row: tuple[str, tuple[Part, object]], /) -> tuple[Mapping[str, ControlValue | None], Mapping[str, str]]:
            (values, bases), (path, (part, _)), base = held, row, self.entries[row[0]].base or ""
            preset = part.bases.get(base)
            if path and (preset is None or bases.get(path) == base):
                return held
            placed = {} if preset is None else {joined(path, place): name for place, name in preset.bases.items()}
            return {**values, **{joined(path, name): value for name, value in part.standard(preset).items()}}, {**bases, **placed}

        start: tuple[Mapping[str, ControlValue | None], Mapping[str, str]] = {}, {}
        found, _ = reduce(given, self._records.items(), start)
        usual = ((path, found.get(path, control.unstated)) for path, control in self.controls.items())
        whole = {path: value for path, value in usual if value is not None}
        lanes = ((path, whole.get(path.rpartition("[")[0]), path_steps(path)[-1]) for path in self._stated if path not in whole)
        return {**whole, **{path: held[index] for path, held, index in lanes if isinstance(held, tuple) and isinstance(index, int)}}

    @cached_property
    def changed(self) -> frozenset[str]:
        """Paths of the controls that differ from what the presets give, a field that a preset brought left out."""
        authored = self.document.get("stated")
        brought = {path for path in self.varying if isinstance(authored, list) and path not in authored and path.rpartition("[")[0] not in authored}
        fixed = {path for path, value in self.values.items() if path not in self.standard or value != self.standard[path]}
        return frozenset({*self.varying, *fixed} - brought)


# --- [DESIGNS]


class Picture(msgspec.Struct, frozen=True):
    """An image a design shows at a place, by its path, and whether it holds a color."""

    place: str
    path: str
    color: bool
    page: int = 0
    layer: str = ""


class Moved(msgspec.Struct, frozen=True, tag="move"):
    """A stage, field or entry taken from another place of the design, as the value of an edit."""

    place: str


class Copied(msgspec.Struct, frozen=True, tag="copy"):
    """What stands at another place of the design, as the value of an edit."""

    place: str


class Variant(msgspec.Struct, frozen=True, tag="variant"):
    """A named state of the design, as the value of an edit. An empty place takes it whole, and a field runs from the design at 0 to it at 1."""

    name: str


class PresetValues(StrEnum):
    """What an edit makes of the presets a place stands on, an empty place standing for the whole design."""

    UPDATE = auto()
    """Takes what the presets give today and keeps what the author set."""

    KEEP = auto()
    """States every value as the author's, so the material stays as it is."""


class Design(msgspec.Struct, frozen=True, kw_only=True, eq=False, dict=True):
    """A material as a document that states every value, so tuning a preset leaves it as it is.

    The library alone reads and changes `text`, which `document` holds as mappings and lists. Images are paths relative to `folder`, or the names
    of `planes` supplied in their place. `fields` holds those of the design by name, each after the ones it reads. Relief is measured after
    the first `formation` steps.
    """

    library: MaterialLibrary
    text: str
    document: Mapping[str, object]
    folder: Path
    steps: tuple[Step, ...]
    fields: Mapping[str, Step]
    formation: int
    seed: int
    images: tuple[Picture, ...]
    planes: Mapping[str, Plane]
    handle: Handle

    @classmethod
    def read(cls, library: MaterialLibrary, source: Path | str | Mapping[str, object], /, *, folder: Path = Path()) -> Outcome[Self]:
        """Reads a design from its file, its text or a mapping of the same form, `folder` holding the images it names.

        A mapping takes a plane wherever the text takes the path of an image, and a `Varying` in place
        of a control's value. A weaving file (WIF) or its text is read as a cloth of its draft and yarns.

        Returns:
            Design, or a fault naming the place refused and what it accepts.
        """
        match source:
            case Path():
                read = catch(Path.read_bytes, exception=OSError)(source).map_error(lambda error: Fault.of(Reason.UNREADABLE, source, error))
                return read.bind(lambda text: cls._read(library, text, source.parent))
            case str():
                return cls._read(library, source.encode(), folder)
            case Mapping():
                text, planes = _encoded(source)
                return cls._read(library, text, folder, planes)

    @cached_property
    def substance(self) -> Stage | None:
        """The last stage that forms a substance, the last of any kind without one, none for a design without stages."""
        stages = tuple(step.stage for step in reversed(self.steps))
        return next((stage for stage in stages if stage.role is Role.SUBSTANCE), next(iter(stages), None))

    @property
    def width(self) -> float:
        """Meters across which a picture shows the material, one for a design without stages."""
        return 1.0 if self.substance is None else self.substance.width

    @cached_property
    def pictures(self) -> Mapping[str, Plane]:
        """Supplied planes by the places of the images they stand for."""
        return {image.place: self.planes[image.path] for image in self.images if image.path in self.planes}

    def value(self, place: str, /) -> object:
        """Reads what the document states at an edit place, including named and indexed members, `None` where it states nothing."""
        return stated(self.document, place)

    def identity(self) -> Outcome[ContentHash]:
        """Hashes what decides the texels of a bake: the text, the content of every image it names and the library that forms it."""
        files = dict.fromkeys(self.folder / image.path for image in self.images if image.path and image.path not in self.planes)
        return combined(self.library.native.identity, accumulated(map(file_hash, files))).map(lambda library, pictures: content_hash(Design, self.text, library, *pictures))

    # --- [EDITS]

    def edited(self, changes: Mapping[str, object], /) -> Outcome[Self]:
        """Changes the design at places, in order and as one edit.

        `{"seed": 27}` changes the draw of the whole design. Zero restores the original stage seeds.
        For example, `{"formed[0].pointing.joint.depth": 0.002}` sets a depth in meters. The name of a stage
        or field opens a place too, and `formed[]` adds to a list. A number ends what a control followed. A mapping
        changes the members it states, one with a `stage` replaces what stands there, a plane stands for an
        image, and `None` removes an entry or restores its preset value. Another `Design`, or a part `lifted` from
        one, is laid with its fields, and `Moved`, `Copied`, `Variant` and `PresetValues` say what else happens at
        a place. `Moved` lays a stage before the one at a place, so `{"formed[]": Moved("weathered[0]")}` has the
        relief measured after a stage that was wear. Text of several lines is that of a file, so the text of a
        weaving file gives a weave its draft and stripes and leaves its yarns.

        Returns:
            The edited design, or a fault at the first refused change with none of them made.
        """
        planes = dict(self.planes)

        def given(value: object, /) -> tuple[str, bytes | int | None]:
            match value:
                case None:
                    return "restore", None
                case PresetValues():
                    return value.value, None
                case Moved(place=name) | Copied(place=name) | Variant(name=name):
                    return str(value.__struct_config__.tag), name.encode()
                case Design():
                    planes.update(value.planes)
                    return "design", ctypes.c_void_p.from_buffer_copy(value.handle).value
                case str() if "\n" in value:
                    return "text", value.encode()
                case _:
                    text, supplied = _encoded(value)
                    planes.update(supplied)
                    return "text", text

        def edit(place: str, kind: str, held: bytes | int | None, /) -> Mapping[str, object]:
            text = {"value": ctypes.cast(ctypes.c_char_p(held), ctypes.c_void_p).value, "count": len(held)} if isinstance(held, bytes) else {"value": held}
            return {"place": place, "kind": kind, **text}

        values = tuple((place, *given(value)) for place, value in changes.items())
        edited = self.library.native.create("material_design_edit", "design", self.handle, edits=tuple(starmap(edit, values)), count=len(values))
        return edited.map(partial(self._opened, self.library, self.folder, planes))

    def lifted(self, place: str, /) -> Outcome[Self]:
        """Makes a design of the stage or list at a place, with the fields and chains it uses."""
        lifted = self.library.native.create("material_design_lift", "design", self.handle, place.encode())
        return lifted.map(partial(self._opened, self.library, self.folder, self.planes))

    def weaving(self, place: str, /) -> Outcome[str]:
        """States the weave at a place as the text of a weaving file, which weaving programs and looms open, over one repeat of its draft and stripes."""
        native, text = self.library.native, ctypes.c_char_p()
        return native.call("material_design_weave_read", "design", self.handle, place.encode(), ctypes.byref(text)).map(lambda _: (text.value or b"").decode())

    def changes(self, other: Self | None = None, /) -> tuple[str, ...]:
        """Lists the places where another design differs, or those that differ from the presets this one stands on."""
        if other is None:
            return tuple(dict.fromkeys(f"{step.place}.{path}" for step in (*self.fields.values(), *self.steps) for path in sorted(step.changed)))
        read = self.library.native.functions["material_design_changes_read"]
        places = (ctypes.c_char_p * msgspec.convert(read(self.handle, other.handle, None, 0), int))()
        read(self.handle, other.handle, places, len(places))
        return tuple(place.decode() for place in places if place is not None)

    # --- [USES]

    def program(self) -> Outcome[Program]:
        """Compiles the design with its images, each read once for as long as a program that shows it lives."""

        def texture(image: Picture, /) -> Outcome[Texture | None]:
            path, plane = self.folder / image.path, self.planes.get(image.path)
            if not image.path:
                return Ok(None)
            if plane is not None:
                return self.library.picture(image.path, lambda: Ok(plane))
            written = catch(Path.stat, exception=OSError)(path).map_error(partial(Fault.of, Reason.UNREADABLE, path))
            return written.bind(
                lambda file: self.library.picture(
                    (path.resolve(), file.st_mtime_ns, file.st_size, image.color, image.page, image.layer), lambda: read_plane(path, color=image.color, page=image.page, layer=image.layer)
                )
            )

        def compiled(pictures: tuple[Texture | None, ...], /) -> Outcome[Program]:
            name = "design" if self.substance is None else self.substance.name
            made = self.library.native.create("material_design_compile", name, self.handle, textures=pictures, texture_count=len(pictures), backing=None)
            held, places = tuple(picture for picture in pictures if picture is not None), tuple(image.place for image in self.images)
            return made.map(lambda handle: Program(library=self.library, name=name, width=self.width, places=places, pictures=held, native=handle))

        return self.library.device.bind(lambda _: completed(map(texture, self.images))).bind(compiled)

    def write(self, path: Path, /) -> Outcome[Path]:
        """Writes the design for any machine, its image paths relative to the new folder and supplied planes saved in `textures` there.

        A plane is named by its content, so designs in one folder share the file of a plane they share.

        Returns:
            Path, or the fault of the first plane or file that could not be written.
        """

        def saved(name: str, /) -> Outcome[tuple[str, str]]:
            pixels, target = self.planes[name], path.parent / "textures" / name
            rows, columns = pixels.shape[:2]
            lanes = pixels.size // (rows * columns)
            header = OpenImageIO.ImageSpec(columns, rows, lanes, OpenImageIO.FLOAT)
            image = ImageFile(pixels=pixels.reshape(rows, columns, lanes), colorspace="lin_rec709", header=header)
            stored = Ok(target) if target.is_file() else image.written(target, Storage(), {}, color_config(), straight=True)
            return stored.map(lambda _: (name, f"textures/{name}"))

        def rebased(files: tuple[tuple[str, str], ...], /) -> Outcome[Self]:
            relocated = dict(files)

            @catch(exception=ValueError)
            def between(target: Path, /) -> str:
                """Finds the way from the new folder, none where they lie on two Windows drives."""
                return relpath(target, path.parent)

            def beside(image: Picture, /) -> str:
                """States an image by its path from the new folder as every machine reads it, whole where no way leads there."""
                target = self.folder / image.path
                return relocated.get(image.path) or Path(between(target).default_with(lambda _: str(target.resolve()))).as_posix()

            paths = {image.place: {"path": beside(image)} for image in self.images if image.path}
            moved = self.edited(paths) if paths else Ok(self)
            return moved.map(lambda design: msgspec.structs.replace(design, folder=path.parent))

        return completed(map(saved, self.planes)).bind(rebased).bind(lambda design: atomic_write(path, design.text.encode()))

    # --- [NATIVE]

    @classmethod
    def _read(cls, library: MaterialLibrary, text: bytes, folder: Path, planes: Mapping[str, Plane] = MappingProxyType({}), /) -> Outcome[Self]:
        return library.native.create("material_design_read", "design", library.native.handle, text, len(text)).map(partial(cls._opened, library, folder, planes))

    @classmethod
    def _opened(cls, library: MaterialLibrary, folder: Path, planes: Mapping[str, Plane], handle: Handle, /) -> Self:
        """Reads what an immutable native design holds, and none of its image files."""
        native, stages = library.native, library.listing.stages
        graph = native.read("material_design_graph_read", handle)
        text = msgspec.convert(native.functions["material_design_text_read"](handle), bytes).decode()
        document = msgspec.json.decode(text, type=dict[str, object])

        def step(node: ctypes.Structure, /) -> Step:
            place = node.place.decode()
            held = msgspec.convert(stated(document, place) or stated({"chains": library.listing.chains}, place), dict[str, object])
            return Step(place=place, stage=stages[node.stage.decode()], document=held, before=node.before - 1 if node.before else None, second=node.second - 1 if node.second else None)

        def image(held: ctypes.Structure, /) -> Picture:
            return Picture(held.place.decode(), held.path.decode(), bool(held.color), held.page, held.layer.decode())

        laws = (node for node in graph.fields[: graph.field_count] if re.fullmatch(rb"fields\.[^.\[]+", node.place))
        return cls(
            library=library,
            text=text,
            document=document,
            folder=folder,
            steps=tuple(map(step, graph.nodes[: graph.count])),
            fields={law.place.removeprefix("fields."): law for law in map(step, laws)},
            formation=graph.formed or graph.count,
            seed=graph.seed,
            images=tuple(map(image, graph.images[: graph.image_count])),
            planes=MappingProxyType({name: plane for name, plane in planes.items() if name in text}),
            handle=handle,
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def _encoded(value: object, /) -> tuple[bytes, Mapping[str, Plane]]:
    """Writes a value as a design states it, with a name from its content in place of each plane."""
    planes = dict[str, Plane]()

    def named(held: object, /) -> object:
        match held:
            case numpy.ndarray():
                plane = numpy.asarray(held, numpy.float32)
                name = f"{content_hash(Design, arrays=(plane,)).hex()}.exr"
                planes[name] = plane
                return name
            case numpy.generic():
                return held.item()
            case Path():
                return held.as_posix()
            case _:
                raise NotImplementedError(type(held))

    return msgspec.json.encode(value, enc_hook=named), planes


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Copied", "Design", "Entry", "Moved", "PresetValues", "Step", "Variant", "Varying"]

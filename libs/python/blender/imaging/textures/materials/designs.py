"""Material designs as documents that state every value, with the stages, controls and fields they hold."""

from collections.abc import Iterator, Mapping
import ctypes
from enum import auto, StrEnum
from functools import cache, cached_property, partial, reduce
from itertools import chain
from os.path import relpath
from pathlib import Path
import re
from types import MappingProxyType
from typing import Self

from expression import Ok, Some
from expression.extra.result import catch
import msgspec
import numpy
import OpenImageIO
import PyOpenColorIO

from rasm.bindings.library import Handle
from rasm.bindings.listing import named
from rasm.bindings.metal import Texture
from rasm.rasters.color.processors import space_processor
from rasm.rasters.files.formats import Storage
from rasm.rasters.files.images import ImageFile, read_file
from rasm.records.faults import accumulated, combined, completed, Fault, Outcome, Reason
from rasm.records.files import atomic_write
from rasm.records.hashes import content_hash, ContentHash, file_hash
from rasm.textures.materials.devices import Device
from rasm.textures.materials.library import MaterialLibrary
from rasm.textures.materials.listing import Control, joined, Part, Plane, Role, SlotKind, Stage, Value
from rasm.textures.materials.programs import Program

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
    knots: tuple[tuple[float, Value], ...] = ()
    blend: str | None = None
    measure: str | None = None
    lane: str | None = None
    reach: str | None = None
    value: Value | None = None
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
    def entries(self) -> Mapping[str, Entry]:
        """What the design states of the stage, at an empty path, and of each record inside it, by path."""
        return {path: msgspec.convert(held, Entry) for path, (_, held) in self._records.items()}

    @cached_property
    def _records(self) -> Mapping[str, tuple[Part, Mapping[str, object]]]:
        """The stage and every record the document states inside it, entries of lists of any length included."""

        def inside(part: Part, document: Mapping[str, object], path: str, /) -> Iterator[tuple[str, tuple[Part, Mapping[str, object]]]]:
            yield path, (part, document)
            for member in part.parts:
                held = _descended(document, member.path)
                if member.record is not None and "." not in member.path and isinstance(held, Mapping):
                    yield from inside(member.record, held, joined(path, member.path))
            for slot in part.slots:
                rows = _descended(document, slot.path)
                if slot.kind is SlotKind.ROWS and slot.record is not None and "." not in slot.path and isinstance(rows, list):
                    yield from chain.from_iterable(inside(slot.record, row, joined(path, f"{slot.path}[{index}]")) for index, row in enumerate(rows) if isinstance(row, Mapping))

        return dict(inside(self.stage, self.document, ""))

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
                case list() if any(isinstance(lane, Mapping) for lane in held):
                    alone = msgspec.structs.replace(control, lanes=1)
                    yield from ((f"{path}[{index}]", (alone, lane)) for index, lane in enumerate(held))
                case _:
                    yield path, (control, held)

        return dict(
            chain.from_iterable(
                lanes(joined(path, control.path), control, _descended(document, control.path))
                for path, (part, document) in self._records.items()
                for control in part.controls
                if "." not in control.path
            )
        )

    @cached_property
    def values(self) -> Mapping[str, Value]:
        """What every control has that follows no field now, by its path, a choice by its name, and `color[1]` for one lane where another varies."""

        def fixed(control: Control, held: object, /) -> Value:
            match held:
                case str():
                    return held
                case [single] if control.lanes == 1:
                    return control.number(msgspec.convert(single, float))
                case list():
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
    def standard(self) -> Mapping[str, Value]:
        """Every control as the presets give it, those the records inside the stage stand on included, by the paths of `values` and `varying`."""

        def given(held: tuple[Mapping[str, Value], Mapping[str, str]], row: tuple[str, tuple[Part, object]], /) -> tuple[Mapping[str, Value], Mapping[str, str]]:
            (values, bases), (path, (part, _)) = held, row
            base = self.entries[path].base or ""
            preset = part.bases.get(base)
            if path and (preset is None or bases.get(path) == base):
                return held
            placed = {} if preset is None else {joined(path, place): name for place, name in preset.bases.items()}
            return {**values, **{joined(path, name): value for name, value in part.standard(preset).items()}}, {**bases, **placed}

        start: tuple[Mapping[str, Value], Mapping[str, str]] = {}, {}
        whole, _ = reduce(given, self._records.items(), start)

        def lane(path: str, /) -> Iterator[tuple[str, Value]]:
            control, _, index = path.removesuffix("]").rpartition("[")
            match whole.get(path, whole.get(control)):
                case tuple() as lanes if path not in whole:
                    yield path, lanes[int(index)]
                case None:
                    return
                case value:
                    yield path, value

        return dict(chain.from_iterable(map(lane, self._stated)))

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


class Moved(msgspec.Struct, frozen=True):
    """A stage, field or entry taken from another place of the design, as the value of an edit."""

    place: str


class Copied(msgspec.Struct, frozen=True):
    """What stands at another place of the design, as the value of an edit."""

    place: str


class Variant(msgspec.Struct, frozen=True):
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
    images: tuple[Picture, ...]
    planes: Mapping[str, Plane]
    handle: Handle

    @classmethod
    def read(cls, library: MaterialLibrary, source: Path | str | Mapping[str, object], /, *, folder: Path = Path()) -> Outcome[Self]:
        """Reads a design from its file, its text or a mapping of the same form, `folder` holding the images it names.

        A mapping takes a plane wherever the text takes the path of an image, and a `Varying` in place
        of a control's value.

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

    @property
    def stages(self) -> tuple[Stage, ...]:
        """Stages in the order they form the surface."""
        return tuple(step.stage for step in self.steps)

    @cached_property
    def substance(self) -> Stage | None:
        """The last stage that forms a substance, the last of any kind without one, none for a design without stages."""
        return next((stage for stage in reversed(self.stages) if stage.role is Role.SUBSTANCE), next(reversed(self.stages), None))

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
        return _descended(self.document, place)

    def names_before(self, place: str, /) -> Outcome[tuple[str, ...]]:
        """Finds the named results a stage at a place can take, or one appended to the list there.

        Returns:
            Names in the order they are made, or a fault for a place that holds neither a stage nor a list of them.
        """
        ends = {**{step.place.rpartition("[")[0]: index for index, step in enumerate(self.steps, 1)}, **{step.place: index for index, step in enumerate(self.steps)}}
        places = {"formed": self.formation, "weathered": len(self.steps), **ends}
        return named(places, place, "design").map(lambda stop: tuple(step.name for step in self.steps[:stop] if step.name is not None))

    def identity(self) -> Outcome[ContentHash]:
        """Hashes what decides the texels of a bake: the text, the content of every image it names and the library that forms it."""
        files = dict.fromkeys(self.folder / image.path for image in self.images if image.path and image.path not in self.planes)
        return combined(self.library.native.identity, accumulated(map(file_hash, files))).map(lambda library, pictures: content_hash(Design, self.text, library, *pictures))

    # --- [EDITS]

    def edited(self, changes: Mapping[str, object], /) -> Outcome[Self]:
        """Changes the design at places, in order and as one edit.

        For example, `{"formed[0].pointing.joint.depth": 0.002}` sets a depth in meters. The name of a stage
        or field opens a place too, and `formed[]` adds to a list. A number ends what a control followed. A mapping
        changes the members it states, one with a `stage` replaces what stands there, a plane stands for an
        image, and `None` removes an entry or restores its preset value. Another `Design` is laid with its
        fields, and `Moved`, `Copied`, `Variant` and `PresetValues` say what else happens at a place.

        Returns:
            The edited design, or a fault at the first refused change with none of them made.
        """
        native = self.library.native
        kinds, record = self.library.listing.interface.cases["material_edit_kind"], native.records.types.structure("material_edit")
        planes = dict(self.planes)

        def stated(value: object, /) -> tuple[str, bytes | None, int | None]:
            match value:
                case None:
                    return "restore", None, None
                case PresetValues():
                    return value.value, None, None
                case Moved(place=place):
                    return "move", place.encode(), None
                case Copied(place=place):
                    return "copy", place.encode(), None
                case Variant(name=name):
                    return "variant", name.encode(), None
                case Design():
                    planes.update(value.planes)
                    return "design", None, ctypes.cast(value.handle, ctypes.c_void_p).value
                case _:
                    text, supplied = _encoded(value)
                    planes.update(supplied)
                    return "text", text, None

        rows = tuple((place.encode(), *stated(value)) for place, value in changes.items())
        edits = (record * len(rows))(
            *(
                record(place=place, value=address if text is None else ctypes.cast(ctypes.c_char_p(text), ctypes.c_void_p).value, count=len(text or b""), kind=kinds[kind])
                for place, kind, text, address in rows
            )
        )
        return native.create("design_edit", "design", self.handle, edits, len(rows)).map(partial(self._opened, self.library, self.folder, planes))

    def moved(self, place: str, offset: int, /) -> Outcome[Self]:
        """Moves a stage within its list, preserving the relative order of its siblings."""

        def reordered(step: Step, /) -> Outcome[Self]:
            siblings, _, text = step.place.removesuffix("]").rpartition("[")
            index, last = int(text), len(msgspec.convert(self.value(siblings), list[object])) - 1
            target = min(max(index + offset, 0), last)
            return Ok(self) if target == index else self.edited({f"{siblings}[{target + (target > index)}]": Moved(step.place)})

        return named({step.place: step for step in self.steps}, place, "design").bind(reordered)

    def lifted(self, place: str, /) -> Outcome[Self]:
        """Makes a design of the stage or list at a place, with the fields and chains it uses."""
        lifted = self.library.native.create("design_lift", "design", self.handle, place.encode())
        return lifted.map(partial(self._opened, self.library, self.folder, self.planes))

    def changes(self, other: Self | None = None, /) -> tuple[str, ...]:
        """Lists the places where another design differs, or those that differ from the presets this one stands on."""
        if other is None:
            return tuple(dict.fromkeys(f"{step.place}.{path}" for step in (*self.fields.values(), *self.steps) for path in sorted(step.changed)))
        read = self.library.native.functions["design_changes_read"]
        count = read(self.handle, other.handle, None, 0)
        places = (ctypes.c_char_p * count)()
        read(self.handle, other.handle, places, count)
        return tuple(place.decode() for place in places if place is not None)

    def measured_after(self, place: str, /) -> Outcome[Self]:
        """Measures relief after a stage of the final surface, which later ones wear."""
        lists = tuple((name, msgspec.convert(self.document.get(name, []), list[object])) for name in ("formed", "weathered"))
        order = tuple((f"{name}[{index}]", stage) for name, stages in lists for index, stage in enumerate(stages))

        def divided(boundary: int, /) -> Outcome[Self]:
            stages = tuple(stage for _, stage in order)
            return self._restated({**self.document, "formed": stages[:boundary], "weathered": stages[boundary:]}, self.folder)

        return named({name: index for index, (name, _) in enumerate(order, 1)}, place, "design").bind(divided)

    # --- [USES]

    def program(self) -> Outcome[Program]:
        """Compiles the design with its images, each read once for as long as a program that shows it lives."""

        def texture(device: Device, image: Picture, /) -> Outcome[Texture | None]:
            path, plane = self.folder / image.path, self.planes.get(image.path)
            if not image.path:
                return Ok(None)
            if plane is not None:
                return device.picture(image.path, lambda: Ok(plane))
            written = catch(Path.stat, exception=OSError)(path).map_error(partial(Fault.of, Reason.UNREADABLE, path))
            return written.bind(lambda file: device.picture((path.resolve(), file.st_mtime_ns, file.st_size, image.color), lambda: _pixels(path, color=image.color)))

        def compiled(device: Device, pictures: tuple[Texture | None, ...], /) -> Outcome[Program]:
            name = "design" if self.substance is None else self.substance.name
            addresses = (ctypes.c_void_p * len(pictures))(*(None if picture is None else picture.native for picture in pictures))
            made = self.library.native.create("design_compile", name, self.handle, addresses, len(addresses), None)
            held, places = tuple(picture for picture in pictures if picture is not None), tuple(image.place for image in self.images)
            return made.map(lambda handle: Program(library=self.library, device=device, name=name, width=self.width, places=places, pictures=held, handle=handle))

        return self.library.device.bind(lambda device: completed(texture(device, image) for image in self.images).bind(lambda pictures: compiled(device, pictures)))

    def written(self, path: Path, /) -> Outcome[Path]:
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
            stored = Ok(target) if target.is_file() else image.written(target, Storage(), {}, _color_config(), straight=True)
            return stored.map(lambda _: (name, f"textures/{name}"))

        def rebased(files: tuple[tuple[str, str], ...], /) -> Outcome[Self]:
            relocated = dict(files)
            paths = {image.place: relocated.get(image.path) or _between(self.folder / image.path, path.parent) for image in self.images if image.path}
            moved = self.edited({place: {"path": held} for place, held in paths.items()}) if paths else Ok(self)
            return moved.map(lambda design: msgspec.structs.replace(design, folder=path.parent))

        return completed(map(saved, self.planes)).bind(rebased).bind(lambda design: atomic_write(path, design.text.encode()))

    # --- [NATIVE]

    def _restated(self, document: Mapping[str, object], folder: Path, /) -> Outcome[Self]:
        return self._read(self.library, msgspec.json.encode(document), folder, self.planes)

    @classmethod
    def _read(cls, library: MaterialLibrary, text: bytes, folder: Path, planes: Mapping[str, Plane] = MappingProxyType({}), /) -> Outcome[Self]:
        return library.native.create("design_read", "design", library.handle, text, len(text)).map(partial(cls._opened, library, folder, planes))

    @classmethod
    def _opened(cls, library: MaterialLibrary, folder: Path, planes: Mapping[str, Plane], handle: Handle, /) -> Self:
        """Reads what an immutable native design holds, and none of its image files."""
        functions, stages = library.native.functions, library.listing.stages
        graph = functions["design_graph_read"](handle).contents
        text = functions["design_text_read"](handle).decode()
        document = msgspec.json.decode(text, type=dict[str, object])

        def step(node: ctypes.Structure, /) -> Step:
            place = node.place.decode()
            stated = msgspec.convert(_descended(document, place), dict[str, object])
            return Step(place=place, stage=stages[node.stage.decode()], document=stated, before=node.before - 1 if node.before else None, second=node.second - 1 if node.second else None)

        def image(held: ctypes.Structure, /) -> Picture:
            return Picture(held.place.decode(), held.path.decode(), bool(held.color))

        steps, laws = tuple(map(step, graph.nodes[: graph.count])), tuple(map(step, graph.fields[: graph.field_count]))
        return cls(
            library=library,
            text=text,
            document=document,
            folder=folder,
            steps=steps,
            fields={law.place.removeprefix("fields."): law for law in laws if re.fullmatch(r"fields\.[^.\[]+", law.place)},
            formation=graph.formed or graph.count,
            images=tuple(map(image, graph.images[: graph.image_count])),
            planes=MappingProxyType({name: plane for name, plane in planes.items() if name in text}),
            handle=handle,
        )


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [DOCUMENTS]


def _descended(document: object, place: str, /) -> object:
    """Reads a place such as `formed[0].lots.red.share`, a name inside a list finding the entry that states it."""

    def entered(held: object, step: str, /) -> object:
        match held:
            case Mapping():
                return held.get(step)
            case list() if step.startswith("["):
                index = int(step[1:-1])
                return held[index] if index < len(held) else None
            case list():
                return next((entry for entry in held if isinstance(entry, Mapping) and entry.get("name") == step), None)
            case _:
                return None

    return reduce(entered, re.findall(r"[^.\[\]]+|\[\d+\]", place), document)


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


# --- [IMAGES]


def _between(target: Path, folder: Path, /) -> str:
    """Returns the path to a file from a folder as every machine reads it, whole where they lie on two Windows drives."""
    try:
        return Path(relpath(target, folder)).as_posix()
    except ValueError:
        return target.resolve().as_posix()


@cache
def _color_config() -> PyOpenColorIO.Config:
    return PyOpenColorIO.Config.CreateFromBuiltinConfig("cg-config-latest")


def _pixels(path: Path, /, *, color: bool) -> Outcome[Plane]:
    """Reads an image as a plane, converted to linear Rec.709 where it holds a color and as stored where it holds data."""
    config = _color_config()

    def converted(image: ImageFile, /) -> Outcome[Plane]:
        return space_processor(config, image.colorspace, "lin_rec709").map(lambda cpu: image.transformed(cpu, "lin_rec709", straight=True).pixels)

    if not color:
        return read_file(path, config, colorspace=Some(PyOpenColorIO.ROLE_DATA)).map(lambda image: image.pixels)
    options = OpenImageIO.ImageSpec()
    options.attribute("oiio:UnassociatedAlpha", 1)
    return read_file(path, config, options=Some(options)).bind(converted)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Copied", "Design", "Entry", "Moved", "Picture", "PresetValues", "Step", "Variant", "Varying"]

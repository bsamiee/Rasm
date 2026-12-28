"""Material designs as documents that state every value, with the stages, controls and fields they hold."""

from collections.abc import Iterator, Mapping
import ctypes
from functools import cache, cached_property, partial, reduce
from itertools import chain, starmap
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

from rasm.rasters.color.processors import space_processor
from rasm.rasters.files.formats import Storage
from rasm.rasters.files.images import ImageFile, read_file
from rasm.records.faults import accumulated, combined, completed, Fault, Outcome, Reason
from rasm.records.files import atomic_write
from rasm.records.hashes import content_hash, ContentHash, file_hash
from rasm.textures.materials.devices import Texture
from rasm.textures.materials.library import MaterialLibrary
from rasm.textures.materials.listing import Control, named, Plane, Role, Stage, Value
from rasm.textures.materials.programs import Program

# --- [TYPES] ----------------------------------------------------------------------------

# --- [CONTROLS]


class Varying(msgspec.Struct, frozen=True, omit_defaults=True):
    """A control that runs from `least` to `most` with a field, held in place of the control's value.

    `field` names one of the design, or states it where one control alone uses it. `lane` reads
    another channel of a named field than its own.
    """

    field: str | Mapping[str, object]
    least: float | tuple[float, ...]
    most: float | tuple[float, ...]
    lane: int | None = None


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
        paths = ("", *(member.path for member in self.stage.parts))
        stated = {path: held for path in paths if isinstance(held := _descended(self.document, path), Mapping)}
        return {path: msgspec.convert(held, Entry) for path, held in stated.items()}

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

        def lanes(control: Control, /) -> Iterator[tuple[str, tuple[Control, object]]]:
            match _descended(self.document, control.path):
                case None:
                    return
                case list() as held if any(isinstance(lane, Mapping) for lane in held):
                    yield from ((f"{control.path}[{index}]", (control, lane)) for index, lane in enumerate(held))
                case held:
                    yield control.path, (control, held)

        return dict(chain.from_iterable(map(lanes, self.stage.controls)))

    @cached_property
    def values(self) -> Mapping[str, Value]:
        """Every fixed control by its path, a choice by its name, and `color[1]` for one lane where another varies."""

        def fixed(control: Control, held: object, /) -> Value:
            match held:
                case str():
                    return held
                case list():
                    return tuple(map(control.number, msgspec.convert(held, tuple[float, ...])))
                case _:
                    return control.number(msgspec.convert(held, float))

        return {path: fixed(control, held) for path, (control, held) in self._stated.items() if not isinstance(held, Mapping)}

    @cached_property
    def varying(self) -> Mapping[str, Varying]:
        """Every control that follows a field, by its path or that of its lane."""
        return {path: msgspec.convert(held, Varying) for path, (_, held) in self._stated.items() if isinstance(held, Mapping)}

    @cached_property
    def standard(self) -> Mapping[str, Value]:
        """Every control as the preset of the stage gives it, by the paths of `values` and `varying`."""
        whole = self.stage.standard(None if self.base is None else self.stage.bases[self.base])

        def lane(path: str, /) -> Value:
            control, _, index = path.removesuffix("]").rpartition("[")
            match whole[control]:
                case tuple() as lanes:
                    return lanes[int(index)]
                case single:
                    return single

        return {path: whole[path] if path in whole else lane(path) for path in self._stated}

    @cached_property
    def changed(self) -> frozenset[str]:
        """Paths of the controls that differ from the preset."""
        return frozenset({*self.varying, *(path for path, value in self.values.items() if value != self.standard[path])})


# --- [DESIGNS]


class Picture(msgspec.Struct, frozen=True):
    """An image a design names by its path, and whether it holds a color."""

    path: str
    color: bool


class Design(msgspec.Struct, frozen=True, kw_only=True, eq=False, dict=True):
    """A material as a document that states every value, so tuning a preset leaves it as it is.

    The library alone reads and changes `text`, which `document` holds as mappings and lists. Images are paths relative to `folder`, or the names
    of `planes` supplied in their place. Relief is measured after the first `formation` steps, and `gathers` tells whether a texel reads the
    surface around it.
    """

    library: MaterialLibrary
    text: str
    document: Mapping[str, object]
    folder: Path
    steps: tuple[Step, ...]
    formation: int
    gathers: bool
    images: tuple[Picture, ...]
    planes: Mapping[str, Plane]
    handle: "ctypes._Pointer[ctypes.Structure]"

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

    @cached_property
    def fields(self) -> Mapping[str, Mapping[str, object]]:
        """Shared fields by their names in the design."""
        return msgspec.convert(self.document.get("fields", {}), dict[str, dict[str, object]])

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
        return {place: self.planes[path] for place, path in _pictured(self.document) if path in self.planes}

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
        files = dict.fromkeys(self.folder / image.path for image in self.images if image.path not in self.planes)
        return combined(self.library.identity, accumulated(map(file_hash, files))).map(lambda library, pictures: content_hash(Design, self.text, library, *pictures))

    # --- [EDITS]

    def edited(self, changes: Mapping[str, object], /) -> Outcome[Self]:
        """Applies document places in order, using the native editor for references, presets and resets.

        For example, `{"formed[0].pointing.joint.depth": 0.002}` sets a depth in meters. A mapping
        changes the members it states, a plane stands for an image, and `None` removes the entry or
        restores its preset value.

        Returns:
            The edited design or a fault at the first refused change.
        """
        native = self.library.native
        texts = {place: (None, {}) if value is None else _encoded(value) for place, value in changes.items()}

        def edit(handle: "Outcome[ctypes._Pointer[ctypes.Structure]]", place: str, /) -> "Outcome[ctypes._Pointer[ctypes.Structure]]":
            return handle.bind(lambda held: native.made("material_design", "design_edit", "design", held, place.encode(), texts[place][0]))

        planes = {**self.planes, **{name: plane for _, named in texts.values() for name, plane in named.items()}}
        return reduce(edit, texts, Ok(self.handle)).map(partial(self._opened, self.library, self.folder, planes))

    def moved(self, place: str, offset: int, /) -> Outcome[Self]:
        """Moves a stage within its list, preserving the relative order of its siblings."""

        def reordered(step: Step, /) -> Outcome[Self]:
            siblings, _, index = step.place.removesuffix("]").rpartition("[")
            stages = msgspec.convert(self.value(siblings), list[object])
            stage = stages.pop(int(index))
            stages.insert(max(int(index) + offset, 0), stage)
            return self.edited({siblings: stages})

        return named({step.place: step for step in self.steps}, place, "design").bind(reordered)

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

        def texture(image: Picture, /) -> Outcome[Texture]:
            path, plane = self.folder / image.path, self.planes.get(image.path)
            if plane is not None:
                return self.library.picture(image.path, lambda: Ok(plane))
            written = catch(Path.stat, exception=OSError)(path).map_error(partial(Fault.of, Reason.UNREADABLE, path))
            return written.bind(lambda file: self.library.picture((path.resolve(), file.st_mtime_ns, file.st_size, image.color), lambda: _pixels(path, color=image.color)))

        def compiled(pictures: tuple[Texture, ...], /) -> Outcome[Program]:
            name = "design" if self.substance is None else self.substance.name
            addresses = (ctypes.c_void_p * len(pictures))(*(picture.address for picture in pictures))
            made = self.library.native.made("material_program", "design_compile", name, self.handle, addresses, len(addresses), None)
            worn = 0 < self.formation < len(self.steps)
            return made.map(lambda handle: Program(library=self.library, name=name, width=self.width, worn=worn, gathers=worn or self.gathers, pictures=pictures, handle=handle))

        return completed(map(texture, self.images)).bind(compiled)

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

            def rebase(value: object, /) -> object:
                match value:
                    case {"kind": "image", "image": str(image)}:
                        return {**value, "image": relocated.get(image) or _between(self.folder / image, path.parent)}
                    case dict():
                        return {key: rebase(held) for key, held in value.items()}
                    case list():
                        return [rebase(held) for held in value]
                    case _:
                        return value

            return self._restated({name: rebase(held) for name, held in self.document.items()}, path.parent)

        return completed(map(saved, self.planes)).bind(rebased).bind(lambda design: atomic_write(path, design.text.encode()))

    # --- [NATIVE]

    def _restated(self, document: Mapping[str, object], folder: Path, /) -> Outcome[Self]:
        return self._read(self.library, msgspec.json.encode(document), folder, self.planes)

    @classmethod
    def _read(cls, library: MaterialLibrary, text: bytes, folder: Path, planes: Mapping[str, Plane] = MappingProxyType({}), /) -> Outcome[Self]:
        return library.native.made("material_design", "design_read", "design", library.handle, text, len(text)).map(partial(cls._opened, library, folder, planes))

    @classmethod
    def _opened(cls, library: MaterialLibrary, folder: Path, planes: Mapping[str, Plane], handle: "ctypes._Pointer[ctypes.Structure]", /) -> Self:
        """Reads what an immutable native design holds, and none of its image files."""
        native, stages = library.native, library.listing.stages
        graph = native.table.design_graph_read(handle).contents
        nodes = graph.nodes[: graph.count]
        text = native.table.design_text_read(handle).decode()
        document = msgspec.json.decode(text, type=dict[str, object])
        images = ctypes.POINTER(native.structure("material_image"))()
        count = native.table.design_images_read(handle, ctypes.byref(images))
        kinds = library.listing.interface.cases["material_field_kind"]
        measured = {kinds["cavity"], kinds["curvature"]}

        def step(index: int, node: ctypes.Structure, /) -> Step:
            place = native.table.design_place_read(handle, index).decode()
            stated = msgspec.convert(_descended(document, place), dict[str, object])
            return Step(place=place, stage=stages[node.stage.decode()], document=stated, before=node.before - 1 if node.before else None, second=node.second - 1 if node.second else None)

        def picture(image: ctypes.Structure, /) -> Picture:
            """A color is what drives one of the first three lanes of a color control. Its fourth lane is data."""
            node = nodes[image.node]
            driven = node.varying[image.varying].offset
            controls = stages[node.stage.decode()].controls
            return Picture(image.path.decode(), any(control.color and 0 <= driven - control.offset < 3 * numpy.dtype(control.scalar).itemsize for control in controls))

        steps = tuple(starmap(step, enumerate(nodes)))
        return cls(
            library=library,
            text=text,
            document=document,
            folder=folder,
            steps=steps,
            formation=graph.formed,
            gathers=any(step.stage.role is Role.WEAR or step.stage.neighbors for step in steps)
            or any(varying.field.kind in measured for node in nodes for varying in node.varying[: node.varying_count]),
            images=tuple(map(picture, images[:count])),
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


def _pictured(held: object, place: str = "", /) -> Iterator[tuple[str, str]]:
    """Walks the images a document names, each with its place."""
    match held:
        case {"kind": "image", "image": str(image)}:
            yield f"{place}.image", image
        case Mapping():
            yield from chain.from_iterable(_pictured(value, f"{place}.{name}" if place else name) for name, value in held.items())
        case list():
            yield from chain.from_iterable(_pictured(value, f"{place}[{index}]") for index, value in enumerate(held))
        case _:
            return


def _encoded(value: object, /) -> tuple[bytes, Mapping[str, Plane]]:
    """Writes a value as a design states it, with a name from its content in place of each plane."""
    planes = dict[str, Plane]()

    def named(held: object, /) -> object:
        match held:
            case numpy.ndarray():
                name = f"{content_hash(Design, arrays=(held,)).hex()}.exr"
                planes[name] = held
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

__all__ = ["Design", "Entry", "Picture", "Step", "Varying"]

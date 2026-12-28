"""Material designs as documents that state every value, with the stages, controls and fields they hold."""

from collections.abc import Iterator, Mapping
import ctypes
from functools import cache, cached_property, reduce
from itertools import chain, starmap
from os.path import relpath
from pathlib import Path
import re
from types import MappingProxyType
from typing import Self

from expression import Error, Ok, Some
from expression.extra.result import catch
import msgspec
import numpy
import OpenImageIO
import PyOpenColorIO

from rasm.rasters.color.processors import space_processor
from rasm.rasters.files.formats import Storage
from rasm.rasters.files.images import ImageFile, read_file
from rasm.records.faults import completed, Fault, Outcome, Reason
from rasm.records.files import atomic_write
from rasm.records.hashes import content_hash
from rasm.textures.materials.library import MaterialLibrary, Texture
from rasm.textures.materials.listing import Control, Plane, Role, Stage, Value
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
        whole = self.stage.standard(self.base)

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

    @cached_property
    def position(self) -> tuple[str, int]:
        """Enclosing chain and index within it, independent of the order of evaluation."""
        chain, _, index = self.place.removesuffix("]").rpartition("[")
        return chain, int(index)

    @property
    def top_level(self) -> bool:
        """Whether this stage belongs to the final surface and can end the relief pass."""
        return "." not in self.place


# --- [DESIGNS]


class Picture(msgspec.Struct, frozen=True):
    """An image a design names by its path, and whether it holds a color."""

    path: str
    color: bool


class Design(msgspec.Struct, frozen=True, kw_only=True, eq=False, dict=True):
    """A material as a document that states every value, so tuning a preset leaves it as it is.

    The library alone reads and changes `text`, which `document` holds as mappings and lists. Images are paths relative to `folder`, or the names
    of `planes` supplied in their place. Relief is measured after the first `formation` steps.
    """

    library: MaterialLibrary
    text: str
    document: Mapping[str, object]
    folder: Path
    steps: tuple[Step, ...]
    formation: int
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
    def substance(self) -> Stage:
        """The last stage that forms a substance."""
        stages = self.stages
        return next((stage for stage in reversed(stages) if stage.role is Role.SUBSTANCE), stages[-1])

    @cached_property
    def pictures(self) -> Mapping[str, Plane]:
        """Supplied planes by the places of the images they stand for."""
        return {place: self.planes[held] for place, held in _places(self.document) if isinstance(held, str) and held in self.planes}

    def value(self, place: str, /) -> object:
        """Reads what the document states at an edit place, including named and indexed members."""
        return _descended(self.document, place)

    def names_before(self, place: str, /) -> tuple[str, ...]:
        """Named results available before a stage or when appending to its chain."""
        stop = next((index for index, step in enumerate(self.steps) if step.place == place), None)
        if stop is None:
            stop = max((index + 1 for index, step in enumerate(self.steps) if step.position[0] == place), default=self.formation)
        return tuple(step.name for step in self.steps[:stop] if step.name is not None)

    # --- [EDITS]

    def edited(self, changes: Mapping[str, object], /) -> Outcome[Self]:
        """Applies document places in order, using the native editor for references, presets and resets.

        For example, `{"formed[0].pointing.joint.depth": 0.002}` sets a depth in meters. A mapping
        changes the members it states, a plane stands for an image, and `None` removes the entry or
        restores its preset value.

        Returns:
            The edited design or a fault at the first refused change.
        """

        def edit(design: Self, place: str, /) -> Outcome[Self]:
            text, planes = (None, {}) if changes[place] is None else _encoded(changes[place])
            return design._made(design.library, design.folder, {**design.planes, **planes}, "design_edit", design.handle, place.encode(), text)

        return reduce(lambda held, place: held.bind(lambda design: edit(design, place)), changes, Ok(self))

    def moved(self, place: str, offset: int, /) -> Outcome[Self]:
        """Moves a stage within its chain, preserving the relative order of its siblings."""
        step = next((step for step in self.steps if step.place == place), None)
        if step is None:
            return Error(Fault.of(Reason.ABSENT, place, member="stage"))
        chain, index = step.position
        siblings = self.value(chain)
        if not isinstance(siblings, list):
            return Error(Fault.of(Reason.ABSENT, place, member="stage chain"))
        others = siblings[:index] + siblings[index + 1 :]
        target = min(max(index + offset, 0), len(others))
        return self.edited({chain: (*others[:target], siblings[index], *others[target:])})

    def measured_after(self, place: str, /) -> Outcome[Self]:
        """Measures relief after a stage on the final surface, retaining nested chains and image bindings."""
        order = tuple(step.place for step in self.steps if step.top_level)
        if place not in order:
            return Error(Fault.of(Reason.OUTSIDE, place, member="a stage on the final surface"))
        boundary = order.index(place) + 1
        stages = tuple(self.value(held) for held in order)
        return self._restated({**self.document, "formed": stages[:boundary], "weathered": stages[boundary:]}, self.folder)

    # --- [USES]

    def program(self) -> Outcome[Program]:
        """Reads the images of the design and compiles it for the device."""

        @cache
        def texture(image: Picture, /) -> Outcome[Texture]:
            plane = self.planes.get(image.path)
            pixels = Ok(plane) if plane is not None else _pixels(self.folder / image.path, color=image.color)
            return pixels.map(self.library.uploaded)

        def compiled(textures: tuple[Texture, ...], /) -> Outcome[Program]:
            addresses = (ctypes.c_void_p * len(textures))(*(texture.address for texture in textures))
            made = self.library.native.made("material_program", "design_compile", self.substance.name, self.handle, addresses, len(addresses), None)
            return made.map(lambda handle: Program(library=self.library, substance=self.substance, worn=0 < self.formation < len(self.steps), handle=handle))

        return completed(map(texture, self.images)).bind(compiled)

    def written(self, path: Path, /) -> Outcome[Path]:
        """Writes the design, rebasing file references and saving supplied image planes beside it."""
        colors = frozenset(image.path for image in self.images if image.color)

        def saved(name: str, /) -> Outcome[tuple[str, str]]:
            pixels = self.planes[name]
            rows, columns = pixels.shape[:2]
            lanes = pixels.size // (rows * columns)
            target = Path(f"{path.stem}.textures", name)
            header = OpenImageIO.ImageSpec(columns, rows, lanes, OpenImageIO.FLOAT)
            image = ImageFile(pixels=pixels.reshape(rows, columns, lanes), colorspace="lin_rec709" if name in colors else PyOpenColorIO.ROLE_DATA, header=header)
            return image.written(path.parent / target, Storage(), {}, _color_config(), straight=True).map(lambda _: (name, target.as_posix()))

        def rebased(files: tuple[tuple[str, str], ...], /) -> Outcome[Self]:
            relocated = dict(files)

            def rebase(value: object, /) -> object:
                match value:
                    case {"kind": "image", "image": str(image)}:
                        return {**value, "image": relocated.get(image) or (image if Path(image).is_absolute() else relpath(self.folder / image, path.parent))}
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
        return cls._made(library, folder, planes, "design_read", library.handle, text, len(text))

    @classmethod
    def _made(cls, library: MaterialLibrary, folder: Path, planes: Mapping[str, Plane], operation: str, /, *arguments: object) -> Outcome[Self]:
        """Opens the immutable design a native call makes, without reading its image files."""
        native, stages = library.native, library.listing.stages

        def opened(handle: "ctypes._Pointer[ctypes.Structure]", /) -> Self:
            graph = native.table.design_graph_read(handle).contents
            nodes = graph.nodes[: graph.count]
            text = native.table.design_text_read(handle).decode()
            document = msgspec.json.decode(text, type=dict[str, object])
            images = ctypes.POINTER(native.structure("material_image"))()
            count = native.table.design_images_read(handle, ctypes.byref(images))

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

            return cls(
                library=library,
                text=text,
                document=document,
                folder=folder,
                steps=tuple(starmap(step, enumerate(nodes))),
                formation=graph.formed,
                images=tuple(picture(images[index]) for index in range(count)),
                planes=MappingProxyType({name: plane for name, plane in planes.items() if name in text}),
                handle=handle,
            )

        return native.made("material_design", operation, "design", *arguments).map(opened)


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


def _places(held: object, place: str = "", /) -> Iterator[tuple[str, object]]:
    """Walks the values of a document with the place of each."""
    match held:
        case Mapping():
            yield from chain.from_iterable(_places(value, f"{place}.{name}" if place else name) for name, value in held.items())
        case list():
            yield from chain.from_iterable(_places(value, f"{place}[{index}]") for index, value in enumerate(held))
        case _:
            yield place, held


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
            case _:
                raise NotImplementedError(type(held))

    return msgspec.json.encode(value, enc_hook=named), planes


# --- [IMAGES]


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

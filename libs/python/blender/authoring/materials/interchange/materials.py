"""Write a live material as an editable MaterialX document, and open one as an editable material."""

from collections.abc import Callable, Mapping
from contextlib import ExitStack
from dataclasses import dataclass, field
from functools import partial
from itertools import count
from pathlib import Path
from shutil import copyfile
from typing import Final, Literal

import bpy
from expression import Error, Ok
from expression.collections import seq
from MaterialX.PyMaterialXCore import createDocument, Document, MATERIAL_TYPE_STRING, Node, PortElement, SURFACE_MATERIAL_NODE_STRING, ValueElement
from MaterialX.PyMaterialXFormat import writeToXmlString
from msgspec import Struct
from msgspec.structs import replace
import numpy
import PyOpenColorIO

from rasm.datablocks.errors import bpy_call
from rasm.datablocks.ids.blocks import build_id
from rasm.datablocks.rna.values import length_scale
from rasm.image_data.color import working_space
from rasm.image_data.images import image_colorspace, image_files, read_image
from rasm.image_data.pixels import read_pixels
from rasm.image_data.settings import ImageSettings
from rasm.materials.baking.cycles import Bake, bake_maps
from rasm.materials.baking.positions import uv_densities
from rasm.materials.interchange.closures import read_closure, shader_writer
from rasm.materials.interchange.trees import float_values, live_tree, LiveTree
from rasm.materials.interchange.values import Frame, InexpressibleError, Receiver, Scene, texture_box, value_reader, value_writer
from rasm.materials.slots import assign_material
from rasm.materials.surfaces.closures import mix_shader
from rasm.materials.surfaces.fields import REFERENCE_WHITE
from rasm.materials.surfaces.inputs import product
from rasm.materials.surfaces.outputs import install_surface
from rasm.nodes.expressions.values import Expr, Input
from rasm.nodes.settings.images import FileImage
from rasm.nodes.trees.editing import emptied, tree_of
from rasm.nodes.trees.layout import arrange_tree
from rasm.rasters.color.processors import REC709_SCENE, space_processor
from rasm.rasters.files.buffers import applied
from rasm.rasters.files.formats import Deflate, Storage
from rasm.rasters.files.images import ImageFile
from rasm.records.faults import combined, completed, converted_value, Fault, Outcome, Reason
from rasm.records.files import atomic_write
from rasm.records.progress import run_steps
from rasm.records.transactions import commit
from rasm.textures.errors import MaterialXError, TextureReason
from rasm.textures.materials.profiles import Delivery
from rasm.textures.materialx.documents import data_library, read_document
from rasm.textures.materialx.networks import Network

# --- [VALUES] ---------------------------------------------------------------------------

THICKNESS: Final = "thickness"
"""Output of a document that holds the thickness EEVEE reads, in meters."""

# --- [TYPES] ----------------------------------------------------------------------------

type Method = Literal["BUMP", "DISPLACEMENT", "BOTH"]


class MaterialPlan(Struct, frozen=True):
    """What a document shows on each output of a Blender material by its name, how that moves the mesh, and what Blender cannot hold of it."""

    terms: Mapping[str, Input]
    method: Method | None
    losses: tuple[Fault, ...]


class ImportedMaterial(Struct, frozen=True):
    """Material read from another program, and what Blender could not hold of it."""

    material: bpy.types.Material
    losses: tuple[Fault, ...] = ()


@dataclass(frozen=True, slots=True, eq=False)
class _Pictures:
    """Images a document names in a folder beside it, each with the function that writes its files, and why any are missing."""

    folder: str
    losses: list[Fault] = field(default_factory=list)
    files: dict[str, Callable[[Path], Outcome[object]]] = field(default_factory=dict)

    def add(self, stem: str, suffix: str, writers: Mapping[str, Callable[[Path], Outcome[object]]], /) -> str:
        """Takes the writer of each tile under a name no other image has, and answers the path the document states."""
        chosen = next(name for index in count() for name in (f"{stem}_{index}" if index else stem,) if not any(held.startswith(f"{name}.") for held in self.files))
        self.files.update({f"{chosen}{f'.{tile}' if tile else ''}{suffix}": write for tile, write in writers.items()})
        return f"{self.folder}/{chosen}{'.<UDIM>' if any(writers) else ''}{suffix}"

    def hold(self, stem: str, image: Outcome[ImageFile], /) -> str | None:
        """Takes pixels as an EXR file and answers its path, or reports why there are none."""
        match image:
            case Ok(held):
                return self.add(bpy.path.clean_name(stem), ".exr", {"": lambda path: held.written(path, Storage(compression=Deflate()), {}, PyOpenColorIO.GetCurrentConfig())})
            case Error(faults):
                self.losses.extend(faults)
                return None

    def save(self, stage: Path, /) -> Outcome[object]:
        """Writes every file into a new folder."""
        stage.mkdir()
        return completed(write(stage / name) for name, write in self.files.items())


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [WRITING]


def write_materialx(
    context: bpy.types.Context,
    material: bpy.types.Material,
    path: Path,
    receiver: bpy.types.Object | None = None,
    /,
    *,
    target: Literal["ALL", "CYCLES", "EEVEE"] = "ALL",
    texels: int = 2048,
    white_luminance: float = REFERENCE_WHITE,
) -> Outcome[Delivery]:
    """Writes a material as MaterialX nodes that stay editable, with its images in a folder beside the document.

    A node MaterialX has no equivalent for is baked on the receiver, an object wearing the material. Without
    one, what it feeds keeps the value typed on its socket. Lengths are stated in meters.

    Args:
        context: Context of the scene that states the length of a unit.
        material: Material to write, its nodes as they stand.
        path: Document to write.
        receiver: Object the material is on, for coordinates, tangents and bakes.
        target: Material output to read, the shared one or that of one engine.
        texels: Width and height of each baked image.
        white_luminance: Light in cd/m² that Blender renders as 1.

    Returns:
        The document and its images, with each choice MaterialX could not hold.
    """
    pictures = _Pictures(f"{path.stem}.textures")
    if (scene := context.scene) is None:
        return Error(Fault.of(Reason.ABSENT, context, member="scene"))
    meters = length_scale(scene)

    def stated(tree: bpy.types.ShaderNodeTree, /) -> Outcome[Document]:
        worn = _worn(context, receiver)
        drawn = next((name for name, held in worn.charts.items() if not held), None)

        def baked(socket: bpy.types.NodeSocket, kind: str, /) -> str | None:
            if receiver is None or drawn is None:
                return None
            stem = f"{socket.node.label or socket.node.name}_{socket.name}" if socket.node is not None else socket.name
            return pictures.hold(stem, _baked(context, material, receiver, texels, drawn, socket, kind))

        frame = Frame(meters_per_unit=meters, white_luminance=white_luminance, receiver=worn, losses=pictures.losses, image=partial(_image, pictures), baked=baked)
        try:
            return Ok(material_document(material.name, live_tree(tree, target), frame, method=material.displacement_method))
        except MaterialXError as cause:
            return Error(Fault.of(Reason.OUTSIDE, material, cause, member="surfaces MaterialX states"))

    def written(document: Document, /) -> Outcome[Delivery]:
        if any(node.getCategory() == "position" for node in document.traverseTree() if isinstance(node, Node)):
            pictures.losses.extend(
                Fault.of(TextureReason.APPROXIMATED, material.name, f"MaterialX counts positions in the unit of the scene that opens it, here {meters:g} m", member="the size of its patterns")
            )
        folder = path.with_name(pictures.folder)
        images = atomic_write(folder, pictures.save) if pictures.files else Ok(folder)
        return images.bind(lambda _: atomic_write(path, writeToXmlString(document).encode())).map(
            lambda held: Delivery((held, *(folder / name for name in pictures.files)), tuple(dict.fromkeys(pictures.losses)))
        )

    return tree_of(material).bind(stated).bind(written)


def material_document(name: str, live: LiveTree, frame: Frame, /, *, method: str) -> Document:
    """Writes the outputs of a material as one document, its volume as a second material of it."""
    document = createDocument()
    document.setDataLibrary(data_library())
    document.setColorSpace("lin_rec709")
    worn = Network(document).placed(SURFACE_MATERIAL_NODE_STRING, name, "material", MATERIAL_TYPE_STRING)
    value, kept = value_writer(document, live, frame)
    shader, terminals = shader_writer(document, live, frame, value, kept), live.terminals
    if "Displacement" in terminals:
        worn.setAttribute("blender_displacement_method", method)
        if method == "BUMP":
            frame.told(name, "its displacement", "MaterialX moves the surface where Blender only shades it")
    for terminal in ("Surface", "Displacement", "Volume"):
        if not isinstance(held := terminals.get(terminal), Expr):
            continue
        try:
            made = shader(terminal, held)
        except InexpressibleError as cause:
            frame.told(name, f"its {terminal.lower()}", str(cause), TextureReason.OMITTED)
        else:
            owner = document.addNode("volumematerial", f"{worn.getName()}_volume", "material") if terminal == "Volume" else worn
            owner.setConnectedNode(f"{terminal.lower()}shader", made)
    if (thickness := terminals.get("Thickness")) is not None and (depth := value(product(thickness, frame.meters_per_unit), "float")) is not None:
        port = document.addOutput(THICKNESS, "float")
        if isinstance(depth, Node):
            port.setConnectedNode(depth)
        else:
            (number,) = float_values(depth)
            port.setValue(number)
    return document


# --- [RECEIVERS]


def _worn(context: bpy.types.Context, wearer: bpy.types.Object | None, /) -> Receiver:
    """Reads the UV maps of an object by name, the drawn one blank, with their density, its bounds and its size."""
    if wearer is None:
        return Receiver()
    held, scale = wearer.evaluated_get(context.evaluated_depsgraph_get()).data, sum(map(abs, float_values(wearer.matrix_world.to_scale()))) / 3.0
    if not isinstance(held, bpy.types.Mesh):
        return Receiver(world_scale=scale)
    charts = {layer.name: "" if layer.active_render is True else layer.name for layer in held.uv_layers}
    densities = {charts[name]: density / scale for name, density in uv_densities(held).items()}
    return Receiver(world_scale=scale, charts=charts, densities=densities, bounds=texture_box(wearer.data if isinstance(wearer.data, bpy.types.Mesh) else held))


# --- [IMAGES]


def _image(pictures: _Pictures, picture: bpy.types.Image, /) -> str | None:
    """Keeps the files behind an image as they are, or its pixels where Blender holds something else."""
    source, tiled = Path(bpy.path.abspath(picture.filepath, library=picture.library)), picture.source == "TILED"
    stem = bpy.path.clean_name(Path(picture.name).stem) or "image"
    tiles = tuple(str(tile.number) for tile in picture.tiles) if tiled else ("",)
    packed = {str(held.tile_number) if tiled else "": bytes(held.packed_file.data) for held in picture.packed_files if held.packed_file is not None}
    files = tuple(file for file in image_files(picture) if file.is_file())
    held = {**(dict(zip(tiles, files, strict=True)) if len(files) == len(tiles) else {}), **packed}
    if held.keys() >= {*tiles} and not picture.is_dirty:
        return pictures.add(stem, source.suffix, {tile: partial(_filed, held[tile]) for tile in tiles})
    if picture.source in {"FILE", "TILED"} and picture.filepath and not (picture.has_data or packed):
        lost = f"{source} is gone" if not files else f"{source} has {len(files)} of its {len(tiles)} tiles"
        pictures.losses.extend(Fault.of(TextureReason.OMITTED, picture.name, f"{lost}. The document names that path", member="its picture"))
        return str(source)
    config = PyOpenColorIO.GetCurrentConfig()
    return pictures.hold(stem, image_colorspace(picture, config).bind(lambda space: read_image(picture, config, working=space.getName())))


def _filed(source: bytes | Path, path: Path, /) -> Outcome[object]:
    return bpy_call(source, copyfile, source, path) if isinstance(source, Path) else bpy_call(path, path.write_bytes, source)


def _baked(context: bpy.types.Context, material: bpy.types.Material, wearer: bpy.types.Object, texels: int, uv_map: str, socket: bpy.types.NodeSocket, kind: str, /) -> Outcome[ImageFile]:
    """Samples a live output over the object, colors in linear Rec.709."""
    width, space = 1 if kind == "float" else 3, REC709_SCENE if kind == "color3" else PyOpenColorIO.ROLE_DATA

    def read(images: dict[str, bpy.types.Image], /) -> Outcome[ImageFile]:
        with ExitStack() as scope:
            scope.callback(bpy.data.batch_remove, ids=tuple(images.values()))
            pixels = read_pixels(images[socket.name]).map(lambda held: numpy.ascontiguousarray(held[::-1, :, :width]))
        plain = pixels if kind != "color3" else combined(space_processor(PyOpenColorIO.GetCurrentConfig(), working_space(), space), pixels).map(applied)
        return plain.map(lambda held: ImageFile(pixels=held, colorspace=space))

    return run_steps(bake_maps(context, wearer, {socket.name: Bake(image=(texels, texels), source={material: socket}, displaced=False)}, uv_map=uv_map)).bind(read)


# --- [READING]


def import_materialx(
    context: bpy.types.Context, path: Path, namespace: str, receiver: bpy.types.Object | None = None, /, *, material_path: str | None = None, white_luminance: float = REFERENCE_WHITE
) -> Outcome[ImportedMaterial]:
    """Opens a MaterialX document as an editable material, and assigns it to an object that takes it.

    Args:
        context: Context of the scene that states the length of a unit.
        path: Document to open.
        namespace: Owner of the nodes this adds.
        receiver: Object whose active slot takes the material and whose UV maps its coordinates may name.
        material_path: Name or path of one material, needed where the document holds several.
        white_luminance: Light in cd/m² that Blender renders as 1.

    Returns:
        The material with each choice Blender could not hold, or a fault naming a surface without any equivalent.
    """
    worn, meters = _worn(context, receiver), length_scale(context.scene)

    def titled(node: Node, /) -> str:
        return node.getAttribute(ValueElement.UI_NAME_ATTRIBUTE) or node.getName()

    def selected(document: Document, /) -> Outcome[tuple[Document, Node]]:
        """Finds the material asked for, beside the document it is in, as a node of MaterialX keeps none alive."""
        materials = tuple(node for node in document.getMaterialNodes() if node.getCategory() == SURFACE_MATERIAL_NODE_STRING) or tuple(document.getMaterialNodes())
        match tuple(node for node in materials if material_path is None or material_path.lstrip("/") in {titled(node), node.getNamePath(), f"MaterialX/Materials/{node.getName()}"}):
            case (node,):
                return Ok((document, node))
            case found:
                return Error(Fault.of(Reason.OUTSIDE, path, tuple(map(titled, found or materials)), member=material_path or "one MaterialX material"))

    def planned(found: tuple[Document, Node], /) -> Outcome[tuple[str, MaterialPlan]]:
        scene = Scene(meters_per_unit=meters, white_luminance=white_luminance, receiver=worn, load=image_file)
        return material_plan(*found, scene).map(lambda plan: (titled(found[1]), plan))

    def installed(named: tuple[str, MaterialPlan], /) -> Outcome[ImportedMaterial]:
        name, plan = named

        def filled(material: bpy.types.Material, /) -> Outcome[ImportedMaterial]:
            made = emptied(material).bind(lambda _: install_material(material, plan, namespace))
            with ExitStack() as scope:
                assigned = made if receiver is None else made.bind(lambda _: assign_material(scope, receiver, material))
                return commit(assigned, scope).map(lambda _: ImportedMaterial(material, plan.losses))

        return build_id(bpy_call(path, bpy.data.materials.new, name), filled)

    return bpy_call(path, read_document, path).bind(selected).bind(planned).bind(installed)


def image_file(path: str, settings: ImageSettings, /) -> FileImage:
    """Declares the image at a path, or of every tile that is there, and says of one that is gone that it may be missing."""
    file = Path(path)
    tiles = file.name.replace("<UDIM>", "1[0-9][0-9][0-9]").replace("<UVTILE>", "u*_v*")
    return FileImage(path=path, settings=replace(settings, missing_ok=not file.is_file() and not any(file.parent.glob(tiles))))


def material_plan(document: Document, material: Node, scene: Scene, /) -> Outcome[MaterialPlan]:
    """Reads what a material of a document shows.

    Returns:
        A plan over the outputs Blender can hold, or the faults of a material without any.
    """
    losses, read = scene.losses, value_reader(document, scene, read_closure)
    filling = document.getNode(f"{material.getName()}_volume")

    def shown(name: str, port: PortElement | None, /) -> Input:
        """Reads what a port of the material shows, nothing where Blender cannot hold it."""
        try:
            return None if port is None else read(port).term
        except MaterialXError as cause:
            scene.told(material.getNamePath(), f"its {name}", str(cause), TextureReason.OMITTED)
            return None

    front, back, height = (shown(name, material.getActiveInput(f"{name}shader")) for name in ("surface", "backsurface", "displacement"))
    facing = Expr.of(bpy.types.ShaderNodeNewGeometry, socket="Backfacing", socket_type=bpy.types.NodeSocketFloat)
    terms = {
        "surface": mix_shader(facing, front, back) if isinstance(front, Expr) and isinstance(back, Expr) else front,
        "displacement": height,
        "volume": shown("volume", (material if filling is None else filling).getActiveInput("volumeshader")),
    }
    if not any(isinstance(term, Expr) for term in terms.values()):
        return Error((losses[0], *losses[1:]) if losses else Fault.of(Reason.ABSENT, material.getNamePath(), member="shader"))
    method = None if height is None else converted_value(Method, material.getNamePath(), material.getAttribute("blender_displacement_method")).default_value("DISPLACEMENT")
    thickness = shown("thickness", document.getOutput(THICKNESS))
    return Ok(MaterialPlan({**terms, "thickness": None if thickness is None else product(thickness, 1.0 / scene.meters_per_unit)}, method, tuple(dict.fromkeys(losses))))


def install_material(material: bpy.types.Material, plan: MaterialPlan, namespace: str, /) -> Outcome[bpy.types.Material]:
    """Writes a plan into a material nothing is connected in, removing every node it added on failure."""

    def install(tree: bpy.types.ShaderNodeTree, /) -> Outcome[bpy.types.Material]:
        before = frozenset(tree.nodes)
        if any(isinstance(link.to_node, bpy.types.ShaderNodeOutputMaterial) for link in tree.links):
            return Error(Fault.of(Reason.OUTSIDE, material, "a connected material output", member="an unbound material output"))
        with ExitStack() as changes:
            changes.callback(lambda: seq.iter(tree.nodes.remove)(tuple(node for node in tree.nodes if node not in before)))
            result = install_surface(material, plan.terms, namespace, method=plan.method, scope=changes)
            return commit(result.bind(lambda held: Ok(held) if before else arrange_tree(tree, namespace).map(lambda _: held)), changes)

    return tree_of(material).bind(install)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["import_materialx", "write_materialx"]

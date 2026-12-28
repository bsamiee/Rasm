"""Write a live material as an editable MaterialX document, and open one as an editable material."""

from collections.abc import Callable, Mapping
from contextlib import ExitStack
from functools import partial
from itertools import count
from pathlib import Path
from shutil import copyfile
from typing import Final, Literal

import bpy
from expression import Error, Ok, Some
from expression.collections import seq
from MaterialX.PyMaterialXCore import createDocument, DISPLACEMENT_SHADER_TYPE_STRING, Document, Node, SURFACE_SHADER_TYPE_STRING, VOLUME_SHADER_TYPE_STRING
from MaterialX.PyMaterialXFormat import writeToXmlString
import msgspec
from msgspec import Struct
import numpy
import PyOpenColorIO

from rasm.datablocks.errors import bpy_call
from rasm.datablocks.ids.blocks import build_id
from rasm.datablocks.rna.values import length_scale
from rasm.image_data.color.management import working_space
from rasm.image_data.images import image_colorspace, read_image
from rasm.image_data.pixels import read_pixels
from rasm.materials.baking.cycles import bake_maps
from rasm.materials.baking.passes import Bake
from rasm.materials.interchange.closures import read_closure, shader_writer
from rasm.materials.interchange.trees import live_tree, LiveTree
from rasm.materials.interchange.values import Frame, InexpressibleError, PortValue, Scene, value_reader, value_writer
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
from rasm.records.faults import completed, converted_value, Fault, Faults, Outcome, Reason
from rasm.records.files import atomic_write
from rasm.records.progress import run_steps
from rasm.records.transactions import commit
from rasm.textures.errors import MaterialXError, TextureReason
from rasm.textures.materials.profiles import Delivery
from rasm.textures.materialx.documents import data_library, read_document

# --- [VALUES] ---------------------------------------------------------------------------

THICKNESS: Final = "thickness"
"""Output of a document that holds the thickness EEVEE reads, in meters."""

# --- [TYPES] ----------------------------------------------------------------------------

type Method = Literal["BUMP", "DISPLACEMENT", "BOTH"]


class MaterialPlan(Struct, frozen=True):
    """What a document shows on each output of a Blender material, with what Blender cannot hold of it."""

    surface: Input = None
    displacement: Input = None
    volume: Input = None
    thickness: Input = None
    method: Method | None = None
    losses: tuple[Fault, ...] = ()


class ImportedMaterial(Struct, frozen=True):
    """Material read from another program, and what Blender could not hold of it."""

    material: bpy.types.Material
    losses: tuple[Fault, ...] = ()


class _Pictures(Struct, frozen=True):
    """Images a document names, each with the function that writes its files.

    Attributes:
        folder: Folder of the images beside the document.
        files: Writer of each file name.
    """

    folder: str
    files: dict[str, Callable[[Path], Outcome[object]]] = msgspec.field(default_factory=dict)

    def add(self, stem: str, suffix: str, writers: Mapping[str, Callable[[Path], Outcome[object]]], /) -> str:
        """Takes the writer of each tile under a name no other image has, and answers the path the document states."""
        chosen = next(name for index in count() for name in (f"{stem}_{index}" if index else stem,) if not any(held.startswith(f"{name}.") for held in self.files))
        self.files.update({f"{chosen}{f'.{tile}' if tile else ''}{suffix}": write for tile, write in writers.items()})
        return f"{self.folder}/{chosen}{'.<UDIM>' if any(writers) else ''}{suffix}"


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
        The document and its images, with each choice MaterialX could not hold, or a fault naming a surface without any equivalent.
    """
    losses: list[Fault] = []
    pictures = _Pictures(f"{path.stem}.textures")
    if (scene := context.scene) is None:
        return Error(Fault.of(Reason.ABSENT, context, member="scene"))
    meters = length_scale(scene.unit_settings)

    def stated(tree: bpy.types.ShaderNodeTree, /) -> Outcome[Document]:
        placed = Frame(meters_per_unit=meters, white_luminance=white_luminance, image=partial(_image, pictures, losses.extend))
        frame = placed if receiver is None else _worn(context, receiver, placed, partial(_baked, context, material, receiver, pictures, losses.extend, texels))
        try:
            return Ok(material_document(material.name, live_tree(tree, target), frame, losses.extend, method=material.displacement_method))
        except MaterialXError as cause:
            return Error(Fault.of(Reason.OUTSIDE, material, cause, member="surfaces MaterialX states"))

    def written(document: Document, /) -> Outcome[Delivery]:
        if any(node.getCategory() == "position" for node in document.traverseTree() if isinstance(node, Node)):
            losses.extend(
                Fault.of(TextureReason.APPROXIMATED, material.name, f"MaterialX counts positions in the unit of the scene that opens it, here {meters:g} m", member="the size of its patterns")
            )
        folder = path.with_name(pictures.folder)
        images = atomic_write(folder, lambda stage: _saved(stage, pictures)) if pictures.files else Ok(folder)
        return images.bind(lambda _: atomic_write(path, writeToXmlString(document).encode())).map(
            lambda held: Delivery((held, *(folder / name for name in pictures.files)), tuple(dict.fromkeys(losses)))
        )

    return tree_of(material).bind(stated).bind(written)


def material_document(name: str, live: LiveTree, frame: Frame, lost: Callable[[Faults], None], /, *, method: str) -> Document:
    """Writes the outputs of a material as one document, its volume as a second material of it. A surface without any equivalent raises `InexpressibleError`."""
    document = createDocument()
    document.setDataLibrary(data_library())
    document.setColorSpace("lin_rec709")
    worn = document.addMaterialNode(document.createValidChildName(name))
    value = value_writer(document, live, frame, lost)
    surface, volume, relief = shader_writer(document, live, frame, lost, value)
    terminals = live.terminals

    def optional(terminal: str, write: Callable[[Expr], Node], owner: Callable[[], Node], port: str, /) -> None:
        """Connects an output the material also stands without."""
        match terminals.get(terminal):
            case Expr() as term:
                try:
                    shader = write(term)
                except InexpressibleError as cause:
                    lost(Fault.of(TextureReason.OMITTED, name, ". ".join(map(str, cause.args)), member=f"its {terminal.lower()}"))
                else:
                    owner().setConnectedNode(port, shader)
            case _:
                pass

    if isinstance(held := terminals.get("Surface"), Expr):
        worn.setConnectedNode(SURFACE_SHADER_TYPE_STRING, surface(held))
    optional("Displacement", relief, lambda: worn, DISPLACEMENT_SHADER_TYPE_STRING)
    optional("Volume", volume, lambda: document.addNode("volumematerial", f"{worn.getName()}_volume", "material"), VOLUME_SHADER_TYPE_STRING)
    if "Displacement" in terminals:
        worn.setAttribute("blender_displacement_method", method)
        if method == "BUMP":
            lost(Fault.of(TextureReason.APPROXIMATED, name, "MaterialX moves the surface where Blender only shades it", member="its displacement"))
    if (thickness := terminals.get("Thickness")) is not None:
        held = value(product(thickness, frame.meters_per_unit), "float")
        port = document.addOutput(THICKNESS, "float")
        if isinstance(held, Node):
            port.setConnectedNode(held)
        else:
            port.setValue(held)
    return document


def _saved(stage: Path, pictures: _Pictures, /) -> Outcome[object]:
    stage.mkdir()
    return completed(write(stage / name) for name, write in pictures.files.items())


# --- [RECEIVERS]


def _worn(context: bpy.types.Context, receiver: bpy.types.Object, frame: Frame, bake: Callable[[str, str, bpy.types.NodeSocket, str], tuple[str, str] | None], /) -> Frame:
    """Reads the UV maps, their density, the bounds and the size of an object."""
    held = receiver.evaluated_get(context.evaluated_depsgraph_get()).data
    scale = float(numpy.mean(numpy.abs(receiver.matrix_world.to_scale())))
    if not isinstance(held, bpy.types.Mesh):
        return msgspec.structs.replace(frame, world_scale=scale)
    drawn = next((layer.name for layer in held.uv_layers if layer.active_render), "")
    names = {layer.name: "" if layer.name == drawn else layer.name for layer in held.uv_layers}
    source = receiver.data if isinstance(receiver.data, bpy.types.Mesh) else held
    size = numpy.asarray(source.texspace_size, dtype=numpy.float64)
    corner = numpy.asarray(source.texspace_location, dtype=numpy.float64) - size
    bounds = (tuple(map(float, corner)), tuple(map(float, 2.0 * size)))
    return msgspec.structs.replace(
        frame,
        world_scale=scale,
        charts=names,
        densities={names[name]: density / scale for name, density in uv_densities(held).items()},
        bounds=bounds,
        baked=partial(bake, drawn, names.get(drawn, "")) if drawn else frame.baked,
    )


def uv_densities(mesh: bpy.types.Mesh, /) -> dict[str, float]:
    """Repeats of each UV map along one unit of the mesh, taken over its whole area."""
    mesh.calc_loop_triangles()
    points, corners = numpy.empty((2, len(mesh.loop_triangles), 3), dtype=numpy.int32)
    mesh.loop_triangles.foreach_get("vertices", points.ravel())
    mesh.loop_triangles.foreach_get("loops", corners.ravel())
    places = numpy.empty((len(mesh.vertices), 3), dtype=numpy.float32)
    mesh.vertices.foreach_get("co", places.ravel())

    def sides(rows: numpy.ndarray, /) -> tuple[numpy.ndarray, numpy.ndarray]:
        return rows[:, 1] - rows[:, 0], rows[:, 2] - rows[:, 0]

    area = float(numpy.linalg.norm(numpy.cross(*sides(places[points])), axis=-1).sum(dtype=numpy.float64))

    def density(layer: bpy.types.MeshUVLoopLayer, /) -> float:
        uv = numpy.empty((len(mesh.loops), 2), dtype=numpy.float32)
        layer.uv.foreach_get("vector", uv.ravel())
        across, up = sides(uv[corners])
        covered = float(numpy.abs(across[:, 0] * up[:, 1] - across[:, 1] * up[:, 0]).sum(dtype=numpy.float64))
        return (covered / area) ** 0.5 if area > 0.0 and covered > 0.0 else 1.0

    return {layer.name: density(layer) for layer in mesh.uv_layers}


# --- [IMAGES]


def _image(pictures: _Pictures, lost: Callable[[Faults], None], picture: bpy.types.Image, /) -> str | None:
    """Keeps the files behind an image as they are, or its pixels where Blender holds something else."""
    source = Path(bpy.path.abspath(picture.filepath, library=picture.library))
    stem = bpy.path.clean_name(Path(picture.name).stem) or "image"
    tiles = tuple(str(tile.number) for tile in picture.tiles) if picture.source == "TILED" else ("",)
    packed = {str(held.tile_number) if picture.source == "TILED" else "": held.packed_file for held in picture.packed_files if held.packed_file is not None}
    files = {tile: Path(str(source).replace("<UDIM>", tile)) for tile in tiles}
    if not picture.is_dirty and packed.keys() >= set(tiles):
        return pictures.add(stem, source.suffix, {tile: partial(_stored, bytes(packed[tile].data)) for tile in tiles})
    if not picture.is_dirty and all(file.is_file() for file in files.values()):
        return pictures.add(stem, source.suffix, {tile: partial(_copied, file) for tile, file in files.items()})
    config = PyOpenColorIO.GetCurrentConfig()
    match image_colorspace(picture, config).bind(lambda space: read_image(picture, config, working=space.getName())):
        case Ok(image):
            return pictures.add(stem, ".exr", {"": lambda path: image.written(path, Storage(compression=Some(Deflate())), {}, config)})
        case Error(faults):
            lost(faults)
            return None


def _copied(source: Path, path: Path, /) -> Outcome[object]:
    return bpy_call(source, copyfile, source, path)


def _stored(data: bytes, path: Path, /) -> Outcome[object]:
    return bpy_call(path, path.write_bytes, data)


def _baked(
    context: bpy.types.Context,
    material: bpy.types.Material,
    receiver: bpy.types.Object,
    pictures: _Pictures,
    lost: Callable[[Faults], None],
    texels: int,
    uv_map: str,
    chart: str,
    socket: bpy.types.NodeSocket,
    kind: str,
    /,
) -> tuple[str, str] | None:
    """Samples a live output over the object, colors in linear Rec.709."""
    config, color, width = PyOpenColorIO.GetCurrentConfig(), kind == "color3", 1 if kind == "float" else 3

    def filed(images: dict[str, bpy.types.Image], /) -> Outcome[tuple[str, str]]:
        with ExitStack() as scope:
            scope.callback(bpy.data.batch_remove, ids=tuple(images.values()))
            pixels = read_pixels(images[socket.name]).map(lambda held: numpy.ascontiguousarray(held[::-1, :, :width]))
        plain = pixels if not color else pixels.bind(lambda held: space_processor(config, working_space(), REC709_SCENE).map(lambda turn: applied(turn, held)))
        image = plain.map(lambda held: ImageFile(pixels=held, colorspace=REC709_SCENE if color else PyOpenColorIO.ROLE_DATA))
        stem = bpy.path.clean_name(f"{socket.node.label or socket.node.name}_{socket.name}") if socket.node is not None else socket.name
        return image.map(lambda held: (pictures.add(stem, ".exr", {"": lambda path: held.written(path, Storage(compression=Some(Deflate())), {}, config)}), chart))

    match run_steps(bake_maps(context, receiver, {socket.name: Bake(image=(texels, texels), source={material: socket}, displaced=False)}, uv_map=uv_map)).bind(filed):
        case Ok(found):
            return found
        case Error(faults):
            lost(faults)
            return None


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
    held = receiver.evaluated_get(context.evaluated_depsgraph_get()).data if receiver is not None else None
    density = uv_densities(held) if isinstance(held, bpy.types.Mesh) else {}
    drawn = next((layer.name for layer in held.uv_layers if layer.active_render), "") if isinstance(held, bpy.types.Mesh) else ""
    meters = length_scale(context.scene.unit_settings) if context.scene is not None else 1.0
    scale = float(numpy.mean(numpy.abs(receiver.matrix_world.to_scale()))) if receiver is not None else 1.0

    def selected(document: Document, /) -> Outcome[Node]:
        materials = tuple(node for node in document.getMaterialNodes() if node.getCategory() == "surfacematerial") or tuple(document.getMaterialNodes())
        match tuple(node for node in materials if material_path is None or material_path.lstrip("/") in {node.getNamePath(), f"MaterialX/Materials/{node.getName()}"}):
            case (node,):
                return Ok(node)
            case found:
                return Error(Fault.of(Reason.OUTSIDE, path, tuple(node.getNamePath() for node in found or materials), member=material_path or "one MaterialX material"))

    def planned(node: Node, /) -> Outcome[tuple[str, MaterialPlan]]:
        scene = partial(
            Scene,
            meters_per_unit=meters,
            charts=frozenset(density),
            density=density.get(drawn, 1.0) / scale,
            white_luminance=white_luminance,
            load=lambda file, settings: FileImage(path=file, settings=settings),
        )
        return material_plan(node.getDocument(), node, scene).map(lambda plan: (node.getName(), plan))

    def installed(named: tuple[str, MaterialPlan], /) -> Outcome[ImportedMaterial]:
        name, plan = named

        def filled(material: bpy.types.Material, /) -> Outcome[ImportedMaterial]:
            made = emptied(material).bind(lambda _: install_material(material, plan, namespace))
            with ExitStack() as scope:
                worn = made if receiver is None else made.bind(lambda _: assign_material(scope, receiver, material))
                return commit(worn, scope).map(lambda _: ImportedMaterial(material, plan.losses))

        return build_id(bpy_call(path, bpy.data.materials.new, name), filled)

    return bpy_call(path, read_document, path).bind(selected).bind(planned).bind(installed)


def material_plan(document: Document, material: Node, scene: Callable[..., Scene], /) -> Outcome[MaterialPlan]:
    """Reads what a material of a document shows, `scene` taking the function that collects its losses.

    Returns:
        A plan over the outputs Blender can hold, or the faults of a material without any.
    """
    losses: list[Fault] = []
    receiving = scene(lost=losses.extend)
    read: Callable[[object], PortValue] = value_reader(receiving, partial(read_closure, receiving))(document)
    filling = document.getNode(f"{material.getName()}_volume")

    def terminal(name: str, owner: Node, /) -> Input:
        port = owner.getActiveInput(name)
        if port is None or not (port.getNodeName() or port.hasNodeGraphString() or port.hasOutputString()):
            return None
        try:
            return read(port).term
        except MaterialXError as cause:
            losses.extend(Fault.of(TextureReason.OMITTED, material.getNamePath(), ". ".join(map(str, cause.args)), member=f"its {name.removesuffix('shader')}"))
            return None

    front, back = (terminal(f"{side}surfaceshader", material) for side in ("", "back"))
    surface = front
    if isinstance(front, Expr) and isinstance(back, Expr):
        facing = Expr.of(bpy.types.ShaderNodeNewGeometry, socket="Backfacing", socket_type=bpy.types.NodeSocketFloat)
        surface = mix_shader(facing, front, back)
    height = terminal("displacementshader", material)
    volume = terminal("volumeshader", material if filling is None else filling)
    if surface is height is volume is None:
        return Error((losses[0], *losses[1:]) if losses else Fault.of(Reason.ABSENT, material.getNamePath(), member="shader"))
    method = (
        converted_value(Literal["BUMP", "DISPLACEMENT", "BOTH"], material.getNamePath(), material.getAttribute("blender_displacement_method")).default_value("DISPLACEMENT")
        if height is not None
        else None
    )
    thickness = product(read(port).term, 1.0 / receiving.meters_per_unit) if (port := document.getOutput(THICKNESS)) is not None else None
    return Ok(MaterialPlan(surface, height, volume, thickness, method, tuple(dict.fromkeys(losses))))


def install_material(material: bpy.types.Material, plan: MaterialPlan, namespace: str, /) -> Outcome[bpy.types.Material]:
    """Writes a plan into a material nothing is connected in, removing every node it added on failure."""

    def install(tree: bpy.types.ShaderNodeTree, /) -> Outcome[bpy.types.Material]:
        before = frozenset(tree.nodes)
        if any(isinstance(link.to_node, bpy.types.ShaderNodeOutputMaterial) for link in tree.links):
            return Error(Fault.of(Reason.OUTSIDE, material, "a connected material output", member="an unbound material output"))
        with ExitStack() as changes:
            changes.callback(lambda: seq.iter(tree.nodes.remove)(tuple(node for node in tree.nodes if node not in before)))
            result = install_surface(material, plan.surface, namespace, displacement=plan.displacement, volume=plan.volume, thickness=plan.thickness, method=plan.method, scope=changes)
            return commit(result.bind(lambda held: Ok(held) if before else arrange_tree(tree, namespace).map(lambda _: held)), changes)

    return tree_of(material).bind(install)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ImportedMaterial", "import_materialx", "write_materialx"]

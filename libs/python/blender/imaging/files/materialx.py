"""Render MaterialX node graph outputs in texture space with Metal."""

from collections.abc import Mapping
from ctypes import memmove, string_at
from importlib import import_module
from pathlib import Path
import sys
from typing import override

from expression import Error, Ok, Some
from expression.collections import seq
from MaterialX.PyMaterialXCore import createDocument, LinearUnitConverter, Matrix44, Output, UnitConverterRegistry, Vector2
from MaterialX.PyMaterialXFormat import FilePath, loadLibraries, readFromXmlFileBase
from MaterialX.PyMaterialXGenMsl import MslShaderGenerator
from MaterialX.PyMaterialXGenShader import DefaultColorManagementSystem, GenContext, PIXEL_STAGE, UnitSystem
from MaterialX.PyMaterialXRender import BaseType, Image, ImageLoader
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.records.faults import Fault, Outcome, Reason

from .formats import Format, Storage
from .images import ImageFile, read_file
from .multilayer import Multilayer, Pass

if sys.platform == "darwin":
    from MaterialX.PyMaterialXRenderMsl import MslRenderer


class _Textures(ImageLoader):
    def __init__(self) -> None:
        super().__init__()
        self.raw = PyOpenColorIO.Config.CreateRaw()

    @override
    def supportedExtensions(self) -> set[str]:
        return {suffix for reader in Format.readable() for suffix in reader.extensions}

    @override
    def loadImage(self, arg0: FilePath) -> Image:
        match read_file(Path(arg0.asString()), self.raw, colorspace=Some(PyOpenColorIO.ROLE_DEFAULT), subimage=None).bind(ImageFile.display_pixels):
            case Ok(plane):
                height, width, channels = plane.shape
                if channels > 4:
                    raise ValueError(arg0.asString())
                image = Image.create(width, height, channels, BaseType.FLOAT)
                image.createResourceBuffer()
                data = numpy.ascontiguousarray(plane)
                memmove(image.getResourceBuffer(), data.ctypes.data, data.nbytes)
                return image
            case Error(error):
                raise OSError(error)


def baked(
    document: Path,
    destination: Path,
    outputs: Mapping[Pass, str],
    /,
    *,
    size: tuple[int, int],
    origin: tuple[float, float] = (0.0, 0.0),
    extent: tuple[float, float] = (1.0, 1.0),
    search: tuple[Path, ...] = (),
    tile: int | None = None,
    distance_unit: str = "meter",
    color_space: str | None = None,
    storage: Storage | None = None,
) -> Outcome[Path]:
    """Renders named MaterialX outputs into separate parts of a single OpenEXR.

    Map each pass to its source output path within the document. The channel
    order of the pass names the scalar or vector components in order. Numeric
    packs retain signed values and independent fourth channels. UV origin and
    extent set the sample domain. The optional tile selects one UDIM input.
    Bind single-image textures with their native component order. Use the
    standalone Metal extra. Layer selection, cubic image reconstruction and
    cross-tile filtering belong in the image or scene pipeline.

    Returns:
        The published file or the failing source, shader or image operation.
    """
    if sys.platform != "darwin":
        return Error(Fault.of(Reason.OUTSIDE, sys.platform, member="Metal"))
    try:
        defaults = import_module("MaterialX.main")
        paths = defaults.getDefaultDataSearchPath()
        seq.iter(lambda folder: paths.prepend(FilePath(str(folder))))(reversed((document.resolve().parent, *search)))
        library = createDocument()
        loadLibraries(tuple(map(FilePath, defaults.getDefaultDataLibraryFolders())), paths, library)
        source = createDocument()
        readFromXmlFileBase(source, FilePath(str(document.resolve())), paths)
        source.setDataLibrary(library)

        generator = MslShaderGenerator.create()
        context = GenContext(generator)
        context.registerSourceCodeSearchPath(paths)
        generator.registerTypeDefs(source)
        conversion = DefaultColorManagementSystem.create(generator.getTarget())
        conversion.loadLibrary(source)
        generator.setColorManagementSystem(conversion)
        registry = UnitConverterRegistry.create()
        units = UnitSystem.create(generator.getTarget())
        for definition in library.getUnitTypeDefs():
            registry.addUnitConverter(definition, LinearUnitConverter.create(definition))
        units.loadLibrary(library)
        units.setUnitConverterRegistry(registry)
        generator.setUnitSystem(units)
        options = context.getOptions()
        options.fileTextureVerticalFlip = True
        options.hwSrgbEncodeOutput = False
        options.hwTransparency = False
        options.targetDistanceUnit = distance_unit
        options.targetColorSpaceOverride = color_space or options.targetColorSpaceOverride

        renderer = MslRenderer.create(*size, BaseType.FLOAT)
        renderer.initialize()
        camera = renderer.getCamera()
        camera.setWorldMatrix(Matrix44.IDENTITY)
        camera.setViewMatrix(Matrix44.IDENTITY)
        camera.setProjectionMatrix(Matrix44.IDENTITY)
        loader = _Textures()
        textures = renderer.createImageHandler(loader)
        resolver = source.createStringResolver()
        if tile is not None:
            resolver.setUdimString(str(tile))
            textures.setFilenameResolver(resolver)
        textures.setSearchPath(paths)
        renderer.setImageHandler(textures)
        target = Image.create(*size, 4, BaseType.FLOAT)
        target.createResourceBuffer()
        start = Vector2(*origin)
        end = start + Vector2(*extent)

        def sampled(item: Pass) -> Outcome[NDArray[numpy.float32]]:
            output = source.getDescendant(outputs[item])
            if not isinstance(output, Output):
                return Error(Fault.of(Reason.ABSENT, document, member=outputs[item]))
            channels = len(item.channels)
            kind = context.getTypeDesc(output.getType())
            if not (1 <= channels <= 4 and kind.getSize() == channels and kind.getBaseType() == context.getTypeDesc("float").getBaseType()):
                return Error(Fault.of(Reason.OUTSIDE, item, output.getType(), member=outputs[item]))
            program = generator.generate(output.getName(), output, context)
            uniforms = program.getStage(PIXEL_STAGE).getUniformBlocks()
            missing = next(
                (
                    path
                    for block in uniforms.values()
                    for index in range(block.size())
                    if (port := block[index]).getType().getName() == "filename"
                    if (path := port.getValueString())
                    and (not paths.find(FilePath(resolver.resolve(path, port.getType().getName()))).exists() or textures.acquireImage(FilePath(path)).getBaseType() != BaseType.FLOAT)
                ),
                None,
            )
            if missing is not None:
                return Error(Fault.of(Reason.UNREADABLE, missing, member=outputs[item]))
            renderer.createProgram(program)
            renderer.renderTextureSpace(start, end)
            image = renderer.captureImage(target)
            address = image.getResourceBuffer()
            if not address or image.getBaseType() != BaseType.FLOAT:
                return Error(Fault.of(Reason.FAILED, outputs[item], member="float texture capture"))
            shape = (image.getHeight(), image.getWidth(), image.getChannelCount())
            data = string_at(address, shape[0] * shape[1] * shape[2] * image.getBaseStride())
            return Ok(numpy.frombuffer(data, dtype=numpy.float32).reshape(shape)[..., :channels])

        return Multilayer.written(destination, tuple((item,) for item in outputs), storage or Storage(), size, {}, sampled)
    except (ImportError, OSError, RuntimeError, TypeError, ValueError) as error:
        return Error(Fault.of(Reason.FAILED, document, error.with_traceback(None)))


__all__ = ["baked"]

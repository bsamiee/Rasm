using System.IO.Hashing;
using System.Numerics;
using System.Runtime.Versioning;
using CommunityToolkit.HighPerformance;
using Metal;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Materials;
using Rasm.Materials.Designs;
using Rasm.Materials.Interchange;
using Rasm.Materials.Maps;
using Rasm.Materials.Metal;
using Rasm.Metal;
using Rasm.Metal.Textures;
using Rasm.RhinoCommon.Documents;
using Rasm.Storage.Digests;
using Rhino;

namespace Rasm.RhinoCommon.Render.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class MaterialForming(TimeProvider clock) : IDesignForming {
    private const long HeldTexels = 1L << 24;
    private static readonly MaterialExr s_kept = new() { Compression = ExrCompression.Uncompressed };

    // --- [MAPS]

    private static IO<(MetalMaterials Library, UInt128 Design)> Stated(MaterialDesign design)
        => from library in MetalMaterials.For(design)
           from assets in design.AssetDigest
           select (library, new XxHash128().Id(typeof(MetalMaterials).Assembly.ManifestModule.ModuleVersionId).Integer(library.ShaderDigest).Text(design.To()).Integer(assets).GetCurrentHashAsUInt128());

    public IO<FinishMaps> Maps(MaterialFinish finish)
        => Stated(finish.Design).Map(stated => {
            UInt128 identity = ContentKeys.Of(nameof(Repeat), hash => hash.Integer(stated.Design).Number(finish.Formed.Meters.ToDouble()));
            return new FinishMaps(identity, (extent, properties) => (
                from program in use(stated.Library.Compile(finish.Design))
                from raster in use(program.Raster(Repeat(finish, extent)))
                from maps in (long)extent.Width * extent.Height > HeldTexels
                    ? MaterialBake.Reused(ContentKeys.Of(nameof(FinishMaps), hash => hash.Integer(identity).Integer(extent.Width).Integer(extent.Height)
                        .Rows(properties, static (rows, property) => rows.Integer((int)property))), stream => raster.Archive(stream, properties, s_kept))
                    : raster.Maps(properties)
                select maps).Bracket());
        });

    [SupportedOSPlatform("macos")]
    public IO<FinishMaps> Maps(MaterialFinish finish, LaidObject surface)
        => Stated(finish.Design).Map(stated => new FinishMaps(
            ContentKeys.Of(nameof(LaidObject), hash => hash.Integer(stated.Design).Integer(surface.Digest)),
            (extent, properties) => (from device in IO.lift(stated.Library.Device.ToFin(Fault.Of(RhinoReason.Unavailable, nameof(MetalMaterials.Device))))
                                     from renderer in use(MetalRenderer.For(device))
                                     from program in use(stated.Library.Compile(finish.Design))
                                     from maps in surface.Formed(extent, chart => MaterialBake.Reused(
                                         ContentKeys.Of(nameof(LaidChart), hash => hash.Integer(stated.Design).Integer(chart.Identity).Rows(properties, static (rows, property) => rows.Integer((int)property))),
                                         stream => Formed(renderer.Textures, program, surface, extent, chart, properties, stream)))
                                     select maps).Bracket()));

    [SupportedOSPlatform("macos")]
    private static IO<Unit> Formed(TexturePool textures, MaterialProgram program, LaidObject surface, PixelExtent extent, LaidChart chart, Seq<material_property> properties, Stream stream)
        => (from rows in chart.Rows
            from points in Filled(textures, chart.Extent, MTLPixelFormat.RGBA32Float, rows.Points)
            from shape in Filled(textures, chart.Extent, MTLPixelFormat.RGBA32Float, rows.Shape)
            from supply in Filled(textures, chart.Extent, MTLPixelFormat.RG32Float, rows.Supply)
            from raster in use(program.Raster(new MaterialDomain.Object(new MaterialAtlas(points.Texture, surface.Texel(extent))) {
                Instance = MaterialInstance.Of(surface.Units.On(new LayoutWall())) with { Strokes = chart.Strokes },
                Surroundings = new() { Mesh = Some(shape.Texture), Supply = Some(supply.Texture) },
            }))
            from written in raster.Archive(stream, properties, s_kept)
            select written).Bracket();

    private static IO<TextureLease> Filled<T>(TexturePool textures, PixelExtent extent, MTLPixelFormat format, ReadOnlyMemory<T> rows) where T : unmanaged
        => use(IO.lift(() => textures.Leased(new TextureShape(extent, format, MTLTextureUsage.ShaderRead), rows.Span.AsSpan2D(extent.Height, extent.Width))));

    public IO<Unit> Write(MaterialFinish finish, int texels, Stream stream)
        => (from library in MetalMaterials.For(finish.Design)
            from extent in IO.lift(PixelExtent.Validated(texels, texels))
            from program in use(library.Compile(finish.Design))
            from raster in use(program.Raster(Repeat(finish, extent)))
            from written in raster.Archive(stream, placement: Some<MapPlacement>(new MapPlacement.Tile(Some(finish.Width))))
            select written).Bracket();

    internal static MaterialDomain.Tile Repeat(MaterialFinish finish, PixelExtent extent) => new(extent) { Width = Some(finish.Formed) };

    // --- [PREVIEW]

    public IO<ISurfacePainter> Painter(RhinoDoc document) => MaterialPainter.Open(document, clock);

    // --- [PICTURES]

    public IO<Option<PixelFrame>> Picture(MaterialDesign design, DesignPicture asked)
        => (from library in MetalMaterials.For(design)
            from scene in IO.lift(() => Scene(design, asked))
            from drawn in asked.Subject.Match(
                Some: subject => library.Scenes.Follow(subject, scene, asked.Extent),
                None: () => library.Scenes.Draw(scene, asked.Extent).Map(static frame => Some(frame)))
            from picture in drawn.Traverse(frame => use(() => frame).Bind(static held => held.Pixels)).As()
            select picture).Bracket();

    private static Fin<MaterialScene> Scene(MaterialDesign design, DesignPicture asked) {
        MaterialScene scene = MaterialScene.Swatch(design, asked.Width, asked.Extent, asked.Margin) with {
            Sampling = asked.Samples.Map(static samples => new SceneSampling { Samples = samples }).IfNone(static () => new SceneSampling()),
        };
        return asked.Orthographic
            ? ViewWindow.Centered((float)asked.Width.Meters.ToDouble(), asked.Extent).Map(window => scene with {
                Cameras = [new SceneCamera.Placed(new Camera(Matrix4x4.CreateTranslation(Vector3.UnitZ), new Projection.Orthographic(asked.Extent, window), None))],
            })
            : scene;
    }
}

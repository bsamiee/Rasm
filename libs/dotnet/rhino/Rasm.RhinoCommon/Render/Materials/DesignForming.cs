using System.ComponentModel;
using System.Numerics;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Materials;
using Rasm.Materials.Designs;
using Rasm.Materials.Forming;
using Rasm.Materials.Interchange;
using Rasm.Materials.Maps;
using Rasm.Storage.Digests;
using Rhino;

namespace Rasm.RhinoCommon.Render.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Maps to be formed, read at any size. The identity holds the design, its pictures, its width and what a wall is laid and measured from, and neither a machine nor a version")]
public sealed record FinishMaps(UInt128 Identity, Func<PixelExtent, Seq<material_property>, IO<MaterialMaps>> Read) {
    [Description("Identities under which the same maps were formed before, as an edit around a wall that moved no measured value")]
    public Seq<UInt128> Earlier { get; init; }
}

[Description("A flat sample of a design seen straight on, which fills the picture at a real width")]
public sealed record DesignPicture(UnitsNet.Length Width, PixelExtent Extent) {
    [Description("Without perspective, as for a scale drawing")]
    public bool Orthographic { get; init; }

    [Description("Share of the picture the surface goes on past each edge, so light and shadow there are those of a larger wall")]
    public float Margin { get; init; }

    [Description("Rays through each pixel. Omit for the usual count of a picture on screen. A print shows grain that a screen hides")]
    public Option<uint> Samples { get; init; }

    [Description("One picture on screen. A newer call for the same subject ends this one, which then answers none")]
    public Option<object> Subject { get; init; }
}

[Description("Forms designs on this machine: the maps of a repeat and of one object, and pictures. It forms on the processor, as every system can. One that forms on a graphics processor derives from it")]
public class DesignForming {
    private const long HeldTexels = 1L << 24;

    [Description("The library that forms this design here")]
    public virtual IO<MaterialLibrary> Library(MaterialDesign design) => MaterialLibrary.For(design);

    [Description("A library with stages, presets and chains of a caller's own, from the files that hold them")]
    public virtual IO<MaterialLibrary> Open(Seq<string> shaderLibraries) => MaterialLibrary.Open(shaderLibraries);

    [Description("Opens what a preview hands surfaces to, which draws a design at the pixels each view shows. None without a graphics processor, and a preview then shows formed maps")]
    public virtual Option<Func<RhinoDoc, IO<ISurfacePainter>>> Painter => None;

    // --- [PICTURES]

    [Description("Linear light with coverage in alpha. The processor forms a texel for each pixel and shows the color of the surface as its relief turns it to and from the lamps, without shadows, shine or perspective")]
    public virtual IO<Option<PixelFrame>> Picture(MaterialDesign design, DesignPicture asked)
        => (from library in Library(design)
            from program in use(library.Compile(design))
            from maps in program.Bake(new MaterialDomain.Tile(asked.Extent) { Width = Some(asked.Width), Edges = (WrapMode.Clamp, WrapMode.Clamp) }, [material_property.color, material_property.coat_slope])
            from lit in IO.lift(() => Lit(maps))
            select Some(lit)).Bracket();

    private static Fin<PixelFrame> Lit(MaterialMaps maps) {
        StudioRig rig = StudioRig.Default;
        Vector3 sky = rig.Sky.Light;
        (Vector3 Toward, Vector3 Light)[] lamps = [.. rig.Lamps.Map(static lamp => (lamp.Toward, lamp.Light))];
        Vector3 facing = Falling(Vector3.UnitZ);
        return maps.Evaluate(new PixelContent.Colors(AlphaConvention.Straight, ColorEncoding.LinearSrgb), material_property.color, [material_property.coat_slope],
            (texel, color) => new Vector4(color.AsVector3() * Falling(Vector3.Normalize(new Vector3(-texel.coat_slope.X, texel.coat_slope.Y, 1f))) / facing, color.W));

        Vector3 Falling(Vector3 normal) => lamps.Aggregate(sky, (held, lamp) => held + (float.Max(0f, Vector3.Dot(normal, lamp.Toward)) * lamp.Light));
    }

    // --- [REPEATS]

    private static Fin<MaterialCache> Files => MaterialBake.Store().Map(static folder => new MaterialCache(folder) { Share = Some(1d / 8d) });

    [Description("One repeat of a finish, as every picture of it is formed")]
    public static MaterialDomain.Tile Repeat(MaterialFinish finish, PixelExtent extent) => new(extent) { Width = Some(finish.Formed) };

    public IO<FinishMaps> Maps(MaterialFinish finish)
        => finish.Design.Identity.Map(design => new FinishMaps(
            ContentKeys.Of(nameof(Repeat), hash => hash.Integer(design).Number(finish.Formed.Meters.ToDouble())),
            (extent, properties) => from library in Library(finish.Design)
                                    from maps in (long)extent.Width * extent.Height > HeldTexels
                                        ? IO.lift(static () => Files).Bind(files => files.Maps(library, finish.Design, Repeat(finish, extent), properties))
                                        : use(library.Compile(finish.Design)).Bind(program => program.Bake(Repeat(finish, extent), properties)).Bracket()
                                    select maps));

    public IO<Unit> Write(MaterialFinish finish, int texels, Stream stream)
        => (from library in Library(finish.Design)
            from extent in IO.lift(PixelExtent.Validated(texels, texels))
            from program in use(library.Compile(finish.Design))
            from raster in use(program.Raster(Repeat(finish, extent)))
            from written in raster.Archive(stream, placement: Some<MapPlacement>(new MapPlacement.Tile(Some(finish.Width))))
            select written).Bracket();

    // --- [OBJECTS]

    [Description("Maps of a finish on one object, with what stands around it, at the sizes its Extent gives. Each piece that did not change is read back from this machine")]
    public IO<FinishMaps> Maps(LaidObject surface) {
        return surface.Finish.Design.Identity.Map(design => new FinishMaps(On(design, surface.Digest), (extent, properties) => (
            from library in Library(surface.Finish.Design)
            from files in IO.lift(static () => Files)
            from program in use(library.Compile(surface.Finish.Design))
            from maps in surface.Formed(extent, part => files.Maps(
                ContentKeys.Of(nameof(LaidDomain), hash => hash.Integer(design).Integer(library.Digest).Integer(part.Identity).Rows(properties, static (rows, property) => rows.Integer((int)property))),
                stream => Formed(library, program, surface.Texel(extent), part, properties, files.Format, stream)))
            select maps).Bracket()) { Earlier = surface.Earlier.Map(digest => On(design, digest)).Strict() });

        static UInt128 On(UInt128 design, UInt128 laid) => ContentKeys.Of(nameof(LaidObject), hash => hash.Integer(design).Integer(laid));
    }

    private static IO<Unit> Formed(MaterialLibrary library, MaterialProgram program, UnitsNet.Length pitch, LaidDomain part, Seq<material_property> properties, MaterialExr format, Stream stream)
        => (from extent in IO.lift(PixelExtent.Validated(part.Area.Width, part.Area.Height))
            from points in use(library.Texture(extent))
            from charts in use(library.Texture(extent, lanes: 1, texture_scalar.uint32))
            from onward in part.Write(points.Texels<Vector4>, charts.Texels<uint>)
            from known in part.Known.MapM(plane => use(library.Texture(plane.Values)).Map(texture => new MaterialSupply(texture, plane)))
            from raster in use(program.Raster(new MaterialDomain.Object(new MaterialAtlas(points, pitch) { Charts = Some(charts), Continuations = onward }) {
                Instance = part.Instance, Surroundings = new() { Supplies = known, Outline = part.Outline },
            }))
            from written in raster.Archive(stream, properties, format, window: part.Window with { X = part.Window.X - part.Area.X, Y = part.Window.Y - part.Area.Y })
            select written).Bracket();
}

using System.ComponentModel;
using System.IO.Hashing;
using System.Numerics;
using System.Runtime.Versioning;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Materials;
using Rasm.Materials.Designs;
using Rasm.Materials.Forming;
using Rasm.Materials.Interchange;
using Rasm.Materials.Maps;
using Rasm.Storage.Digests;

namespace Rasm.RhinoCommon.Render.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Forms the maps of a finish by the library a design is given: that of the processor, which every system has, or that of a GPU")]
public sealed class DesignMaps(Func<MaterialDesign, IO<MaterialLibrary>> library) {
    private const long HeldTexels = 1L << 24;
    private static readonly MaterialExr s_kept = new() { Compression = ExrCompression.Uncompressed };

    private IO<(MaterialLibrary Library, UInt128 Design)> Stated(MaterialDesign design)
        => from held in library(design)
           from assets in design.AssetDigest
           select (held, new XxHash128().Integer(held.Digest).Text(design.To()).Integer(assets).GetCurrentHashAsUInt128());

    public static MaterialDomain.Tile Repeat(MaterialFinish finish, PixelExtent extent) => new(extent) { Width = Some(finish.Formed) };

    // --- [REPEATS]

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

    public IO<Unit> Write(MaterialFinish finish, int texels, Stream stream)
        => (from held in library(finish.Design)
            from extent in IO.lift(PixelExtent.Validated(texels, texels))
            from program in use(held.Compile(finish.Design))
            from raster in use(program.Raster(Repeat(finish, extent)))
            from written in raster.Archive(stream, placement: Some<MapPlacement>(new MapPlacement.Tile(Some(finish.Width))))
            select written).Bracket();

    // --- [OBJECTS]

    [SupportedOSPlatform("macos")]
    public IO<FinishMaps> Maps(LaidObject surface)
        => Stated(surface.Finish.Design).Map(stated => new FinishMaps(
            ContentKeys.Of(nameof(LaidObject), hash => hash.Integer(stated.Design).Integer(surface.Digest)),
            (extent, properties) => (from program in use(stated.Library.Compile(surface.Finish.Design))
                                     from maps in surface.Formed(extent, part => MaterialBake.Reused(
                                         ContentKeys.Of(nameof(LaidDomain), hash => hash.Integer(stated.Design).Integer(part.Identity)
                                             .Rows(properties, static (rows, property) => rows.Integer((int)property))),
                                         stream => Formed(stated.Library, program, surface.Texel(extent), part, properties, stream)))
                                     select maps).Bracket()));

    [SupportedOSPlatform("macos")]
    private static IO<Unit> Formed(MaterialLibrary library, MaterialProgram program, UnitsNet.Length pitch, LaidDomain part, Seq<material_property> properties, Stream stream)
        => (from extent in IO.lift(PixelExtent.Validated(part.Area.Width, part.Area.Height))
            from points in use(library.Texture(extent))
            from charts in use(library.Texture(extent, lanes: 1, texture_scalar.uint32))
            from onward in part.Write(points.Texels<Vector4>, charts.Texels<uint>)
            from known in part.Known.MapM(plane => use(library.Texture(plane.Values)).Map(texture => (Plane: plane, Texture: texture)))
            from raster in use(program.Raster(new MaterialDomain.Object(new MaterialAtlas(points, pitch) { Charts = Some(charts), Continuations = onward }) {
                Instance = part.Instance,
                Surroundings = new() {
                    Supplies = known.Map(static row => new MaterialSupply(row.Texture, row.Plane.Property) {
                        Radius = Some(UnitsNet.Length.FromMeters(row.Plane.Radius)), Basis = material_supply_basis.@object,
                    }).Strict(),
                    Outline = part.Outline,
                },
            }))
            from written in raster.Archive(stream, properties, s_kept, window: part.Window with { X = part.Window.X - part.Area.X, Y = part.Window.Y - part.Area.Y })
            select written).Bracket();
}

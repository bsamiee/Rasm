using System.Drawing;
using System.Globalization;
using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.InteropServices;
using System.Runtime.Intrinsics;
using System.Text.Json;
using System.Text.Json.Serialization;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Materials;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Materials;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.PlugIns;
using Rasm.Storage.Digests;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Render.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
public sealed partial class MaterialDetail {
    public static readonly MaterialDetail Moving = new(texels: 512, kept: 8);
    public static readonly MaterialDetail Resting = new(texels: 2_048, kept: 256);

    public int Texels { get; }
    internal int Kept { get; }
}

public sealed record MaterialSlot(TextureType Role, ImmutableArray<float> Level, bool Varies);

public sealed record MaterialBake(ImmutableArray<MaterialSlot> Slots, double Width, double Relief) {
    private const string Manifest = "slots.json";
    private const double BumpDepth = 0.2d;

    private static readonly Seq<TextureType> s_roles = [
        TextureType.PBR_BaseColor, TextureType.PBR_Metallic, TextureType.PBR_Roughness, TextureType.PBR_Specular,
        TextureType.PBR_Anisotropic, TextureType.PBR_Anisotropic_Rotation, TextureType.PBR_Sheen,
        TextureType.PBR_Clearcoat, TextureType.PBR_ClearcoatRoughness, TextureType.PBR_ClearcoatBump,
        TextureType.PBR_Subsurface, TextureType.PBR_SubsurfaceScattering, TextureType.PBR_Emission,
        TextureType.PBR_Alpha, TextureType.Opacity, TextureType.PBR_OpacityIor, TextureType.PBR_OpacityRoughness, TextureType.Bump,
    ];

    private static readonly FrozenDictionary<MaterialDetail, ICache<string, Task<Fin<MaterialBake>>>> s_bakes = MaterialDetail.Items.ToFrozenDictionary(static detail => detail, Cache);

    [JsonIgnore] public string Folder { get; init; } = "";

    // --- [BAKES]

    public static UnitsNet.Length Span(MaterialDesign design)
        => UnitsNet.Length.FromMeters(Quantities.Exact(design.Steps.Map(static step => step.Stage.Width).Fold(0f, float.Max) switch { > 0f and var width => width, _ => 1d }));

    public static IO<MaterialBake> Of(MaterialDesign design, MaterialDetail detail)
        => IO.lift(() => StartAsync(design, detail)).Bind(static baking => Session.Waited(token => baking.WaitAsync(token))).Bind(static baked => IO.lift(baked));

    internal static Task<Fin<MaterialBake>> StartAsync(MaterialDesign design, MaterialDetail detail)
        => s_bakes[detail].GetOrAdd(design.To(), static (_, held) => Session.StartAsync(Kept(held.design, held.detail)), (design, detail));

    internal static Option<MaterialBake> Finished(MaterialDesign design, MaterialDetail detail)
        => s_bakes[detail].TryGet(design.To(), out Task<Fin<MaterialBake>>? baking) && baking is { IsCompletedSuccessfully: true, Result: var baked } ? baked.ToOption() : None;

    private static ICache<string, Task<Fin<MaterialBake>>> Cache(MaterialDetail detail) {
        ICache<string, Task<Fin<MaterialBake>>> cache = new ConcurrentLruBuilder<string, Task<Fin<MaterialBake>>>().WithCapacity(detail.Kept).WithAtomicGetOrAdd().Build();
        _ = Optional(cache.Events.Value).Iter(static events => events.ItemRemoved += static (_, removed) =>
            ignore(removed.Value?.ContinueWith(static ended => ended.Result.Iter(static bake => ignore(Session.Run(bake.Unshadowed))), CancellationToken.None, TaskContinuationOptions.OnlyOnRanToCompletion, TaskScheduler.Default)));
        return cache;
    }

    private static IO<MaterialBake> Kept(MaterialDesign design, MaterialDetail detail)
        => from root in IO.lift(HostLifecycle.SettingsDirectory)
           let folder = Path.Join(root.To(), nameof(MetalMaterial), ContentKeys.Of(nameof(MaterialBake), stream =>
               stream.Text(design.To()).Text(MaterialListing.Current.Digest)).ToString("x32", CultureInfo.InvariantCulture))
           from held in IO.lift(() => Path.Join(folder, Manifest) is var manifest && File.Exists(manifest)
               ? Optional(JsonSerializer.Deserialize<MaterialBake>(File.ReadAllBytes(manifest))) : None)
           from bake in held.Map(IO.pure).IfNone(() => Formed(design, detail, folder))
           select bake with { Folder = folder };

    private static IO<MaterialBake> Formed(MaterialDesign design, MaterialDetail detail, string folder)
        => from library in MaterialLibrary.Default
           let span = Span(design)
           from maps in library.Baked(design, Some(span), detail.Texels)
           let relief = Relieved(maps)
           from slots in s_roles.MapM(role => Slotted(maps, role, relief, Path.Join(folder, Named(role)), detail))
           let bake = new MaterialBake([.. slots], span.Meters.ToDouble(), relief.Meters.ToDouble()) { Folder = folder }
           from stored in when(detail == MaterialDetail.Resting,
               IO.lift(FilePath.From(Path.Join(folder, Manifest)))
                   .Bind(file => FilePublication.Write(file, stream => IO.lift(() => JsonSerializer.Serialize(stream, bake)), durability: Durability.Atomic))
               >> bake.Unshadowed).As()
           select bake;

    private static IO<MaterialSlot> Slotted(MaterialMaps maps, TextureType role, UnitsNet.Length relief, string path, MaterialDetail detail)
        => from pixels in IO.lift(() => MaterialTexture.Evaluated(maps, role, relief, whiteLuminance: Brightest(maps)))
           let slot = new MaterialSlot(role, Mean(pixels), Varied(pixels))
           from published in when(slot.Varies, detail.Switch(
               (pixels, path),
               moving: static held => (
                   from stream in use(static () => new MemoryStream())
                   from written in new ImageFile.Raster(held.pixels, Alpha: false, new RasterCodec.Png(Wide: false)).Write(FileMetadata.Empty, stream)
                   from bitmap in use(() => new Bitmap(stream))
                   from shadowed in Calls.Accepted(() => TextureCache.Set(held.path, bitmap)).OnMainThread
                   select unit).Bracket(),
               resting: static held => IO.lift(FilePath.From(held.path)).Bind(file => FilePublication.Write(file, stream =>
                   new ImageFile.Raster(held.pixels, Alpha: false, new RasterCodec.Png(Wide: true)).Write(FileMetadata.Empty, stream), durability: Durability.Atomic)))).As()
           select slot;

    private IO<Unit> Unshadowed => MainLoop.Post(IO.lift(() => Files.Iter(static file => ignore(TextureCache.Remove(file.To())))));

    private static string Named(TextureType role) => $"{role}{RasterCodec.Png.Suffix}";

    // --- [MEASURES]

    private static UnitsNet.Length Relieved(MaterialMaps maps)
        => UnitsNet.Length.FromMeters(Quantities.Exact(2d * maps.Plane(material_property.height).Map(static height =>
            (double)float.Abs(TensorPrimitives.MaxMagnitude(height.Map(new PixelContent.Values(), static texel => new Vector4(texel.X)).Block))).IfNone(0d) switch {
                > 0d and var reach => reach,
                _ => 1d,
            }));

    private static UnitsNet.Luminance Brightest(MaterialMaps maps)
        => UnitsNet.Luminance.FromCandelasPerSquareMeter(Quantities.Exact(float.Max(maps.Uniform.surface.emission[3], 1f)));

    private static bool Varied(PixelFrame pixels) {
        ReadOnlySpan<Vector4> texels = MemoryMarshal.Cast<float, Vector4>(pixels.Block);
        return texels.ContainsAnyExcept(texels[0]);
    }

    private static ImmutableArray<float> Mean(PixelFrame pixels) {
        ReadOnlySpan<Vector4> texels = MemoryMarshal.Cast<float, Vector4>(pixels.Block);
        Vector256<double> sum = Vector256<double>.Zero;
        foreach (ref readonly Vector4 texel in texels)
            sum += Vector256.WidenLower(texel.AsVector128().ToVector256Unsafe());
        Vector256<double> mean = sum / texels.Length;
        return [(float)mean[0], (float)mean[1], (float)mean[2]];
    }

    // --- [MATERIALS]

    public Seq<FilePath> Files => toSeq(Slots).Filter(static slot => slot.Varies).Choose(slot => FilePath.From(Path.Join(Folder, Named(slot.Role))).ToOption()).Strict();

    public Unit Written(Material target, LengthUnit units, bool pictures = true) {
        target.ToPhysicallyBased();
        PhysicallyBasedMaterial surface = target.PhysicallyBased;
        _ = toSeq(Slots).Iter(slot => Leveled(surface, slot.Role, slot.Level));
        _ = toSeq(Slots).Filter(slot => slot.Varies && pictures).Iter(slot => ignore(surface.SetTexture(Pictured(slot, LengthUnit.Scale(in units, in LengthUnit.Meters)), slot.Role)));
        surface.SynchronizeLegacyMaterial();
        return unit;
    }

    private Texture Pictured(MaterialSlot slot, double metersPerUnit) {
        Texture picture = new() {
            FileReference = Rhino.FileIO.FileReference.CreateFromFullPath(Path.Join(Folder, Named(slot.Role))),
            TextureType = slot.Role, ProjectionMode = TextureProjectionModes.WcsBox, TreatAsLinear = !slot.Role.Colored,
            WrapU = TextureUvwWrapping.Repeat, WrapV = TextureUvwWrapping.Repeat,
            ApplyUvwTransform = true, UvwTransform = Transform.Scale(Point3d.Origin, metersPerUnit / Width),
        };
        picture.SetAlphaBlendValues(slot.Role is TextureType.Bump or TextureType.PBR_ClearcoatBump ? Relief / metersPerUnit / BumpDepth : 1d, 1d, 0d, 0d, 0d);
        return picture;
    }

    private static Unit Leveled(PhysicallyBasedMaterial surface, TextureType role, ImmutableArray<float> level) {
        Color4f color = new(level[0], level[1], level[2], 1f);
        double value = level[0];
        return role switch {
            TextureType.PBR_BaseColor => ignore(surface.BaseColor = color),
            TextureType.PBR_SubsurfaceScattering => ignore(surface.SubsurfaceScatteringColor = color),
            TextureType.PBR_Emission => ignore(surface.Emission = color),
            TextureType.PBR_Metallic => ignore(surface.Metallic = value),
            TextureType.PBR_Roughness => ignore(surface.Roughness = value),
            TextureType.PBR_Specular => ignore(surface.Specular = value),
            TextureType.PBR_Anisotropic => ignore(surface.Anisotropic = value),
            TextureType.PBR_Anisotropic_Rotation => ignore(surface.AnisotropicRotation = value),
            TextureType.PBR_Sheen => ignore(surface.Sheen = value),
            TextureType.PBR_Clearcoat => ignore(surface.Clearcoat = value),
            TextureType.PBR_ClearcoatRoughness => ignore(surface.ClearcoatRoughness = value),
            TextureType.PBR_Subsurface => ignore(surface.Subsurface = value),
            TextureType.PBR_Alpha => ignore(surface.Alpha = value),
            TextureType.Opacity => ignore(surface.Opacity = value),
            TextureType.PBR_OpacityIor => ignore(surface.OpacityIOR = 1d + value),
            TextureType.PBR_OpacityRoughness => ignore(surface.OpacityRoughness = value),
            _ => unit,
        };
    }
}

using System.Globalization;
using System.IO.Hashing;
using System.Numerics;
using System.Runtime.InteropServices;
using System.Text.Json;
using System.Text.Json.Serialization;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Materials;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;
using Rasm.Metal.Materials;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.PlugIns;
using Rasm.RhinoCommon.Render.Content;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
public sealed partial class MaterialDetail {
    public static readonly MaterialDetail Moving = new(texels: 512, kept: 8);
    public static readonly MaterialDetail Resting = new(texels: 2_048, kept: 256);

    public int Texels { get; }
    internal int Kept { get; }
}

public sealed record MaterialSlot(TextureType Role, ImmutableArray<float> Level, bool Textured);

public sealed record MaterialBake(ImmutableArray<MaterialSlot> Slots, double Relief) {
    private const string Manifest = "slots.json";

    private static readonly FrozenDictionary<MaterialDetail, IAsyncCache<UInt128, MaterialBake>> s_bakes = MaterialDetail.Items.ToFrozenDictionary(
        static detail => detail, static detail => new ConcurrentLruBuilder<UInt128, MaterialBake>().WithCapacity(detail.Kept).WithAtomicGetOrAdd().AsAsyncCache().Build());

    public double Emission { get; init; } = 1d;
    public double ScatteringRadius { get; init; }

    [JsonIgnore] public string Folder { get; init; } = "";

    [JsonIgnore] internal uint Revision { get; init; }

    // --- [BAKES]

    public static IO<T> InBackground<T>(IO<T> work)
        => IO.liftVAsync(env => RhinoApp.IsOnMainThread switch {
            true => new ValueTask<T>(Task.Run(() => work.RunAsync(env).AsTask(), env.Token)),
            false => work.RunAsync(env),
        });

    private static XxHash128 Digest() => new XxHash128()
        .Id(typeof(MaterialBake).Assembly.ManifestModule.ModuleVersionId)
        .Id(typeof(MaterialMaps).Assembly.ManifestModule.ModuleVersionId);

    internal sealed class Source(MaterialDesign design, MaterialLibrary library, UInt128 assets) {
        private readonly UInt128 _digest = Digest().Id(typeof(MaterialLibrary).Assembly.ManifestModule.ModuleVersionId)
            .Digest(library.ShaderDigest).Text(design.To()).Digest(assets).GetCurrentHashAsUInt128();

        internal UInt128 Key(int texels) => new XxHash128().Digest(_digest).Integer(texels).GetCurrentHashAsUInt128();

        internal IO<MaterialBake> Bake(MaterialDetail detail)
            => Kept(Key(detail.Texels), detail, library.Baked(design, Some(design.Width), detail.Texels, MaterialTexture.Properties));
    }

    internal static IO<Source> Read(MaterialDesign design)
        => from library in IO.lift(design.Library)
           from assets in design.AssetDigest
           select new Source(design, library, assets);

    public static IO<UInt128> Identity(MaterialDesign design, int texels) => Read(design).Map(source => source.Key(texels));

    public static IO<MaterialBake> Of(MaterialDesign design, MaterialDetail detail, Option<RhinoDoc> document = default)
        => document.Match(Some: doc => MetalMaterial.Resolve(design, doc), None: () => IO.pure(design))
            .Bind(resolved => InBackground(Read(resolved).Bind(source => source.Bake(detail))));

    public static IO<PhysicalMaterial> Import(MaterialMaps maps)
        => InBackground(from key in IO.lift(() => Digest().Text(MaterialListing.Current.Digest).Text(nameof(MaterialMaps)).ExtentValue(maps.Extent)
                .Integer(maps.Window.X).Integer(maps.Window.Y).Integer(maps.Window.Width).Integer(maps.Window.Height)
                .Bytes(MemoryMarshal.AsBytes([maps.Uniform]))
                .Sequence(toSeq(maps.Planes), static (held, plane) => held.Integer((int)plane.Channel.Property).Bytes(MemoryMarshal.AsBytes(plane.Pixels.Block)))
                .GetCurrentHashAsUInt128())
                        from bake in Kept(key, MaterialDetail.Resting, IO.pure(maps))
                        from material in IO.lift(() => bake.Editable(TextureProjection.From(maps))).OnMainThread
                        select material);

    private static IO<MaterialBake> Kept(UInt128 key, MaterialDetail detail, IO<MaterialMaps> maps) {
        IAsyncCache<UInt128, MaterialBake> cache = s_bakes[detail];
        IO<MaterialBake> source = Stored(key, detail, maps);
        IO<MaterialBake> read = IO.liftAsync(env => cache.GetOrAddAsync(key, static (_, producer) =>
            producer.Source.RunAsync(producer.Token).AsTask(), (Source: source, env.Token)).AsTask().WaitAsync(env.Token));
        return read.Bind(bake => bake.Available switch {
            true => IO.pure(bake),
            false => IO.lift(() => ignore(cache.TryRemove(key))) >> read,
        });
    }

    private static IO<MaterialBake> Stored(UInt128 key, MaterialDetail detail, IO<MaterialMaps> maps)
        => from root in IO.lift(HostLifecycle.SettingsDirectory)
           let folder = Path.Join(root.To(), nameof(MetalMaterial), key.ToString("x32", CultureInfo.InvariantCulture))
           from manifest in IO.lift(FilePath.From(Path.Join(folder, Manifest)))
           from held in IO.lift(() => File.Exists(manifest.To()) switch {
               true => Optional(JsonSerializer.Deserialize<MaterialBake>(File.ReadAllBytes(manifest.To())))
                   .Map(bake => bake with { Folder = folder }).Filter(static bake => bake.Available),
               false => Option<MaterialBake>.None,
           })
           from bake in held.Map(IO.pure).IfNone(() => maps.Bind(source => Formed(source, detail, folder, manifest)))
           select bake with { Folder = folder, Revision = uint.CreateTruncating(key) };

    private static IO<MaterialBake> Formed(MaterialMaps maps, MaterialDetail detail, string folder, FilePath manifest)
        => from measurements in IO.lift(() => Measured(maps))
           from slots in MaterialTexture.Roles.MapM(role => measurements.Slotted(maps, role, Path.Join(folder, Named(role)), detail))
           let bake = measurements with { Slots = [.. slots] }
           from stored in FilePublication.Write(manifest, stream => IO.lift(() => JsonSerializer.Serialize(stream, bake)), durability: Durability.Atomic)
           select bake;

    private IO<MaterialSlot> Slotted(MaterialMaps maps, TextureType role, string path, MaterialDetail detail) {
        return from pixels in IO.lift(() => MaterialTexture.Evaluated(maps, role,
               UnitsNet.Length.FromMeters(Quantities.Exact(Relief)), whiteLuminance: UnitsNet.Luminance.FromCandelasPerSquareMeter(Quantities.Exact(Emission)),
               scatteringRadius: UnitsNet.Length.FromMeters(Quantities.Exact(ScatteringRadius)), compact: true))
               let slot = new MaterialSlot(role, Mean(pixels), Textured(role, pixels))
               from published in when(slot.Textured, IO.lift(FilePath.From(path)).Bind(file => FilePublication.Write(file, stream =>
                   Encoded(pixels).Write(FileMetadata.Empty, stream), durability: Durability.Atomic))).As()
               select slot;

        Imaging.Files.ImageFile Encoded(PixelFrame frame)
            => MaterialTexture.Floating(role) switch {
                true => new Imaging.Files.ImageFile.Exr([new ExrLayer<PixelFrame>(None, frame, ExrChannels.Rgb)], OutputDepth.Float32, ExrCompression.Zip, Multipart: false),
                false => new Imaging.Files.ImageFile.Raster(MaterialTexture.Displayed(frame), Alpha: false, new RasterCodec.Png(Wide: detail == MaterialDetail.Resting)),
            };
    }

    private static string Named(TextureType role) => MaterialTexture.Floating(role) switch {
        true => $"{role}{Imaging.Files.ImageFile.Exr.Suffix}",
        false => $"{role}{RasterCodec.Png.Suffix}",
    };

    private bool Available => Slots.All(slot => !slot.Textured || File.Exists(Path.Join(Folder, Named(slot.Role))));

    // --- [MEASURES]

    private static MaterialBake Measured(MaterialMaps maps) {
        double relief = 2d * Peak(material_property.coat_height).X;
        Vector4 radius = Peak(material_property.subsurface_radius);
        return new MaterialBake([], relief) {
            Emission = double.Max(Peak(material_property.emission).W, 1d),
            ScatteringRadius = double.Max(radius.X, double.Max(radius.Y, radius.Z)),
        };

        Vector4 Peak(material_property property) => maps.Plane(property).Map(static pixels => pixels.Bounds)
            .Map(static bounds => Vector4.Max(Vector4.Abs(bounds.Low), Vector4.Abs(bounds.High)))
            .IfNone(() => Vector4.Abs(maps.Uniform.Values(property)));
    }

    private static bool Textured(TextureType role, PixelFrame pixels) {
        ReadOnlySpan<Vector4> texels = MemoryMarshal.Cast<float, Vector4>(pixels.Block);
        Vector4 first = texels[0];
        return role switch {
            TextureType.Bump or TextureType.PBR_ClearcoatBump when first.AsVector3() != new Vector3(0.5f, 0.5f, 1f) => true,
            TextureType.PBR_AmbientOcclusion when first.X is not 1f => true,
            TextureType.PBR_Displacement when first.X is not 0.5f => true,
            _ => texels.ContainsAnyExcept(first),
        };
    }

    private static ImmutableArray<float> Mean(PixelFrame pixels) {
        Vector4 average = pixels.Mean;
        Vector4 level = pixels.Content.Encoding.Map(encoding => encoding.Transform(ColorEncoding.Srgb)(average)).IfNone(average);
        return [level.X, level.Y, level.Z];
    }

    // --- [MATERIALS]

    private Fin<PhysicalMaterial> Editable(TextureProjection projection, Option<MaterialFinish> original = default) {
        using Material target = new();
        target.ToPhysicallyBased();
        Rhino.DocObjects.PhysicallyBasedMaterial surface = target.PhysicallyBased;
        surface.UseBaseColorTextureAlphaForObjectAlphaTransparencyTexture = false;
        Seq<MaterialSlot> slots = original.Map(SlotsFor).IfNone(() => toSeq(Slots));
        _ = slots.Iter(slot => Leveled(surface, slot.Role, slot.Level, 1d, 1d));
        return slots.Filter(static slot => slot.Textured).Traverse(slot =>
            FilePath.From(Path.Join(Folder, Named(slot.Role))).Map(file => MaterialTexture.Sampled(slot.Role, file, projection,
                UnitsNet.Length.FromMeters(Quantities.Exact(Relief)), UnitsNet.Length.FromMeters(Quantities.Exact(ScatteringRadius)))))
            .As().Map(textures => PhysicalMaterial.Surface(surface, LengthUnit.Meters, Emission, textures, original));
    }

    [JsonIgnore] public Seq<FilePath> Files => toSeq(Slots).Filter(static slot => slot.Textured).Choose(slot => FilePath.From(Path.Join(Folder, Named(slot.Role))).ToOption()).Strict();

    [JsonIgnore] public bool HasRelief => Slots.Any(static slot => slot is { Role: TextureType.PBR_Displacement, Textured: true });

    public Seq<MaterialSlot> SlotsFor(MaterialFinish finish) => toSeq(Slots).Filter(slot => slot.Role switch {
        TextureType.PBR_Displacement => finish.Displacement,
        TextureType.Bump => !finish.Displacement || !HasRelief,
        _ => true,
    }).Strict();

    public IO<Unit> Displace(RhinoDoc doc, MaterialFinish finish, Seq<ObjRef> targets)
        => (from relief in IO.lift(() => Fault.Unless(HasRelief, RhinoReason.Missing, TextureType.PBR_Displacement))
            from file in IO.lift(FilePath.From(Path.Join(Folder, Named(TextureType.PBR_Displacement))))
            let image = MaterialTexture.Image(TextureType.PBR_Displacement, file) with { Projection = Some(finish.Projection) }
            from content in Contents.Pending(Contents.Create(doc, image.Source, Some(MetalMaterial.Titled(finish.Design))))
            from texture in IO.lift(() => Conversions.Cast<RenderTexture>(content, image))
            from edited in Contents.Edit(texture, image.Settings())
            let held = toSeq(doc.RenderTextures).Find(row => row.TypeId == texture.TypeId && row.RenderHash == texture.RenderHash
                && string.Equals(row.Filename, texture.Filename, StringComparison.Ordinal)).IfNone(texture)
            let half = UnitsNet.Length.FromMeters(Quantities.Exact(Relief / 2d))
            let settings = new TextureDisplacement(texture.GetMappingChannel(), -half, half)
            from assigned in Contents.Assign(doc, held, new ContentTarget.Displacement(targets, settings))
            select unit).Bracket().OnMainThread;

    public IO<RenderMaterial> Physical(RhinoDoc doc, MaterialFinish finish, Option<string> name = default)
        => IO.lift(() => Editable(finish.Projection, Some(finish))).Bind(state =>
            Scopes.Transfer(state.Create(doc, name || Some(MetalMaterial.Titled(finish.Design))), material => IO.lift(() => {
                material.DefaultPreviewSize = Quantities.As(finish.Width, doc.ModelUnits);
                return material;
            }))).OnMainThread;

    public Unit Written(Material target, RhinoDoc? doc, MaterialFinish finish, bool pictures = true) {
        target.ToPhysicallyBased();
        Rhino.DocObjects.PhysicallyBasedMaterial surface = target.PhysicallyBased;
        LengthUnit units = doc?.ModelUnits ?? LengthUnit.Meters;
        double metersPerUnit = LengthUnit.Scale(in units, in LengthUnit.Meters);
        surface.UseBaseColorTextureAlphaForObjectAlphaTransparencyTexture = false;
        Seq<MaterialSlot> slots = SlotsFor(finish);
        TextureProjection projection = finish.Projection;
        _ = slots.Iter(slot => Leveled(surface, slot.Role, slot.Level, metersPerUnit, Emission));
        _ = slots.Filter(slot => pictures && slot.Textured).Traverse(Picture).As().ThrowIfFail();
        surface.SynchronizeLegacyMaterial();
        return unit;

        Fin<Unit> Picture(MaterialSlot slot) {
            TextureType role = slot.Role;
            using SimulatedTexture placement = new(doc) { Filename = Path.Join(Folder, Named(slot.Role)) };
            projection.Place(placement, metersPerUnit);
            using Texture picture = placement.Texture();
            picture.Enabled = true;
            picture.TextureType = role;
            picture.TreatAsLinear = !MaterialTexture.Colored(role);
            picture.ApplyUvwTransform = true;
            double amount = role switch {
                TextureType.PBR_Displacement => Relief / metersPerUnit,
                TextureType.PBR_SubsurfaceScatteringRadius => ScatteringRadius / metersPerUnit,
                TextureType.PBR_Emission => Emission,
                _ => 1d,
            };
            picture.SetAlphaBlendValues(amount, 1d, 0d, 0d, 0d);
            return Fault.Unless(surface.SetTexture(picture, role), RhinoReason.Declined, role);
        }
    }

    private Unit Leveled(Rhino.DocObjects.PhysicallyBasedMaterial surface, TextureType role, ImmutableArray<float> level, double metersPerUnit, double emission) {
        Color4f color = new(level[0], level[1], level[2], 1f);
        double value = level[0];
        return role switch {
            TextureType.PBR_BaseColor => ignore(surface.BaseColor = color),
            TextureType.PBR_SubsurfaceScattering => ignore(surface.SubsurfaceScatteringColor = color),
            TextureType.PBR_SubsurfaceScatteringRadius => ignore(surface.SubsurfaceScatteringRadius = value * ScatteringRadius / metersPerUnit),
            TextureType.PBR_Emission => ignore(surface.Emission = new Color4f((float)(color.R * emission), (float)(color.G * emission), (float)(color.B * emission), 1f)),
            TextureType.PBR_Metallic => ignore(surface.Metallic = value),
            TextureType.PBR_Roughness => ignore(surface.Roughness = value),
            TextureType.PBR_Specular => ignore(surface.Specular = value),
            TextureType.PBR_SpecularTint => ignore(surface.SpecularTint = value),
            TextureType.PBR_Anisotropic => ignore(surface.Anisotropic = value),
            TextureType.PBR_Anisotropic_Rotation => ignore(surface.AnisotropicRotation = value),
            TextureType.PBR_Sheen => ignore(surface.Sheen = value),
            TextureType.PBR_SheenTint => ignore(surface.SheenTint = value),
            TextureType.PBR_Clearcoat => ignore(surface.Clearcoat = value),
            TextureType.PBR_ClearcoatRoughness => ignore(surface.ClearcoatRoughness = value),
            TextureType.PBR_Subsurface => ignore(surface.Subsurface = value),
            TextureType.PBR_Alpha => ignore(surface.Alpha = value),
            TextureType.Opacity => ignore(surface.Opacity = value),
            TextureType.PBR_OpacityIor => ignore(surface.OpacityIOR = value),
            TextureType.PBR_OpacityRoughness => ignore(surface.OpacityRoughness = value),
            _ => unit,
        };
    }
}

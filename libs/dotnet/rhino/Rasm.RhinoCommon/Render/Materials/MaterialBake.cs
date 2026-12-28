using System.ComponentModel;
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
using Rasm.Imaging.Pixels;
using Rasm.Materials;
using Rasm.Materials.Interchange;
using Rasm.Materials.Maps;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.Settings;
using Rasm.Storage.Digests;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record MaterialSlot(TextureType Role, ImmutableArray<float> Level, bool Textured) {
    public string Picture { get; init; } = "";
    public bool OverDisplacement { get; init; }
}

public sealed record MaterialBake(ImmutableArray<MaterialSlot> Slots, double Relief) {
    private const int Coarse = 512;

    private static readonly IAsyncCache<UInt128, MaterialBake> s_bakes
        = new ConcurrentLruBuilder<UInt128, MaterialBake>().WithCapacity(256).WithAtomicGetOrAdd().AsAsyncCache().Build();

    public UInt128 Identity { get; init; }
    public UInt128 Design { get; init; }
    public double Width { get; init; }
    public float Gamma { get; init; } = 1f;
    public double Emission { get; init; } = 1d;
    public double ScatteringRadius { get; init; }

    [JsonIgnore] public string Folder { get; init; } = "";

    // --- [BAKES]

    public static IO<T> InBackground<T>(IO<T> work)
        => IO.liftVAsync(env => RhinoApp.IsOnMainThread switch {
            true => new ValueTask<T>(Task.Run(() => work.RunAsync(env).AsTask(), env.Token)),
            false => work.RunAsync(env),
        });

    private static XxHash128 Digest() => new XxHash128()
        .Id(typeof(MaterialBake).Assembly.ManifestModule.ModuleVersionId)
        .Id(typeof(MaterialMaps).Assembly.ManifestModule.ModuleVersionId);

    internal static UInt128 Stated(MaterialFinish finish) => new XxHash128().Text(finish.Design.To()).Number(finish.Formed.Meters.ToDouble()).GetCurrentHashAsUInt128();

    internal static UInt128 Key(FinishMaps maps, PixelExtent extent) => Digest().Integer(maps.Identity).Integer(extent.Width).Integer(extent.Height).GetCurrentHashAsUInt128();

    internal static Seq<int> Stages(MaterialFinish finish) => Seq(int.Min(Coarse, finish.Texels), finish.Texels).Distinct().Strict();

    public static IO<MaterialBake> Of(MaterialFinish finish, Option<RhinoDoc> document = default)
        => from gamma in Decoding(document)
           from maps in finish.Maps(document)
           from extent in IO.lift(PixelExtent.Validated(finish.Texels, finish.Texels))
           from bake in Of(maps, finish, extent, gamma)
           select bake;

    internal static IO<MaterialBake> Of(FinishMaps maps, MaterialFinish finish, PixelExtent extent, float gamma)
        => Kept(new MaterialBake([], 0d) { Identity = Key(maps, extent), Design = Stated(finish), Width = finish.Formed.Meters.ToDouble(), Gamma = gamma },
            maps.Read(extent, MaterialSampling.Properties));

    public static IO<PhysicalMaterial> Import(MaterialMaps maps, Option<RhinoDoc> document = default)
        => from gamma in Decoding(document)
           from bake in InBackground(IO.lift(() => maps.Digest(Digest().Text(MaterialListing.Current.Digest).Text(nameof(MaterialMaps))).GetCurrentHashAsUInt128())
               .Bind(identity => Kept(new MaterialBake([], 0d) {
                   Identity = identity, Width = maps.Pitch.Map(pitch => (pitch * maps.Extent.Width).Meters.ToDouble()).IfNone(0d), Gamma = gamma,
               }, IO.pure(maps))))
           from material in IO.lift(() => bake.Editable(toSeq(bake.Slots).Filter(static slot => !slot.OverDisplacement).Strict(), TextureProjection.From(maps), scale: 1d)).OnMainThread
           select material;

    public static IO<float> Decoding(Option<RhinoDoc> document)
        => document.Match(
            Some: static doc => Lights.PreProcessGamma(doc),
            None: () => use(static () => new LinearWorkflow()).Map(static flow => flow.PreProcessGammaOn ? flow.PreProcessGamma : 1f).Bracket().OnMainThread);

    private static IO<MaterialBake> Kept(MaterialBake asked, IO<MaterialMaps> maps) {
        UInt128 key = new XxHash128().Integer(asked.Identity).Single(asked.Gamma).GetCurrentHashAsUInt128();
        IO<MaterialBake> source = Stored(asked, key, maps);
        IO<MaterialBake> read = IO.liftAsync(env => s_bakes.GetOrAddAsync(key, static (_, producer) =>
            producer.Source.RunAsync(producer.Token).AsTask(), (Source: source, env.Token)).AsTask().WaitAsync(env.Token));
        return InBackground(read.Bind(bake => bake.IsAvailable switch {
            true => IO.pure(bake),
            false => IO.lift(() => ignore(s_bakes.TryRemove(key))) >> read,
        }));
    }

    // --- [STORAGE]

    internal static Fin<string> Store() => Session.SettingsFolder.Map(static root => Path.Join(root.To(), nameof(DesignMaterial)));

    internal static Fin<MaterialBake> Read(string text)
        => from bake in RhinoJson.Decoded(nameof(MaterialBake), () => JsonSerializer.Deserialize<MaterialBake>(text))
           from folder in Store()
           select bake with { Folder = folder };

    internal string Write() => JsonSerializer.Serialize(this);

    private static IO<MaterialBake> Stored(MaterialBake asked, UInt128 key, IO<MaterialMaps> maps)
        => from folder in IO.lift(Store)
           from manifest in IO.lift(FilePath.From(Path.Join(folder, $"{key.ToString("x32", CultureInfo.InvariantCulture)}.json")))
           from held in IO.lift(() => File.Exists(manifest.To()) switch {
               true => Read(File.ReadAllText(manifest.To())).ToOption().Filter(static bake => bake.IsAvailable),
               false => Option<MaterialBake>.None,
           })
           from bake in held.Map(IO.pure).IfNone(() =>
               from source in maps
               from formed in (asked with { Folder = folder }).Formed(source)
               from written in FilePublication.Write(manifest, stream => IO.lift(() => JsonSerializer.Serialize(stream, formed)), durability: Durability.Atomic)
               select formed)
           select bake;

    [Description("Maps formed under this key before, else formed now into a file beside the pictures. They are read from that file where they are looked at, so a wall takes the memory of what is worked on")]
    internal static IO<MaterialMaps> Reused(UInt128 key, Func<Stream, IO<Unit>> form)
        => from folder in IO.lift(Store)
           from file in IO.lift(FilePath.From(Path.Join(folder, $"{key.ToString("x32", CultureInfo.InvariantCulture)}{ImageFormat.Exr.Extension}")))
           let read = new MaterialExr().Read(file.To()).Bind(static found => IO.lift(found.Head.Map(static import => import.Maps).ToFin(Fault.Of(RhinoReason.Missing, nameof(MaterialMaps)))))
           from held in File.Exists(file.To())
               ? +(read.Map(static maps => Some(maps)) | @catch(static error => error.IsExpected && !error.IsCancellation, static _ => IO.pure(Option<MaterialMaps>.None)))
               : IO.pure(Option<MaterialMaps>.None)
           from maps in held.Match(Some: IO.pure, None: () => from written in FilePublication.Write(file, form, durability: Durability.Atomic)
                                                              from formed in read
                                                              from swept in IO.lift(() => Swept(folder))
                                                              select formed)
           select maps;

    [Description("Drops the oldest files of formed maps once all take over an eighth of the free room. One that is still looked at can be read until it is let go")]
    private static Unit Swept(string folder) {
        Seq<FileInfo> kept = toSeq(new DirectoryInfo(folder).EnumerateFiles($"{new string('?', 32)}{ImageFormat.Exr.Extension}").OrderByDescending(static file => file.LastWriteTimeUtc)).Strict();
        long room = new DriveInfo(folder).AvailableFreeSpace / 8L;
        return kept.Zip(kept.Scan(0L, static (sum, file) => sum + file.Length).Tail, static (file, through) => (File: file, Through: through)).Filter(row => row.Through > room).Iter(static row => row.File.Delete());
    }

    private bool IsPictured(MaterialSlot slot) => slot.Textured && File.Exists(Path.Join(Folder, slot.Picture));

    internal bool IsAvailable => Slots.All(slot => !slot.Textured || IsPictured(slot));

    internal IO<int> Unpack(RhinoDoc doc)
        => toSeq(Slots).Filter(slot => slot.Textured && !IsPictured(slot)).Strict().MapM(slot =>
            from file in IO.lift(FilePath.From(Path.Join(Folder, slot.Picture)))
            from found in IO.lift(() => Conversions.Present(Utilities.FindFile(doc, file.To(), unpackFromBitmapTableIfNecessary: true)).Filter(File.Exists)).OnMainThread
            from copied in found.Traverse(path => InBackground(FilePublication.WritePath(file, staged => IO.lift(() => File.Copy(path, staged.To(), overwrite: true))))).As()
            select copied).Map(static rows => rows.Somes().Count);

    [JsonIgnore] public Seq<FilePath> Files => toSeq(Slots).Filter(IsPictured).Choose(slot => FilePath.From(Path.Join(Folder, slot.Picture)).ToOption()).Strict();

    // --- [SLOTS]

    private IO<MaterialBake> Formed(MaterialMaps maps)
        => from measured in IO.lift(() => Measured(maps))
           from slots in MaterialTexture.Roles.MapM(role => measured.Slotted(role, () => MaterialSampling.Evaluated(maps, role,
               Meters(measured.Relief), whiteLuminance: UnitsNet.Luminance.FromCandelasPerSquareMeter(Quantities.Exact(measured.Emission)),
               scatteringRadius: Meters(measured.ScatteringRadius), compact: true)))
           from lying in measured.Slotted(TextureType.Bump, () => MaterialSampling.OverDisplacement(maps))
           select measured with { Slots = [.. slots, lying with { OverDisplacement = true }] };

    private MaterialBake Measured(MaterialMaps maps) {
        Vector4 radius = Peak(material_property.subsurface_radius);
        return this with {
            Relief = 2d * Peak(material_property.coat_height).X,
            Emission = double.Max(Peak(material_property.emission).W, 1d),
            ScatteringRadius = double.Max(radius.X, double.Max(radius.Y, radius.Z)),
        };

        Vector4 Peak(material_property property) => maps.Range(property) switch { var range => Vector4.Max(Vector4.Abs(range.Least), Vector4.Abs(range.Most)) };
    }

    private IO<MaterialSlot> Slotted(TextureType role, Func<Fin<PixelFrame>> sampled)
        => from light in IO.lift(sampled)
           let slot = new MaterialSlot(role, Leveled(role, light.Mean, 1f / Gamma), IsTextured(role, light))
           from drawn in slot.Textured switch {
               true => IO.lift(() => MaterialSampling.Encoded(light, Gamma)).Bind(pixels => Published(role, pixels)).Map(name => slot with { Picture = name }),
               false => IO.pure(slot),
           }
           select drawn;

    private static ImmutableArray<float> Leveled(TextureType role, Vector4 level, float power)
        => MaterialTexture.Colored(role) switch {
            true => [float.Pow(float.Max(level.X, 0f), power), float.Pow(float.Max(level.Y, 0f), power), float.Pow(float.Max(level.Z, 0f), power)],
            false => [level.X, level.Y, level.Z],
        };

    private static bool IsTextured(TextureType role, PixelFrame pixels) {
        ReadOnlySpan<Vector4> texels = MemoryMarshal.Cast<float, Vector4>(pixels.Block);
        Vector4 first = texels[0];
        return role switch {
            TextureType.Bump or TextureType.PBR_ClearcoatBump when first.AsVector3() != new Vector3(0.5f, 0.5f, 1f) => true,
            TextureType.PBR_AmbientOcclusion when first.X is not 1f => true,
            TextureType.PBR_Displacement when first.X is not 0.5f => true,
            _ => texels.ContainsAnyExcept(first),
        };
    }

    private IO<string> Published(TextureType role, PixelFrame pixels) {
        bool raw = MaterialSampling.Floating(role) || (MaterialTexture.Colored(role) && Gamma is 1f);
        return from digest in IO.lift(() => Digest().Integer((int)role).Bytes(MemoryMarshal.AsBytes(pixels.Block)).GetCurrentHashAsUInt128())
               let name = $"{role}-{digest.ToString("x32", CultureInfo.InvariantCulture)}{(raw ? ImageFormat.Exr : ImageFormat.Png).Extension}"
               from file in IO.lift(FilePath.From(Path.Join(Folder, name)))
               from published in unless(IO.lift(() => File.Exists(file.To())), FilePublication.Write(file, stream => (raw switch {
                   true => (Imaging.Files.ImageFile)new Imaging.Files.ImageFile.Exr([new(None, pixels, ExrChannels.Rgb)], OutputDepth.Float32, ExrCompression.Zip, Multipart: false),
                   false => new Imaging.Files.ImageFile.Png(pixels, OutputDepth.UInt16, Alpha: false),
               }).Write(FileMetadata.Empty, stream), durability: Durability.Atomic)).As()
               select name;
    }

    [Description("What a slot holds at each texel, colors in linear light, or none where it is the same everywhere")]
    public IO<Option<PixelFrame>> Picture(MaterialSlot slot)
        => slot.Textured
            ? InBackground(Imaging.Files.ImageFile.Read(Path.Join(Folder, slot.Picture), values: true)
                .Bind(stored => IO.lift(() => (MaterialTexture.Colored(slot.Role) ? MaterialSampling.Recoded(stored, Gamma, 1f) : Fin.Succ(stored)).Map(static pixels => Some(pixels)))))
            : IO.pure(Option<PixelFrame>.None);

    [Description("The properties of a repeat as this machine or another last formed them, at the width they were formed for. Those asked for alone are read, or all where none is named. What Rhino has no slot for is missing")]
    public IO<MaterialMaps> Maps(params Seq<material_property> properties)
        => MaterialSampling.Restored(Lit(toSeq(Slots).Filter(static slot => !slot.OverDisplacement)), Picture, (Emission, Relief, ScatteringRadius), properties)
            .Map(maps => maps with { Placement = new MapPlacement.Tile(Conversions.Present(Width > 0d, Width).Map(Meters)) });

    [Description("Slots with the level of a color in linear light, as its picture is read")]
    internal Seq<MaterialSlot> Lit(Seq<MaterialSlot> slots) => slots.Map(slot => Powered(slot, Gamma)).Strict();

    private static MaterialSlot Powered(MaterialSlot slot, float power) => slot with { Level = Leveled(slot.Role, new Vector4(slot.Level[0], slot.Level[1], slot.Level[2], 1f), power) };

    [Description("Texels of its pictures, or none where every slot is the same everywhere")]
    internal IO<Option<PixelExtent>> Extent
        => Files.Head.Traverse(static file => Imaging.Files.ImageFile.Open(file.To(), static image => image.Pixels(new()).Map(static pixels => pixels.Extent))).As();

    internal IO<MaterialBake> Coded(float gamma) {
        MaterialBake next = this with { Gamma = gamma };
        return gamma == Gamma || !IsAvailable ? IO.pure(this) : InBackground(toSeq(Slots).MapM(slot => MaterialTexture.Colored(slot.Role) switch {
            true => Recoded(Powered(slot, Gamma / gamma)),
            false => IO.pure(slot),
        }).Map(slots => next with { Slots = [.. slots] }));

        IO<MaterialSlot> Recoded(MaterialSlot slot)
            => slot.Textured switch {
                true => from stored in Imaging.Files.ImageFile.Read(Path.Join(Folder, slot.Picture), values: true)
                        from pixels in IO.lift(() => MaterialSampling.Recoded(stored, Gamma, gamma))
                        from name in next.Published(slot.Role, pixels)
                        select slot with { Picture = name },
                false => IO.pure(slot),
            };
    }

    [JsonIgnore] public bool HasRelief => Slots.Any(static slot => slot is { Role: TextureType.PBR_Displacement, Textured: true });

    public Seq<MaterialSlot> SlotsFor(MaterialFinish finish) {
        bool raised = finish.Displacement && HasRelief;
        return toSeq(Slots).Filter(slot => slot.Role switch {
            TextureType.PBR_Displacement => finish.Displacement,
            TextureType.PBR_ClearcoatBump => !raised,
            TextureType.Bump => slot.OverDisplacement == raised,
            _ => true,
        }).Strict();
    }

    // --- [MATERIALS]

    private static UnitsNet.Length Meters(double value) => UnitsNet.Length.FromMeters(Quantities.Exact(value));

    private Fin<PhysicalMaterial> Editable(Seq<MaterialSlot> slots, TextureProjection projection, double scale) {
        using Material target = new();
        target.ToPhysicallyBased();
        Rhino.DocObjects.PhysicallyBasedMaterial surface = target.PhysicallyBased;
        surface.UseBaseColorTextureAlphaForObjectAlphaTransparencyTexture = false;
        _ = slots.Iter(slot => Leveled(surface, slot.Role, slot.Level, IsPictured(slot), 1d, 1d));
        return slots.Filter(IsPictured).Traverse(slot => FilePath.From(Path.Join(Folder, slot.Picture))
                .Map(file => MaterialSampling.Sampled(slot.Role, file, projection, Meters(Relief * scale), Meters(ScatteringRadius))))
            .As().Map(textures => PhysicalMaterial.Surface(surface, LengthUnit.Meters, Emission, textures));
    }

    public IO<RenderMaterial> Physical(RhinoDoc doc, MaterialFinish finish, Option<string> name = default)
        => IO.lift(() => Editable(SlotsFor(finish), finish.Projected(Meters(Width)), finish.Scale)).Bind(state =>
            Scopes.Transfer(state.Create(doc, name || Some(finish.Title)), material =>
                from sized in IO.lift(() => ignore(material.DefaultPreviewSize = Quantities.As(finish.Width, doc.ModelUnits)))
                from remembered in Contents.Edit(material, DesignMaterial.Remember(finish))
                select material)).OnMainThread;

    public IO<Unit> Displace(RhinoDoc doc, MaterialFinish finish, Seq<Guid> objects)
        => (from relief in IO.lift(toSeq(Slots).Find(static slot => slot is { Role: TextureType.PBR_Displacement, Textured: true })
                .ToFin(Fault.Of(RhinoReason.Missing, TextureType.PBR_Displacement)))
            from file in IO.lift(FilePath.From(Path.Join(Folder, relief.Picture)))
            from owners in objects.MapM(id => Calls.Of(() => doc.Objects.FindId(id)))
            let channel = finish.IsMapped ? finish.MappingChannel : TexturePlacement.AvailableChannel(owners)
            let image = MaterialTexture.Image(TextureType.PBR_Displacement, file) with { Projection = Some<TextureProjection>(finish.Projected(Meters(Width)).OnChannel(channel)) }
            from texture in Contents.Pending(image.Texture(doc, Some(finish.Title)))
            let held = toSeq(doc.RenderTextures).Find(row => row.TypeId == texture.TypeId && row.RenderHash == texture.RenderHash
                && string.Equals(row.Filename, texture.Filename, StringComparison.Ordinal)).IfNone(texture)
            let half = Meters(Relief * finish.Scale) / 2d
            from laid in finish.IsMapped ? IO.pure(Seq<Option<TexturePlacement>>()) : owners.MapM(owner => TexturePlacement.Of(owner, channel: 0, Quantities.As(finish.Width, doc.ModelUnits)))
            from assigned in Commits.Commit(doc, texture.Name, owners.Zip(laid).IterM(row => row.Second.Traverse(box => (box with { Channel = channel }).Assign(row.First)).As().Map(static _ => unit))
                >> new TextureDisplacement(channel, -half, half).Assign(doc, held, objects))
            select unit).Bracket().OnMainThread;

    public Unit Written(Material target, RhinoDoc? doc, MaterialFinish finish, bool pictures = true) {
        target.ToPhysicallyBased();
        Rhino.DocObjects.PhysicallyBasedMaterial surface = target.PhysicallyBased;
        LengthUnit units = doc?.ModelUnits ?? LengthUnit.Meters;
        double metersPerUnit = LengthUnit.Scale(in units, in LengthUnit.Meters);
        surface.UseBaseColorTextureAlphaForObjectAlphaTransparencyTexture = false;
        Seq<(MaterialSlot Slot, bool Pictured)> slots = SlotsFor(finish).Map(slot => (slot, pictures && IsPictured(slot))).Strict();
        TextureProjection projection = finish.Projected(Meters(Width));
        _ = slots.Iter(row => Leveled(surface, row.Slot.Role, row.Slot.Level, row.Pictured, metersPerUnit, Emission));
        _ = slots.Filter(static row => row.Pictured).Traverse(row => Picture(row.Slot)).As().ThrowIfFail();
        surface.SynchronizeLegacyMaterial();
        return unit;

        Fin<Unit> Picture(MaterialSlot slot) {
            TextureType role = slot.Role;
            using SimulatedTexture placement = new(doc) { Filename = Path.Join(Folder, slot.Picture) };
            projection.Place(placement, metersPerUnit);
            using Texture picture = placement.Texture();
            picture.Enabled = true;
            picture.TextureType = role;
            picture.TreatAsLinear = !MaterialTexture.Colored(role);
            picture.ApplyUvwTransform = true;
            picture.SetAlphaBlendValues(role switch {
                TextureType.PBR_Displacement => Relief * finish.Scale / metersPerUnit,
                TextureType.PBR_SubsurfaceScatteringRadius => ScatteringRadius / metersPerUnit,
                _ => 1d,
            }, 1d, 0d, 0d, 0d);
            return Fault.Unless(surface.SetTexture(picture, role), RhinoReason.Declined, role);
        }
    }

    private Unit Leveled(
        Rhino.DocObjects.PhysicallyBasedMaterial surface, TextureType role, ImmutableArray<float> level, bool pictured, double metersPerUnit, double emission) {
        Color4f color = new(level[0], level[1], level[2], 1f);
        double value = level[0];
        return role switch {
            TextureType.PBR_BaseColor => ignore(surface.BaseColor = color),
            TextureType.PBR_SubsurfaceScattering => ignore(surface.SubsurfaceScatteringColor = color),
            TextureType.PBR_SubsurfaceScatteringRadius => ignore(surface.SubsurfaceScatteringRadius = pictured ? 0d : value * ScatteringRadius / metersPerUnit),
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

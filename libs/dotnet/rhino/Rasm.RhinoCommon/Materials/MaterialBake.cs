using System.Globalization;
using System.IO.Hashing;
using System.Numerics;
using System.Runtime.InteropServices;
using System.Text.Json;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Materials;
using Rasm.Materials.Forming;
using Rasm.Materials.Maps;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.RhinoCommon.Units;
using Rasm.Storage.Digests;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Render;

namespace Rasm.RhinoCommon.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record FinishMaps(UInt128 Identity, Func<PixelExtent, Seq<MaterialProperty>, IO<MaterialMaps>> Read) {
    internal Seq<UInt128> Earlier { get; init; }
}

internal sealed record MaterialSlot(TextureType Role, ImmutableArray<float> Level, bool Textured) {
    public string Picture { get; init; } = "";
    public bool OverDisplacement { get; init; }

    internal Vector3 Rgb => new(Level.AsSpan());

    internal MaterialSlot Powered(float power)
        => power is not 1f && MaterialTexture.Colored(Role) ? this with { Level = [.. Level.Select(light => float.Pow(float.Max(light, 0f), power))] } : this;
}

internal sealed record MaterialBake(ImmutableArray<MaterialSlot> Slots, double Relief, float Gamma) {
    internal const int PreviewTexels = 512;

    private static readonly IAsyncCache<UInt128, MaterialBake> s_bakes
        = new ConcurrentLruBuilder<UInt128, MaterialBake>().WithCapacity(256).WithAtomicGetOrAdd().AsAsyncCache().Build();

    public UInt128 Identity { get; init; }
    public UInt128 Build { get; init; }
    public double Width { get; init; }
    public float TextureGamma { get; init; } = Gamma;
    public double Emission { get; init; } = 1d;
    public double ScatteringRadius { get; init; }
    private string Folder { get; init; } = "";

    internal (double Emission, double Relief, double Radius) Spans => (Emission, Relief, ScatteringRadius);

    // --- [BAKES]

    internal static XxHash128 Digest() => new XxHash128()
        .Id(typeof(MaterialBake).Assembly.ManifestModule.ModuleVersionId)
        .Id(typeof(MaterialMaps).Assembly.ManifestModule.ModuleVersionId);

    private static UInt128 Key(UInt128 maps, PixelExtent extent) => ContentKeys.Of("MaterialBake", hash => hash.Integer(maps).Integer(extent.Width).Integer(extent.Height));

    internal Option<MaterialBake> Answering(FinishMaps maps, PixelExtent extent)
        => Conversions.Present(IsAvailable && maps.Identity.Cons(maps.Earlier).Exists(identity => Identity == Key(identity, extent)), this with { Identity = Key(maps.Identity, extent) });

    internal static Seq<int> Stages(MaterialFinish finish) => finish.Texels > PreviewTexels ? [PreviewTexels, finish.Texels] : [finish.Texels];

    internal static IO<MaterialBake> Of(MaterialFinish finish, Option<RhinoDoc> document)
        => from shown in document.Traverse(static doc => Contents.Rows<DesignMaterial>(doc)).As()
               .Bind(rows => IO.lift(() => rows.IfNone([]).Filter(held => held.Binding.Read().ToOption().Exists(state => state.Formation == finish.Formation)).Choose(static held => held.Shown).Strict()).OnMainThread)
           from held in shown.MapM(bake => bake.Unpack(document).Map(_ => bake))
           from bake in Of(finish, document, (maps, extent) => held.Choose(bake => bake.Answering(maps, extent)).Head)
               | @catch(RhinoResults.NotCancelled, error => IO.lift(held.Find(static bake => bake.IsAvailable).ToFin(error)).Bind(found => Decoding(document).Bind(found.Coded)))
           select bake;

    internal static IO<MaterialBake> Of(MaterialFinish finish, Option<RhinoDoc> document, Func<FinishMaps, PixelExtent, Option<MaterialBake>> standing)
        => from gamma in Decoding(document)
           from maps in finish.Source(document)
           from extent in IO.lift(PixelExtent.Validated(finish.Texels, finish.Texels))
           from previous in IO.lift(() => standing(maps, extent)).OnMainThread
           from bake in Of(maps, finish, extent, gamma, previous)
           select bake;

    internal static IO<MaterialBake> Of(FinishMaps maps, MaterialFinish finish, PixelExtent extent, (float Color, float Texture) gamma, Option<MaterialBake> standing = default)
        => standing.Match(Some: held => held.Coded(gamma), None: () => Kept(new MaterialBake([], 0d, gamma.Color) {
            Identity = Key(maps.Identity, extent), Build = finish.Design.Library.Map(static library => library.Digest).IfFail(default(UInt128)), Width = finish.Formed.Meters.ToDouble(), TextureGamma = gamma.Texture,
        }, maps.Read(extent, MaterialSampling.Properties)));

    internal static IO<(float Color, float Texture)> Decoding(Option<RhinoDoc> document)
        => document.Match(Some: Lights.PreProcessGammas, None: static () => use(static () => new LinearWorkflow()).Bind(Lights.PreProcessGammas).Bracket().OnMainThread);

    internal static IO<MaterialBake> Kept(MaterialBake asked, IO<MaterialMaps> maps) {
        UInt128 key = Digest().Integer(asked.Identity).Integer(asked.Build).Single(asked.Gamma).Single(asked.TextureGamma).GetCurrentHashAsUInt128();
        IO<MaterialBake> source = Stored(asked, key, maps);
        IO<MaterialBake> read = IO.liftAsync(env => s_bakes.GetOrAddAsync(key, static (_, producer) =>
            producer.Source.RunAsync(producer.Token).AsTask(), (Source: source, env.Token)).AsTask().WaitAsync(env.Token));
        return read.Bind(bake => bake.IsAvailable ? IO.pure(bake) : IO.lift(() => ignore(s_bakes.TryRemove(key))) >> read).OffMainThread;
    }

    // --- [STORAGE]

    internal static Fin<MaterialCache> Files => Store().Map(static folder => new MaterialCache(folder) { Share = Some(1d / 8d) });

    internal static Fin<string> Store() => Session.SettingsFolder.Map(static root => Path.Join(root.To(), "DesignMaterial"));

    internal static Fin<MaterialBake> Read(string text)
        => from bake in RhinoJson.Decoded(nameof(MaterialBake), () => JsonSerializer.Deserialize<MaterialBake>(text))
           from folder in Store()
           select bake with { Folder = folder };

    internal string Write() => JsonSerializer.Serialize(this);

    private static IO<MaterialBake> Stored(MaterialBake asked, UInt128 key, IO<MaterialMaps> maps)
        => from folder in IO.lift(Store)
           from manifest in IO.lift(FilePath.From(Path.Join(folder, $"{key.ToString("x32", CultureInfo.InvariantCulture)}.json")))
           from held in IO.lift(() => Conversions.Present(File.Exists(manifest.To()), manifest).Bind(static file => Read(File.ReadAllText(file.To())).ToOption()).Filter(static bake => bake.IsAvailable))
           from bake in held.Map(IO.pure).IfNone(() =>
               from source in maps
               from formed in (asked with { Folder = folder }).Formed(source)
               from written in FilePublication.Write(manifest, stream => IO.lift(() => JsonSerializer.Serialize(stream, formed)), durability: Durability.Atomic)
               from swept in MaterialTexture.Trim(manifest.Folder, [ImageFormat.Exr.Extension, ImageFormat.Png.Extension, Path.GetExtension(manifest.To())], formed.Pictures)
               select formed)
           select bake;

    internal bool IsAvailable => Slots.All(slot => !slot.Textured || IsPictured(slot));
    internal Seq<FilePath> Pictures => toSeq(Slots).Filter(IsPictured).Choose(slot => FilePath.From(Path.Join(Folder, slot.Picture)).ToOption()).Strict();

    private bool IsPictured(MaterialSlot slot) => slot.Textured && File.Exists(Path.Join(Folder, slot.Picture));

    internal IO<int> Unpack(Option<RhinoDoc> document)
        => document.Match(Some: doc => toSeq(Slots).Filter(slot => slot.Textured && !IsPictured(slot)).Strict().MapM(slot =>
            from file in IO.lift(FilePath.From(Path.Join(Folder, slot.Picture)))
            from found in IO.lift(() => Conversions.Present(Utilities.FindFile(doc, file.To(), unpackFromBitmapTableIfNecessary: true)).Filter(File.Exists)).OnMainThread
            from copied in found.Traverse(path => FilePublication.WritePath(file, staged => IO.lift(() => File.Copy(path, staged.To(), overwrite: true))).OffMainThread).As()
            select copied).Map(static rows => rows.Somes().Count), None: static () => IO.pure(0));

    // --- [SLOTS]

    private IO<MaterialBake> Formed(MaterialMaps maps)
        => from measured in IO.lift(() => Measured(maps))
           from slots in MaterialTexture.Roles.MapM(role => measured.Slotted(role, () => MaterialSampling.Evaluated(maps, role, measured.Spans, compact: true)))
           from lying in measured.Slotted(TextureType.Bump, () => MaterialSampling.OverDisplacement(maps))
           select measured with { Slots = [.. slots, lying with { OverDisplacement = true }] };

    private MaterialBake Measured(MaterialMaps maps) {
        Vector4 radius = Peak(MaterialProperty.SubsurfaceRadius);
        return this with {
            Relief = 2d * Peak(MaterialProperty.CoatHeight).X,
            Emission = double.Max(Peak(MaterialProperty.Emission).W, 1d),
            ScatteringRadius = double.Max(radius.X, double.Max(radius.Y, radius.Z)),
        };

        Vector4 Peak(MaterialProperty property) => maps.Range(property) switch { var range => Vector4.Max(Vector4.Abs(range.Least), Vector4.Abs(range.Most)) };
    }

    private IO<MaterialSlot> Slotted(TextureType role, Func<Fin<PixelFrame>> sampled)
        => from light in IO.lift(sampled)
           let mean = light.Mean
           let slot = new MaterialSlot(role, [mean.X, mean.Y, mean.Z], IsTextured(role, light)).Powered(1f / Gamma)
           from drawn in slot.Textured
               ? IO.lift(() => MaterialSampling.Encoded(light, TextureGamma)).Bind(pixels => Published(role, pixels)).Map(name => slot with { Picture = name })
               : IO.pure(slot)
           select drawn;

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
        bool raw = MaterialSampling.Floating(role) || (MaterialTexture.Colored(role) && TextureGamma is 1f);
        return from digest in IO.lift(() => Digest().Integer((int)role).Integer(pixels.Digest).GetCurrentHashAsUInt128())
               let name = $"{role}-{digest.ToString("x32", CultureInfo.InvariantCulture)}{(raw ? ImageFormat.Exr : ImageFormat.Png).Extension}"
               from file in IO.lift(FilePath.From(Path.Join(Folder, name)))
               from published in unless(IO.lift(() => File.Exists(file.To())), FilePublication.Write(file, stream => (raw switch {
                   true => (PictureFile)new PictureFile.Exr([new(None, pixels, ExrChannels.Rgb)], OutputDepth.Float32, ExrCompression.Zip, Multipart: false),
                   false => new PictureFile.Raster(pixels, ImageFormat.Png, OutputDepth.UInt16) { Alpha = false },
               }).Write(FileMetadata.Empty, stream), durability: Durability.Atomic)).As()
               select name;
    }

    private IO<PixelFrame> Picture(MaterialSlot slot) => PictureFile.Read(Path.Join(Folder, slot.Picture), values: true);

    internal IO<MaterialMaps> Maps(Seq<MaterialProperty> properties)
        => MaterialSampling.Restored(toSeq(Slots).Filter(static slot => !slot.OverDisplacement).Map(slot => slot.Powered(Gamma)).Strict(), slot => Picture(slot)
                .Bind(stored => IO.lift(() => (MaterialTexture.Colored(slot.Role) ? MaterialSampling.Recoded(stored, TextureGamma, 1f) : stored).Map(static pixels => Some(pixels)))).OffMainThread,
                Spans, properties)
            .Map(maps => maps with { Placement = new MapPlacement.Tile(Conversions.Present(Width > 0d, Width).Map(Meters)) });

    internal IO<Option<PixelExtent>> Extent
        => Pictures.Head.Traverse(static file => PictureFile.Open(file.To(), static image => image.Pixels(new()).Map(static pixels => pixels.Extent))).As();

    internal IO<MaterialBake> Coded((float Color, float Texture) gamma) {
        MaterialBake next = this with { Gamma = gamma.Color, TextureGamma = gamma.Texture };
        return gamma == (Gamma, TextureGamma) || !IsAvailable ? IO.pure(this)
            : toSeq(Slots).MapM(slot => slot.Powered(Gamma / gamma.Color) switch {
                { Textured: true } coded when TextureGamma != gamma.Texture && MaterialTexture.Colored(slot.Role) =>
                    from stored in Picture(slot)
                    from pixels in IO.lift(() => MaterialSampling.Recoded(stored, TextureGamma, gamma.Texture))
                    from name in next.Published(slot.Role, pixels)
                    select coded with { Picture = name },
                var coded => IO.pure(coded),
            }).Map(slots => next with { Slots = [.. slots] }).OffMainThread;
    }

    // --- [MATERIALS]

    private static UnitsNet.Length Meters(double value) => UnitsNet.Length.FromMeters(Quantities.Exact(value));

    internal Seq<MaterialSlot> SlotsFor(bool displacement) {
        bool raised = displacement && Slots.Any(static slot => slot is { Role: TextureType.PBR_Displacement, Textured: true });
        return toSeq(Slots).Filter(slot => slot.Role switch {
            TextureType.PBR_Displacement => displacement,
            TextureType.PBR_ClearcoatBump => !raised,
            TextureType.Bump => slot.OverDisplacement == raised,
            _ => true,
        }).Strict();
    }

    internal Fin<PhysicalMaterial> Surface(Seq<MaterialSlot> slots, TextureProjection projection, double scale, bool pictures = true) {
        Seq<(MaterialSlot Slot, bool Pictured)> rows = slots.Map(slot => (Slot: slot, Pictured: pictures && IsPictured(slot))).Strict();
        return rows.Filter(static row => row.Pictured).Traverse(row => FilePath.From(Path.Join(Folder, row.Slot.Picture))
                .Map(file => MaterialSampling.Sampled(row.Slot.Role, file, projection, Meters(Relief * scale), Meters(ScatteringRadius)))).As()
            .Map(textures => rows.Fold(new PhysicalMaterial { UseBaseColorAlpha = false, EmissionMultiplier = Emission, Textures = textures }, (held, row) => {
                float share = (row.Slot.Role, row.Pictured) switch {
                    (TextureType.PBR_SubsurfaceScatteringRadius, true) => 0f,
                    (TextureType.PBR_SubsurfaceScatteringRadius, false) => (float)ScatteringRadius,
                    _ => 1f,
                };
                Vector3 color = row.Slot.Rgb * share;
                return held.With(row.Slot.Role, new Color4f(color.X, color.Y, color.Z, 1f));
            }));
    }

    private Fin<PhysicalMaterial> Surface(MaterialFinish finish, bool pictures = true) => Surface(SlotsFor(finish.Displacement), finish.Projected(Meters(Width)), finish.Scale, pictures);

    internal Fin<Unit> Written(Material simulation, RhinoDoc? doc, MaterialFinish finish, bool pictures = true)
        => Surface(finish, pictures).Bind(surface => surface.Simulate(simulation, doc));

    internal IO<RenderMaterial> Physical(RhinoDoc doc, MaterialFinish finish, Option<string> name = default)
        => IO.lift(() => Surface(finish)).Bind(surface =>
            Scopes.Transfer(surface.Create(doc, name || Some(finish.Title)), material =>
                from sized in IO.lift(() => ignore(material.DefaultPreviewSize = Quantities.As(finish.Width, doc.ModelUnits)))
                from remembered in Contents.Edit(material, DesignMaterial.Remember(finish))
                select material)).OnMainThread;

    internal IO<Unit> Displace(RhinoDoc doc, MaterialFinish finish, Seq<Guid> objects)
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
}

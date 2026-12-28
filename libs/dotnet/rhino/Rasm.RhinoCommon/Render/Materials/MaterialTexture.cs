using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Render.Content;
using Rasm.Storage.Files;
using Rhino;
using Rhino.DocObjects;
using Rhino.Render;
using Rhino.Render.ChildSlotNames;

namespace Rasm.RhinoCommon.Render.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record MaterialTexture(TextureType Role, ContentSource Source) {
    private const string LinearField = "treat-as-linear";
    private const string AlphaField = "use-alpha-channel";

    public static Seq<TextureType> Roles { get; } = [
        TextureType.PBR_BaseColor, TextureType.PBR_Metallic, TextureType.PBR_Roughness, TextureType.PBR_Specular, TextureType.PBR_SpecularTint,
        TextureType.PBR_Anisotropic, TextureType.PBR_Anisotropic_Rotation, TextureType.PBR_Sheen, TextureType.PBR_SheenTint,
        TextureType.PBR_Clearcoat, TextureType.PBR_ClearcoatRoughness, TextureType.PBR_ClearcoatBump,
        TextureType.PBR_Subsurface, TextureType.PBR_SubsurfaceScattering, TextureType.PBR_SubsurfaceScatteringRadius,
        TextureType.PBR_Emission, TextureType.PBR_AmbientOcclusion, TextureType.PBR_Alpha,
        TextureType.Opacity, TextureType.PBR_OpacityIor, TextureType.PBR_OpacityRoughness, TextureType.Bump, TextureType.PBR_Displacement,
    ];

    public static bool Colored(TextureType role) => role is TextureType.PBR_BaseColor or TextureType.PBR_SubsurfaceScattering or TextureType.PBR_Emission;

    public Option<Either<double, UnitsNet.Length>> Amount { get; init; }
    public bool Enabled { get; init; } = true;
    public Seq<Step<RenderContent>> Edits { get; init; }
    public Option<TextureProjection> Projection { get; init; }
    public Option<bool> Linear { get; init; }
    public Option<bool> UseAlpha { get; init; }
    public bool IsNormalMap { get; init; }
    public Option<FilePath> File {
        get => Optional(Source as ContentSource.Image).Map(static image => image.File) || field.Filter(_ => Source is ContentSource.Xml);
        private init;
    }

    // --- [IMAGES]

    public static IO<Seq<MaterialTexture>> Images(RhinoDoc doc, Seq<(TextureType Role, FilePath File)> files)
        => Scopes.Acquired(Create(doc, new ContentSource.Type(ContentUuids.PhysicallyBasedMaterialType),
            files.Map(static row => Image(row.Role, row.File)))).Bind(material => Read(material, toHashMap(files))).Bracket().OnMainThread;

    public static MaterialTexture Image(TextureType role, FilePath file) => new(role, new ContentSource.Image(file)) {
        Linear = Some(!Colored(role) || file.Extension.Exists(static held => held.Name.ToUpperInvariant() is "EXR" or "HDR")),
        UseAlpha = Some(role is TextureType.PBR_BaseColor),
    };

    public MaterialTexture WithImage(FilePath file) => File switch {
        var held when held == Some(file) => this,
        { IsSome: true } when Source is ContentSource.Xml => this with { File = Some(file), IsNormalMap = false },
        { IsSome: true } => this with { Source = new ContentSource.Image(file), IsNormalMap = false },
        { IsSome: false } => Image(Role, file) with { Projection = Projection, Amount = Amount, Enabled = Enabled, Edits = Edits },
    };

    public IO<RenderTexture> Texture(RhinoDoc doc, Option<string> name = default)
        => Scopes.Transfer(Contents.Create(doc, Source, name), content =>
            from texture in IO.lift(() => Conversions.Cast<RenderTexture>(content, Source))
            from edited in Contents.Edit(texture, Settings())
            select texture).OnMainThread;

    public static IO<RenderMaterial> Create(RhinoDoc doc, ContentSource source, Seq<MaterialTexture> textures, Option<string> name = default)
        => Scopes.Transfer(Contents.Create(doc, source, name), content =>
            from material in IO.lift(() => Conversions.Cast<RenderMaterial>(content, source))
            from edited in Contents.Edit(material, textures.Map(static texture => texture.Applied))
            select material).OnMainThread;

    // --- [SLOTS]

    internal static Option<string> Slot(RenderMaterial material, TextureType role)
        => Conversions.Present(material.TypeId == ContentUuids.PhysicallyBasedMaterialType
            ? PhysicallyBased.FromTextureType(role) : material.TextureChildSlotName(RenderMaterial.SlotFromTextureType(role)));

    internal static IO<Seq<MaterialTexture>> Read(RenderMaterial material, HashMap<TextureType, FilePath> images = default)
        => IO.lift(() => Roles.Choose(role => {
            string slot = PhysicallyBased.FromTextureType(role);
            return Optional(material.FindChild(slot) as RenderTexture).Map(texture => {
                double amount = material.ChildSlotAmount(slot) / 100d;
                ContentSource source = images.Find(role).Map<ContentSource>(static file => new ContentSource.Image(file)).IfNone(() => new ContentSource.Xml(texture.Xml));
                return new MaterialTexture(role, source) {
                    Amount = Some<Either<double, UnitsNet.Length>>(role switch {
                        TextureType.PBR_Displacement or TextureType.PBR_SubsurfaceScatteringRadius => Quantities.From(amount, material.ModelUnits),
                        _ => amount,
                    }),
                    Enabled = material.ChildSlotOn(slot),
                    File = Conversions.Present(texture.Filename).Bind(static path => FilePath.From(path).ToOption()),
                    Projection = Some(TextureProjection.Read(texture)),
                    IsNormalMap = role is TextureType.Bump or TextureType.PBR_ClearcoatBump && texture.IsNormalMap(),
                    Linear = Conversions.Present(texture.Fields.TryGetValue(LinearField, out bool linear), linear),
                    UseAlpha = Conversions.Present(texture.Fields.TryGetValue(AlphaField, out bool alpha), alpha),
                };
            });
        }).Strict());

    public Step<RenderContent> Applied => Edited(None);

    internal Step<RenderContent> Edited(Option<MaterialTexture> previous)
        => Step.Then<RenderContent>(target =>
            from material in IO.lift(() => Conversions.Cast<RenderMaterial>(target, Role))
            from slot in IO.lift(() => Slot(material, Role).ToFin(Fault.Of(RhinoReason.Unsupported, (material.TypeId, Role))))
            let context = Contents.Context(material)
            let current = Optional(material.FindChild(slot) as RenderTexture).Filter(texture =>
                (Source is ContentSource.Image && (texture.TypeId == ContentUuids.BitmapTextureType || texture.TypeId == ContentUuids.SimpleBitmapTextureType))
                || (Source is ContentSource.Xml xml && (previous.Exists(held => held.Source == Source) || string.Equals(texture.Xml, xml.Text, StringComparison.Ordinal))))
            let held = previous.Filter(_ => current.IsSome)
            let edits = Settings(held)
            from applied in current.Match(
                Some: child => edits.IsEmpty ? IO.pure(target) : Contents.Changed(child, context, edits),
                None: () => Contents.Child(Source, slot, edits).Run(target))
            from amount in Amount.Filter(value => !held.Exists(texture => texture.Amount == Some(value))).Traverse(value => IO.lift(() =>
                material.SetChildSlotAmount(slot, 100d * value.IfRight(length => Quantities.As(length, material.ModelUnits)), context))).As()
            from enabled in unless(held.Exists(texture => texture.Enabled == Enabled), IO.lift(() =>
                material.SetChildSlotOn(slot, Enabled, context))).As()
            select target);

    private Seq<Step<RenderContent>> Settings(Option<MaterialTexture> previous = default) {
        return [
            .. Changed(static map => map.File).Map(static file =>
                Step.Set<RenderContent, string>(static image => image.Filename, static (image, path) => image.Filename = path, file.To())),
            .. Changed(static map => map.Linear).Map(static value => Step.Of<RenderContent>(image => image.SetParameter(LinearField, value))),
            .. Changed(static map => map.UseAlpha).Map(static value => Step.Of<RenderContent>(image => image.SetParameter(AlphaField, value))),
            .. Changed(static map => map.Projection).Map(static projection => projection.Applied),
            .. Edits,
        ];

        Seq<T> Changed<T>(Func<MaterialTexture, Option<T>> read) => read(this).Filter(value => previous.Bind(read) != Some(value)).ToSeq();
    }
}

using System.ComponentModel;
using System.Drawing;
using Rasm.RhinoCommon.Bindings;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.Units;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.FileIO;
using Rhino.Render;
using Rhino.Render.ChangeQueue;
using Rhino.Render.ChildSlotNames;
using Rhino.Render.CustomRenderMeshes;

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

    [Description("Keeps the newest pictures within a share of the free space. An open model or the caller can hold a picture beyond that limit. Only files named by a 128-bit digest, optionally after a texture role, take part")]
    public static IO<Unit> Trim(FolderPath folder, Seq<string> extensions, Seq<FilePath> pending, double share = 1d / 8d)
        => (from room in folder.FreeBytes
            from files in IO.lift(() => toSeq(new DirectoryInfo(folder.To()).EnumerateFiles()
                .Where(file => extensions.Exists(extension => string.Equals(extension, file.Extension, StringComparison.OrdinalIgnoreCase)) && Numbered(Path.GetFileNameWithoutExtension(file.Name)))
                .OrderBy(static file => file.LastWriteTimeUtc)).Strict()).OffMainThread
            let over = files.Sum(static file => file.Length) - room * share
            from swept in when(over > 0d,
                from shown in IO.lift(() => (Conversions.Rows(RhinoDoc.OpenDocuments(includeHeadless: true)).Bind(RenderCheck.Pictures)
                    + pending.Map(static file => file.To())).Map(static path => Path.GetFileName(path)).ToFrozenSet(StringComparer.OrdinalIgnoreCase)).OnMainThread
                let free = files.Filter(file => !shown.Contains(file.Name)).Strict()
                from removed in IO.lift(() => free.Zip(free.Scan(0L, static (sum, file) => sum + file.Length), static (file, before) => (file, before))
                    .TakeWhile(row => row.before < over).Iter(static row => row.file.Delete())).OffMainThread
                select unit).As()
            select unit) | @catch(static error => error.HasException<IOException>(), static error => IO.lift(() => Session.Failed(error, nameof(Trim))));

    private static bool Numbered(string stem) => stem.Split('-') switch {
        [var digest] => Number(digest),
        [var role, var digest] => Enum.TryParse(role, out TextureType type) && Enum.IsDefined(type) && Number(digest),
        _ => false,
    };

    private static bool Number(string digest) => digest.Length is 32 && digest.All(char.IsAsciiHexDigit);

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

    internal Fin<Unit> Simulate(Rhino.DocObjects.PhysicallyBasedMaterial surface, RhinoDoc? doc, LengthUnit units)
        => File.Filter(_ => Enabled).Traverse(file => {
            using SimulatedTexture placement = new(doc) { Filename = file.To() };
            _ = Projection.Iter(pose => pose.Place(placement, LengthUnit.Scale(in units, in LengthUnit.Meters)));
            using Texture picture = placement.Texture();
            (picture.Enabled, picture.TextureType, picture.TreatAsLinear, picture.ApplyUvwTransform) = (true, Role, Linear.IfNone(!Colored(Role)), true);
            picture.SetAlphaBlendValues(Amount.Map(held => held.IfRight(length => Quantities.As(length, units))).IfNone(1d), 1d, 0d, 0d, 0d);
            return Fault.Unless(surface.SetTexture(picture, Role), RhinoReason.Declined, Role);
        }).As().Map(static _ => unit);

    // --- [SLOTS]

    public static Option<string> Slot(RenderMaterial material, TextureType role)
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

public enum BakeSide { Back, Front }

[Description("Rhino's own bake of the textures an object wears into one picture for a slot, laid out as its texture coordinates are")]
public sealed record TextureBake(RhinoObject Owner, Size Size) {
    [Description("Instances around the object, the outermost first, for a piece of a block")]
    public Seq<InstanceObject> Ancestry { get; init; }

    [Description("Omit for what the object wears")]
    public Option<RenderMaterial> Material { get; init; }

    public BakeSide Side { get; init; } = BakeSide.Front;
    public bool Asynchronous { get; init; }
    public bool AllowCancel { get; init; }

    [Description("Sides a renderer has to bake before it can show the object, as it lacks these ways of drawing a texture")]
    public unsafe IO<Seq<BakeSide>> Needed(ChangeQueue.BakingFunctions functions, Guid renderer)
        => IO.lift(() => Native.Value<rhino_bake_need>(this, need => Pinned(surface => RenderNative.rhino_texture_bake_need_read(&surface, (uint)functions, renderer, need)), this))
            .Map(static Seq<BakeSide> (need) => (need.needed, need.double_sided) switch {
                (false, _) => [],
                (true, false) => [BakeSide.Front],
                (true, true) => [BakeSide.Front, BakeSide.Back],
            }).OnMainThread;

    [Description("The picture, or none where Rhino goes on baking it by itself. A person who stops it cancels this")]
    public unsafe IO<Option<FilePath>> Run(TextureType channel)
        => IO.lift(() => Native.Rows<rhino_bake_state, rhino_text, string>(this, Native.Text, (state, rows) => Pinned(surface => {
            rhino_bake_request request = new() {
                surface = surface, channel = (uint)channel, width = Size.Width, height = Size.Height, front = Side is BakeSide.Front,
                asynchronous = Asynchronous, allow_cancel = AllowCancel,
            };
            return RenderNative.rhino_texture_bake(&request, rows, state);
        }), this).Bind(Fin<Option<FilePath>> (result) => result switch {
            (rhino_bake_state.written, [var name]) => FilePath.From(name).Map(static path => Some(path)),
            (rhino_bake_state.written, _) => Fault.Of(RhinoReason.Missing, (Owner.Id, channel)),
            (rhino_bake_state.submitted, _) => Option<FilePath>.None,
            (rhino_bake_state.canceled, _) => Errors.Cancelled,
        })).OnMainThread;

    private unsafe rhino_status Pinned(Func<rhino_bake_surface, rhino_status> work) {
        uint[] parents = [.. Ancestry.Map(static instance => instance.RuntimeSerialNumber)];
        fixed (uint* held = parents) {
            return work(new rhino_bake_surface {
                ancestors = held,
                material = (CRhRdkContent*)Material.Map(static material => material.CppPointer).IfNone(nint.Zero),
                ancestor_count = (nuint)parents.Length,
                document = Owner.Document?.RuntimeSerialNumber ?? 0,
                @object = Owner.RuntimeSerialNumber,
            });
        }
    }
}

public sealed record TextureDisplacement(int Channel, UnitsNet.Length Black, UnitsNet.Length White) {
    public bool Enabled { get; init; } = true;
    public Option<int> InitialQuality { get; init; }
    public Option<int> RefineSteps { get; init; }
    public Option<double> RefineSensitivity { get; init; }
    public Option<int> FinalMaxFaces { get; init; }
    public Option<int> Fairing { get; init; }
    public Option<UnitsNet.Angle> PostWeldAngle { get; init; }
    public Option<int> MeshMemoryLimit { get; init; }

    public IO<Unit> Assign(RhinoDoc doc, RenderTexture texture, Seq<Guid> objects)
        => objects.IsEmpty switch {
            true => IO.fail<Unit>(Fault.Of(RhinoReason.Missing, nameof(RhinoObject))),
            false => Commits.Commit(doc, texture.Name, Contents.Attach(doc, texture) >> objects.Distinct().Strict().IterM(owner => {
                Seq<(string Name, object Value)> parameters = [
                    ("texture", texture.Id), ("channel", Channel),
                    ("black-point", Quantities.As(Black, doc.ModelUnits)), ("white-point", Quantities.As(White, doc.ModelUnits)),
                    .. Stated("sweep-pitch", InitialQuality), .. Stated("refine-steps", RefineSteps), .. Stated("refine-sensitivity", RefineSensitivity),
                    .. Stated("face-count-limit", FinalMaxFaces), .. Stated("face-count-limit-enabled", FinalMaxFaces.Map(static _ => true)),
                    .. Stated("fairing-amount", Fairing), .. Stated("fairing-enabled", Fairing.Map(static _ => true)),
                    .. Stated("post-weld-angle", PostWeldAngle.Map(static angle => angle.Degrees.ToDouble())), .. Stated("mesh-memory-limit", MeshMemoryLimit),
                    ("on", Enabled),
                ];
                return parameters.IterM(parameter => Calls.Of(() => doc.Objects.FindId(owner)).Bind(found =>
                    found.WriteParameter(MeshProviderIds.Displacement, parameter.Name, parameter.Value)));
            })).Map(static _ => unit).OnMainThread,
        };

    private static Seq<(string Name, object Value)> Stated<T>(string name, Option<T> value) where T : struct => value.Map(held => (name, (object)held)).ToSeq();

    public IO<Unit> Write(File3dmObject owner, Guid texture, LengthUnit units, Seq<int> faces = default)
        => IO.lift(() => {
            File3dmMeshModifiers modifiers = owner.Attributes.File3dmMeshModifiers;
            File3dmDisplacement modifier = modifiers.Displacement ?? modifiers.CreateDisplacement();
            double black = Quantities.As(Black, units);
            double white = Quantities.As(White, units);
            return faces switch {
                [] => Whole(),
                _ => Faces(toHashSet(modifier.GetSubItemFaceIndexes())),
            };

            Fin<Unit> Whole() {
                modifier.TextureId = texture;
                modifier.MappingChannel = Channel;
                modifier.BlackPoint = black;
                modifier.WhitePoint = white;
                _ = InitialQuality.Iter(value => modifier.InitialQuality = value);
                _ = RefineSteps.Iter(value => modifier.RefineSteps = value);
                _ = RefineSensitivity.Iter(value => modifier.RefineSensitivity = value);
                _ = FinalMaxFaces.Iter(value => (modifier.FinalMaxFaces, modifier.FinalMaxFacesOn) = (value, true));
                _ = Fairing.Iter(value => (modifier.Fairing, modifier.FairingOn) = (value, true));
                _ = PostWeldAngle.Iter(value => modifier.PostWeldAngle = value.Degrees.ToDouble());
                _ = MeshMemoryLimit.Iter(value => modifier.MeshMemoryLimit = value);
                modifier.On = Enabled;
                return unit;
            }

            Fin<Unit> Faces(HashSet<int> assigned) => faces.Distinct().Traverse(face => assigned.Contains(face)
                ? Updated(face)
                : Fault.Unless(modifier.AddSubItem(face, Enabled, texture, Channel, black, white), RhinoReason.Declined, face)).As().Map(static _ => unit);

            Fin<Unit> Updated(int face) {
                modifier.SetSubItemTexture(face, texture);
                modifier.SetSubItemMappingChannel(face, Channel);
                modifier.SetSubItemBlackPoint(face, black);
                modifier.SetSubItemWhitePoint(face, white);
                modifier.SetSubItemOn(face, Enabled);
                return unit;
            }
        });
}

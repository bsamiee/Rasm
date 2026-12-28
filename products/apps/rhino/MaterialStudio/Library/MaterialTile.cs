using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Materials;
using Rasm.Materials.Designs;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Display.Drawing;
using Rasm.RhinoCommon.Documents.Settings;
using Rasm.RhinoCommon.Materials;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.Skia.Controls.Images;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Render;
using SkiaSharp;

namespace MaterialStudio.Library;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record MaterialTile(Key Key, string Name, string Source, object Content) {
    private const int LookPixels = 512;

    internal static Seq<MaterialTile> Stock { get; } = MaterialListing.Current.Materials.Filter(static material => material.Role == Some(MaterialRole.Substance)).Map(Of).Strict();

    public Seq<string> Terms { get; init; }
    public Option<MaterialEntry> Entry { get; init; }
    public Option<PresetEntry<SavedDesign>> Kept { get; init; }
    public Option<PictureAppearance> Given { get; init; }
    public bool IsListed { get; init; }
    public bool IsLaid { get; init; }

    private Option<Fin<(PhysicalMaterial Surface, uint Hash)>> Physical { get; init; }
    private Guid Id { get; init; } = Guid.NewGuid();
    private Option<Lazy<Fin<MaterialDesign>>> Read { get; init; }

    public bool Equals(MaterialTile? other)
        => ReferenceEquals(this, other) || (other is not null && Key == other.Key && Entry == other.Entry && object.Equals(Content, other.Content)
            && string.Equals(Name, other.Name, StringComparison.Ordinal) && string.Equals(Source, other.Source, StringComparison.Ordinal));

    public override int GetHashCode() => HashCode.Combine(Key, Content);

    // --- [SOURCES]

    internal static MaterialTile Of(MaterialEntry entry)
        => new(entry.Key, entry.Name, "In this model", entry.Finish.Match<object>(Some: static finish => finish.Design, None: () => (entry.Id, entry.Hash))) {
            Terms = [entry.Kind, entry.Tags], Entry = Some(entry), Read = entry.Finish.Map(static finish => new Lazy<Fin<MaterialDesign>>(() => finish.Design)),
        };

    internal static IO<MaterialTile> Of(RhinoDoc doc, PresetEntry<SavedDesign> preset)
        => preset.Value.ToOption().Filter(static saved => saved.IsPhysical).Traverse(saved => SavedDesigns.Opened(doc, preset, saved).Map(static held => Fin.Succ(held))
                | @catch(static error => !error.IsCancellation, static error => IO.pure(Fin.Fail<(PhysicalMaterial Surface, uint Hash)>(error)))).As()
            .Map(physical => new MaterialTile(Item.KeyOf(preset.Id), preset.Name, SavedDesigns.Source(preset), (preset.Id, preset.Value.Map(static saved => saved.Text).IfFail(static error => error.Message))) {
                Terms = [SavedDesigns.Source(preset)], Kept = Some(preset), Id = preset.Id, Physical = physical,
                Read = physical.IsSome ? None : Some(new Lazy<Fin<MaterialDesign>>(() => SavedDesigns.Read(preset))),
            });

    private static MaterialTile Of(ListedMaterial material)
        => new(KeyOf(material), material.Title, $"Library: {material.Kind.IfNone("Several Layers")}", KeyOf(material)) {
            Terms = material.Kind.ToSeq() + material.Terms + material.Source.ToSeq(), Given = material.Appearance, IsListed = true, Read = Some(new Lazy<Fin<MaterialDesign>>(() => material.Open())),
        };

    internal static Key KeyOf(ListedMaterial material) => new Key.Named(material.Name);

    internal static MaterialTile Laid(Key body, string title, string source, object content, Seq<string> layers, Func<Fin<MaterialDesign>> made)
        => new(layers.Fold(body, static (key, layer) => new Key.Named(layer).Under(key)), string.Join(", ", title.Cons(layers)), source, content) {
            Terms = layers, IsLaid = true, Read = Some(new Lazy<Fin<MaterialDesign>>(made)),
        };

    // --- [READS]

    internal bool IsDesign => Read.IsSome;

    internal Fin<MaterialDesign> Design => Read.ToFin(Fault.Of(RhinoReason.Unsupported, Name)).Bind(static read => read.Value);

    internal bool Keeps => IsDesign || Physical.IsSome || Entry.Exists(static entry => entry.Editable);

    internal Fin<Subject> Offered
        => (Entry, Physical) switch {
            ( { IsSome: true } entry, _) => entry.Map<Subject>(static held => new Subject.Stored(held.Id)).ToFin(Fault.Of(RhinoReason.Missing, Name)),
            (_, { IsSome: true } physical) => physical.ToFin(Fault.Of(RhinoReason.Missing, Name)).Bind(identity).Map<Subject>(held => new Subject.Draft(Id, held.Surface, Some(Name)) { Hash = Some(held.Hash) }),
            _ => Design.Map<Subject>(design => new Subject.Draft(Id, new MaterialFinish(design), Some(Name))),
        };

    internal IO<MaterialAppearance> Appearance(RhinoDoc doc)
        => Entry.Filter(_ => !IsDesign).Match(
            Some: entry => entry.Content(doc).Bind(MaterialAppearance.Read).OnMainThread,
            None: () => IO.lift(() => Physical.Match(
                Some: static held => held.Map<MaterialAppearance>(static read => read.Surface),
                None: () => Design.Map<MaterialAppearance>(static design => new MaterialFinish(design)))));

    internal bool IsAmong(Option<HashSet<Guid>> worn) => worn.ForAll(ids => Entry.ForAll(entry => ids.Contains(entry.Id)));

    // --- [LOOKS]

    private Option<SavedDesign> Earlier => Kept.Bind(static preset => preset.Value.ToOption());

    internal IO<PictureAppearance> Look(RhinoDoc doc)
        => (IsDesign ? Sample(doc).Bind(static sample => Measured(sample.Picture, Some(sample.Width))) : Surface(doc)).OffMainThread;

    internal IO<(Option<PictureAppearance> Look, Option<string> Picture)> Seen(RhinoDoc doc)
        => Earlier.Filter(static saved => saved.Picture.IsSome).Map(static saved => IO.pure((saved.Look, saved.Picture))).IfNone(() => (IsDesign, DesignMaterial.Forming.IsSucc) switch {
            (true, true) => (from sample in Sample(doc)
                             from look in Measured(sample.Picture, Some(sample.Width))
                             from picture in SavedDesigns.Encoded(sample.Picture)
                             select (Some(look), Some(picture))).OffMainThread,
            (true, false) => IO.pure((Earlier.Bind(static saved => saved.Look) || Given, Option<string>.None)),
            (false, _) => Look(doc).Map(static look => (Some(look), Option<string>.None)),
        });

    private IO<(PixelFrame Picture, UnitsNet.Length Width)> Sample(RhinoDoc doc)
        => from design in IO.lift(() => Design)
           from extent in IO.lift(PixelExtent.Validated(LookPixels, LookPixels))
           from picture in new DesignPicture(design.Width, extent).Draw(design, Some(doc))
           select (picture, design.Width);

    private static IO<PictureAppearance> Measured(PixelFrame picture, Option<UnitsNet.Length> width)
        => IO.lift(() => PictureAppearance.Measured(picture, PictureRegion.Whole(picture.Size) with { Width = width }));

    private IO<PictureAppearance> Surface(RhinoDoc doc)
        => from surface in Appearance(doc)
           from look in surface switch {
               PhysicalMaterial physical => physical.Textures.Find(static map => map is { Role: TextureType.PBR_BaseColor, Enabled: true }).Bind(static map => map.File).Match(
                   Some: file => PictureFile.Read(file.To()).Bind(picture => Measured(picture, physical.Repeat)),
                   None: () => IO.pure(Plain(physical.BaseColor))),
               StoredMaterial { Content: var content } => use(() => content.ToMaterial(RenderTexture.TextureGeneration.Skip))
                   .Map(static simulation => Plain(new Color4f(simulation.DiffuseColor))).Bracket().OnMainThread,
               _ => IO.fail<PictureAppearance>(Fault.Of(RhinoReason.Unsupported, Name)),
           }
           select look;

    private static PictureAppearance Plain(Color4f color) => PictureAppearance.Of(Palette.Of(RhinoTheme.ToUnicolour(color)));

    // --- [PICTURES]

    internal ItemPicture.Live Picture(StudioState state)
        => (Entry.Bind(entry => Picture(state, new Candidate { Entry = Entry, Appearance = entry.Finish.Map<MaterialAppearance>(static finish => finish) }))
            || Physical.Bind(static held => held.ToOption()).Map(held => Previewed(Content, Contents.Pending(held.Surface.Create(state.Document))))).IfNone(() =>
            new ItemPicture.Live((Content, state.Bench.Gallery.Width, state.Bench.Gallery.Lighting, state.Bench.Revision), (size, show) => Earlier.Bind(static saved => saved.Picture).Filter(static _ => DesignMaterial.Forming.IsFail)
                .Map(static picture => IO.lift(() => SavedDesigns.Decoded(picture))).IfNone(() => IO.lift(() => Design).Bind(design => Drawn(state, design, size, show)))));

    internal static Option<ItemPicture.Live> Picture(StudioState state, Candidate candidate)
        => candidate.Finish.Filter(_ => candidate.Entry.IsNone || DesignMaterial.Forming.IsSucc).Map(finish => new ItemPicture.Live(
                (finish.Design, state.Bench.Gallery.Width, state.Bench.Gallery.Lighting, candidate.Entry.Map(static entry => entry.Hash), state.Bench.Revision),
                (size, show) => Drawn(state, finish.Design, size, show, Conversions.Present(candidate.Appearance == state.Appearance, state.Identity))))
            || candidate.Entry.Map(entry => Previewed((entry.Id, entry.Hash), entry.Content(state.Document)));

    private static ItemPicture.Live Previewed(object identity, IO<RenderMaterial> material)
        => new(identity, size => (from content in material
                                  from image in Scopes.Acquired(new ContentPreview(new(size.Width, size.Height)) { Quality = Utilities.PreviewQuality.None }.Image(content))
                                  from picture in BitmapImages.Of(image)
                                  select picture).Bracket().OnMainThread);

    private static IO<SKImage> Drawn(StudioState state, MaterialDesign design, SKSizeI size, Func<SKImage, IO<Unit>> show, Option<Key> edited = default)
        => from extent in IO.lift(PixelExtent.Validated(size.Width, size.Height))
           from picture in new DesignPicture(state.Bench.Gallery.Width, extent) {
               Lighting = state.Bench.Gallery.Lighting,
               Subject = edited.Map<object>(key => (state.Document.RuntimeSerialNumber, key, extent)),
               Shown = sample => IO.lift(() => MaterialSampling.Shown(sample)).Bind(show),
           }.Draw(design, Some(state.Document))
           from shown in IO.lift(() => MaterialSampling.Shown(picture)).OffMainThread
           select shown;
}

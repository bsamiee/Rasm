using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Materials;
using Rasm.Materials.Designs;
using Rasm.RhinoCommon.Display.Drawing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.RhinoCommon.Settings;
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

    internal static Seq<MaterialTile> Stock { get; } = MaterialCandidate.Of(MaterialListing.Current).Filter(static material => material.Role == Some(material_role.substance)).Map(Of).Strict();

    public Seq<string> Terms { get; init; }
    public Option<MaterialEntry> Entry { get; init; }
    public Option<Rasm.RhinoCommon.Settings.Preset<SavedDesign>> Kept { get; init; }
    public Option<Appearance> Given { get; init; }
    public bool IsListed { get; init; }
    public bool IsLaid { get; init; }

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

    internal static MaterialTile Of(Rasm.RhinoCommon.Settings.Preset<SavedDesign> preset)
        => new(Item.KeyOf(preset.Id), preset.Name, SavedDesigns.Source(preset), (preset.Id, preset.Value.Map(static saved => saved.Text).IfFail(static error => error.Message))) {
            Terms = [SavedDesigns.Source(preset)], Kept = Some(preset), Id = preset.Id, Read = Some(new Lazy<Fin<MaterialDesign>>(() => SavedDesigns.Read(preset))),
        };

    private static MaterialTile Of(MaterialCandidate material) {
        (string shelf, Seq<string> terms) = material switch {
            MaterialCandidate.Preset { Record.Title: var title, Look: { Synonyms: var synonyms, Source: var source } } => (title, title.Cons(synonyms + source.ToSeq())),
            MaterialCandidate.Chain { Stages: { Synonyms: var synonyms, Source: var source } } => ("Several Layers", synonyms + source.ToSeq()),
            MaterialCandidate.Own { Title: var title, Terms: var own } => (title, own),
        };
        return new(KeyOf(material), material.Title, $"Library: {shelf}", KeyOf(material)) {
            Terms = terms, Given = material.Appearance, IsListed = true, Read = Some(new Lazy<Fin<MaterialDesign>>(() => material.Open())),
        };
    }

    internal static Key KeyOf(MaterialCandidate material)
        => material switch {
            MaterialCandidate.Own { Id: var id } => new Key.Named(id),
            MaterialCandidate.Preset { Record.Name: var record, Look.Name: var look } => new Key.Named(look).Under(new Key.Named(record)),
            MaterialCandidate.Chain { Name: var chain } => new Key.Named(chain),
        };

    internal static MaterialTile Laid(Key body, string title, string source, object content, Seq<string> layers, Func<Fin<MaterialDesign>> made)
        => new(layers.Fold(body, static (key, layer) => new Key.Named(layer).Under(key)), string.Join(", ", title.Cons(layers)), source, content) {
            Terms = layers, IsLaid = true, Read = Some(new Lazy<Fin<MaterialDesign>>(made)),
        };

    // --- [READS]

    internal bool IsDesign => Read.IsSome;

    internal Fin<MaterialDesign> Design => Read.ToFin(Fault.Of(RhinoReason.Unsupported, Name)).Bind(static read => read.Value);

    internal Fin<Subject> Offered
        => Entry.Match<Fin<Subject>>(
            Some: static entry => new Subject.Stored(entry.Id),
            None: () => Design.Map<Subject>(design => new Subject.Draft(Id, new MaterialFinish(design), Some(Name))));

    internal bool IsAmong(Option<HashSet<Guid>> worn) => worn.ForAll(ids => Entry.ForAll(entry => ids.Contains(entry.Id)));

    // --- [LOOKS]

    private Option<SavedDesign> Earlier => Kept.Bind(static preset => preset.Value.ToOption());

    internal IO<Appearance> Look(RhinoDoc doc)
        => MaterialBake.InBackground(Entry.Filter(_ => !IsDesign).Match(
            Some: entry => Surface(doc, entry),
            None: () => Sample(doc).Bind(static sample => Measured(sample.Picture, Some(sample.Width)))));

    internal IO<(Option<Appearance> Look, Option<string> Picture)> Seen(RhinoDoc doc)
        => Earlier.Filter(static saved => saved.Picture.IsSome).Map(static saved => IO.pure((saved.Look, saved.Picture))).IfNone(() => DesignMaterial.Forming.IsSucc
            ? MaterialBake.InBackground(from sample in Sample(doc)
                                        from look in Measured(sample.Picture, Some(sample.Width))
                                        from picture in SavedDesigns.Encoded(sample.Picture)
                                        select (Some(look), Some(picture)))
            : IO.pure((Earlier.Bind(static saved => saved.Look) || Given, Option<string>.None)));

    private IO<(PixelFrame Picture, UnitsNet.Length Width)> Sample(RhinoDoc doc)
        => from design in IO.lift(() => Design)
           from resolved in DesignMaterial.Resolve(design, doc)
           from extent in IO.lift(PixelExtent.Validated(LookPixels, LookPixels))
           from picture in Lit(resolved, new DesignPicture(resolved.Width, extent))
           select (picture, resolved.Width);

    private static IO<PixelFrame> Lit(MaterialDesign design, DesignPicture asked)
        => from forming in IO.lift(static () => DesignMaterial.Forming)
           from drawn in forming.Picture(design, asked)
           from picture in IO.lift(drawn.ToFin(Errors.Cancelled))
           select picture;

    private static IO<Appearance> Measured(PixelFrame picture, Option<UnitsNet.Length> width)
        => IO.lift(() => Appearance.Measured(picture, PictureRegion.Whole(picture.Size) with { Width = width }));

    private static IO<Appearance> Surface(RhinoDoc doc, MaterialEntry entry)
        => from content in entry.Content(doc)
           from surface in MaterialAppearance.Read(content)
           from look in surface switch {
               PhysicalMaterial physical => physical.Textures.Find(static map => map is { Role: TextureType.PBR_BaseColor, Enabled: true }).Bind(static map => map.File).Match(
                   Some: file => Rasm.Imaging.Files.ImageFile.Read(file.To()).Bind(picture => Measured(picture, physical.Repeat)),
                   None: () => IO.pure(Plain(physical.BaseColor))),
               _ => use(() => content.ToMaterial(RenderTexture.TextureGeneration.Skip)).Map(static simulation => Plain(new Color4f(simulation.DiffuseColor))).Bracket().OnMainThread,
           }
           select look;

    private static Appearance Plain(Color4f color) => Appearance.Of(Palette.Of(RhinoTheme.ToUnicolour(color)));

    // --- [PICTURES]

    internal ItemPicture.Live Picture(StudioState state)
        => Entry.Bind(entry => Picture(state, new Candidate { Entry = Entry, Appearance = entry.Finish.Map<MaterialAppearance>(static finish => finish) })).IfNone(() =>
            new ItemPicture.Live((Content, state.Bench.Gallery.Width, state.Bench.Revision), size => Earlier.Bind(static saved => saved.Picture).Filter(static _ => DesignMaterial.Forming.IsFail)
                .Map(static picture => IO.lift(() => SavedDesigns.Decoded(picture))).IfNone(() => IO.lift(() => Design).Bind(design => Drawn(state, design, size)))));

    internal static Option<ItemPicture.Live> Picture(StudioState state, Candidate candidate)
        => candidate.Finish.Filter(_ => candidate.Entry.IsNone || DesignMaterial.Forming.IsSucc).Map(finish => new ItemPicture.Live(
                (finish.Design, state.Bench.Gallery.Width, candidate.Entry.Map(static entry => entry.Hash), state.Bench.Revision),
                size => Drawn(state, finish.Design, size, Conversions.Present(candidate.Appearance == state.Appearance, state.Identity))))
            || candidate.Entry.Map(entry => new ItemPicture.Live((entry.Id, entry.Hash), size => (
                from content in entry.Content(state.Document)
                from image in Scopes.Acquired(new ContentPreview(new(size.Width, size.Height)) { Quality = Utilities.PreviewQuality.None }.Image(content))
                from picture in BitmapImages.Of(image)
                select picture).Bracket().OnMainThread));

    private static IO<SKImage> Drawn(StudioState state, MaterialDesign design, SKSizeI size, Option<Key> edited = default)
        => from resolved in DesignMaterial.Resolve(design, state.Document)
           from extent in IO.lift(PixelExtent.Validated(size.Width, size.Height))
           from shown in MaterialBake.InBackground(Lit(resolved, new DesignPicture(state.Bench.Gallery.Width, extent) {
               Subject = edited.Map<object>(key => (state.Document.RuntimeSerialNumber, key, extent)),
           }).Bind(static picture => IO.lift(() => MaterialSampling.Shown(picture))))
           select shown;
}

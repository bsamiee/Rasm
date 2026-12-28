using System.Globalization;
using Rasm.Editing;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Materials;
using Rasm.Materials.Metal;
using Rasm.RhinoCommon.Display;
using Rasm.RhinoCommon.Display.Drawing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.Skia.AppKit;
using Rasm.Skia.Controls.Images;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Render;
using SkiaSharp;

namespace MaterialStudio.Library;

// --- [TYPES] ---------------------------------------------------------------------------

internal closed record MaterialTile {
    internal sealed record Stored(MaterialEntry Entry) : MaterialTile;

    internal sealed record Saved(Rasm.RhinoCommon.Settings.Preset<SavedDesign> Preset) : MaterialTile {
        internal Lazy<Fin<MaterialDesign>> Read { get; } = new(() => SavedDesigns.Read(Preset));
    }

    internal sealed record Stock(MaterialCandidate Material, string Shelf, Seq<string> Words, Func<Fin<MaterialDesign>> Made) : MaterialTile {
        internal static Seq<MaterialTile> All { get; } = MaterialCandidate.Of(MaterialListing.Current).Choose(Of).Strict();

        internal Guid Id { get; } = Guid.NewGuid();
        internal Lazy<Fin<MaterialDesign>> Read { get; } = new(Made);

        private static Option<MaterialTile> Of(MaterialCandidate material)
            => material switch {
                MaterialCandidate.Preset { Record: var record, Look: var look } when record.Role == Some(material_role.substance) =>
                    Some<MaterialTile>(new Stock(material, record.Title, record.Title.Cons(look.Synonyms + look.Source.ToSeq()), () => MaterialDesign.Of(record, look))),
                MaterialCandidate.Chain { Name: var chain, Stages: { Role: material_role.substance } stages } =>
                    Some<MaterialTile>(new Stock(material, "Several Layers", stages.Synonyms + stages.Source.ToSeq(), () => MaterialDesign.Empty().Bind(design => design.Edit(MaterialEdit.Chain(chain))))),
                MaterialCandidate.Preset or MaterialCandidate.Chain or MaterialCandidate.Own => None,
            };
    }

    internal sealed record Layered(MaterialTile Under, string Text, Seq<string> Layers) : MaterialTile {
        internal Guid Id { get; } = Guid.NewGuid();
        internal Lazy<Fin<MaterialDesign>> Read { get; } = new(() => MaterialDesign.From(Text)
            .Map(design => Under.Design.Bind(static held => held.ToOption()).Bind(static held => held.Origin).Map(design.At).IfNone(design)));
    }

    private const int LookPixels = 512;
    private static readonly SKColorSpace s_linear = SKColorSpace.CreateSrgbLinear();

    internal Key Key
        => this switch {
            Stored { Entry: var entry } => entry.Key,
            Saved { Preset.Id: var id } => new Key.Named(id.ToString("D", CultureInfo.InvariantCulture)),
            Stock { Material: var material } => KeyOf(material),
            Layered { Under.Key: var under, Layers: var layers } => layers.Fold(under, static (key, layer) => new Key.Named(layer).Under(key)),
        };

    internal static Key KeyOf(MaterialCandidate material)
        => material switch {
            MaterialCandidate.Own { Id: var id } => new Key.Named(id),
            MaterialCandidate.Preset { Record.Name: var record, Look.Name: var look } => new Key.Named(look).Under(new Key.Named(record)),
            MaterialCandidate.Chain { Name: var chain } => new Key.Named(chain),
        };

    internal string Name
        => this switch {
            Stored { Entry.Name: var name } => name,
            Saved { Preset.Name: var name } => (string)name,
            Stock { Material.Title: var title } => title,
            Layered { Under.Name: var name, Layers: var layers } => string.Join(", ", name.Cons(layers)),
        };

    internal string Source
        => this switch {
            Stored => "In this model",
            Saved { Preset: var preset } => SavedDesigns.Source(preset),
            Stock { Shelf: var shelf } => $"Library: {shelf}",
            Layered { Under.Source: var source } => source,
        };

    internal Seq<string> Terms
        => this switch {
            Stored { Entry: { Kind: var kind, Tags: var tags } } => [kind, tags],
            Saved => [Source],
            Stock { Words: var words } => words,
            Layered { Under.Terms: var terms, Layers: var layers } => layers + terms,
        };

    internal Option<Appearance> Given => this is Stock { Material.Appearance: var look } ? look : None;

    internal Option<Fin<MaterialDesign>> Design
        => this switch {
            Stored { Entry.Finish: var finish } => finish.Map(static held => Fin.Succ(held.Design)),
            Saved { Read.Value: var read } => Some(read),
            Stock { Read.Value: var read } => Some(read),
            Layered { Read.Value: var read } => Some(read),
        };

    internal bool IsDesign => this is not Stored { Entry.Finish.IsNone: true };

    internal object Content
        => this switch {
            Stored { Entry: var entry } => entry.Finish.Match<object>(Some: static finish => finish.Design, None: () => (entry.Id, entry.Hash)),
            Saved { Preset: var preset } => (preset.Id, preset.Value.Map(static saved => saved.Text).IfFail(static error => error.Message)),
            Stock => Key,
            Layered { Under.Content: var content, Text: var text } => (content, text),
        };

    internal Fin<Subject> Offered
        => this switch {
            Stored { Entry.Id: var id } => new Subject.Stored(id),
            Saved { Preset.Id: var id } => Drafted(id),
            Stock { Id: var id } => Drafted(id),
            Layered { Id: var id } => Drafted(id),
        };

    private Fin<Subject> Drafted(Guid id)
        => Design.ToFin(Fault.Of(RhinoReason.Missing, Name)).Bind(identity).Map<Subject>(design => new Subject.Draft(id, new MaterialFinish(design), Some(Name)));

    internal Fin<Candidate> Candidate
        => this switch {
            Stored { Entry: var entry } => new Candidate(Some(entry), None, Some(entry.Name)),
            Saved or Stock or Layered => Design.ToFin(Fault.Of(RhinoReason.Missing, Name)).Bind(identity)
                .Map(design => new Candidate(None, Some<MaterialAppearance>(new MaterialFinish(design)), Some(Name))),
        };

    // --- [LOOKS]

    internal IO<Appearance> Look(RhinoDoc doc)
        => MaterialBake.InBackground(this switch {
            Stored { Entry: { Finish.IsNone: true } entry } => Surface(doc, entry),
            _ => IO.lift(Design.ToFin(Fault.Of(RhinoReason.Missing, Name)).Bind(identity)).Bind(design => DesignMaterial.Resolve(design, doc))
                .Bind(design => (from library in IO.lift(design.Library)
                                 from extent in IO.lift(PixelExtent.Validated(LookPixels, LookPixels))
                                 from frame in use(library.Scenes.Draw(MaterialScene.Swatch(design, design.Width, extent), extent))
                                 from picture in frame.Pixels
                                 select picture).Bracket().Bind(picture => Measured(picture, Some(design.Width)))),
        });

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

    private static Appearance Plain(Color4f color) => Appearance.Of(Palette.Of(color.ToUnicolour()));

    // --- [PICTURES]

    internal ItemPicture.Live Picture(StudioState state)
        => this switch {
            Stored { Entry: var entry } => Picture(state, new Candidate(Some(entry), entry.Finish.Map<MaterialAppearance>(static finish => finish), Some(entry.Name)), None)
                .IfNone(() => Thumbnail(state.Document, entry)),
            Saved or Stock or Layered => new ItemPicture.Live((Content, state.Bench.Gallery.Width, state.Bench.Revision), size =>
                IO.lift(Design.ToFin(Fault.Of(RhinoReason.Missing, Name)).Bind(identity)).Bind(design => Drawn(state, design, size))),
        };

    internal static Option<ItemPicture.Live> Picture(StudioState state, Candidate candidate)
        => Picture(state, candidate, Conversions.Present(candidate.Appearance == state.Appearance, state.Identity));

    private static Option<ItemPicture.Live> Picture(StudioState state, Candidate candidate, Option<Key> edited)
        => (candidate.Appearance.Bind(static appearance => Optional(appearance as MaterialFinish)), candidate.Entry) switch {
            ( { IsSome: true } finish, var entry) => finish.Map(held => new ItemPicture.Live(
                (held.Design, state.Bench.Gallery.Width, entry.Map(static stored => stored.Hash), state.Bench.Revision), size => Drawn(state, held.Design, size, edited))),
            (_, var entry) => entry.Map(stored => Thumbnail(state.Document, stored)),
        };

    private static ItemPicture.Live Thumbnail(RhinoDoc doc, MaterialEntry entry)
        => new((entry.Id, entry.Hash), size => (
            from content in entry.Content(doc)
            from image in Scopes.Acquired(new ContentPreview(new(size.Width, size.Height)) { Quality = Utilities.PreviewQuality.None }.Image(content))
            from picture in BitmapImages.Of(image)
            select picture).Bracket().OnMainThread);

    private static IO<Rasm.Skia.Media.ImageSource> Drawn(StudioState state, MaterialDesign design, SKSizeI size, Option<Key> edited = default)
        => (from resolved in DesignMaterial.Resolve(design, state.Document)
            from library in IO.lift(resolved.Library)
            from extent in IO.lift(PixelExtent.Validated(size.Width, size.Height))
            let scene = MaterialScene.Swatch(resolved, state.Bench.Gallery.Width, extent)
            from frame in use(edited.Match(
                Some: key => library.Scenes.Follow((state.Document.RuntimeSerialNumber, key, extent), scene, extent).Bind(static drawn => IO.lift(drawn.ToFin(Errors.Cancelled))),
                None: () => library.Scenes.Draw(scene, extent)))
            from picture in IO.lift(() => MetalImages.Backed(frame.Picture.Texture, frame, s_linear))
            select picture).BracketFail();
}

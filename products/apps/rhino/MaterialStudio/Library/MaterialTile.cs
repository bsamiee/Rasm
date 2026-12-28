using System.Globalization;
using Rasm.Editing;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Materials;
using Rasm.Materials.Designs;
using Rasm.RhinoCommon.Display;
using Rasm.RhinoCommon.Display.Drawing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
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

internal closed record MaterialTile {
    internal sealed record Stored(MaterialEntry Entry) : MaterialTile;

    internal sealed record Saved(Rasm.RhinoCommon.Settings.Preset<SavedDesign> Preset) : MaterialTile {
        internal Lazy<Fin<MaterialDesign>> Read { get; } = new(() => SavedDesigns.Read(Preset));
    }

    internal sealed record Stock(MaterialCandidate Material) : MaterialTile {
        internal static Seq<MaterialTile> All { get; } = MaterialCandidate.Of(MaterialListing.Current).Filter(static material => RoleOf(material) == Some(material_role.substance))
            .Map(static MaterialTile (material) => new Stock(material)).Strict();

        internal Guid Id { get; } = Guid.NewGuid();
        internal Key Place { get; } = KeyOf(Material);
        internal Lazy<Fin<MaterialDesign>> Read { get; } = new(() => Designed(Material));
        internal string Shelf => Material is MaterialCandidate.Preset { Record.Title: var title } ? title : "Several Layers";

        internal Seq<string> Words
            => Material switch {
                MaterialCandidate.Preset { Record.Title: var title, Look: { Synonyms: var synonyms, Source: var source } } => title.Cons(synonyms + source.ToSeq()),
                MaterialCandidate.Chain { Stages: { Synonyms: var synonyms, Source: var source } } => synonyms + source.ToSeq(),
                MaterialCandidate.Own { Terms: var terms } => terms,
            };
    }

    internal sealed record Layered(Key Over, string Title, string Shelf, object Held, Seq<string> Layers, Func<Fin<MaterialDesign>> Made) : MaterialTile {
        internal Guid Id { get; } = Guid.NewGuid();
        internal Lazy<Fin<MaterialDesign>> Read { get; } = new(Made);
    }

    private const int LookPixels = 512;

    internal Key Key
        => this switch {
            Stored { Entry: var entry } => entry.Key,
            Saved { Preset.Id: var id } => new Key.Named(id.ToString("D", CultureInfo.InvariantCulture)),
            Stock { Place: var place } => place,
            Layered { Over: var over, Layers: var layers } => layers.Fold(over, static (key, layer) => new Key.Named(layer).Under(key)),
        };

    internal static Key KeyOf(MaterialCandidate material)
        => material switch {
            MaterialCandidate.Own { Id: var id } => new Key.Named(id),
            MaterialCandidate.Preset { Record.Name: var record, Look.Name: var look } => new Key.Named(look).Under(new Key.Named(record)),
            MaterialCandidate.Chain { Name: var chain } => new Key.Named(chain),
        };

    // --- [LAYERS]

    private static Option<material_role> RoleOf(MaterialCandidate material)
        => material switch {
            MaterialCandidate.Preset { Record.Role: var role } => role,
            MaterialCandidate.Chain { Stages.Role: var role } => Some(role),
            MaterialCandidate.Own => None,
        };

    internal static Option<StageList> Laying(MaterialCandidate material)
        => RoleOf(material).Bind(static role => role switch {
            material_role.finish => Some(StageList.Formed),
            material_role.wear => Some(StageList.Weathered),
            material_role.part or material_role.substance or material_role.join or material_role.field => None,
        });

    internal static Option<MaterialTile> Laid((Key Key, string Title, MaterialDesign Design) body, MaterialCandidate finish)
        => Laying(finish).Map<MaterialTile>(list => new Layered(body.Key, body.Title, "On the material in hand", (body.Design, KeyOf(finish)), [finish.Title],
            () => Designed(finish).Bind(part => body.Design.Edit(MaterialEdit.Lay(part, list)))));

    private static Fin<MaterialDesign> Designed(MaterialCandidate material)
        => material switch {
            MaterialCandidate.Preset { Record: var record, Look: var look } => MaterialDesign.Of(record, look),
            MaterialCandidate.Chain { Name: var chain } => MaterialDesign.Empty().Bind(design => design.Edit(MaterialEdit.Chain(chain))),
            MaterialCandidate.Own { Title: var title, Design: var text } => text.ToFin(Fault.Of(RhinoReason.Missing, title)).Bind(MaterialDesign.From),
        };

    // --- [READS]

    internal string Name
        => this switch {
            Stored { Entry.Name: var name } => name,
            Saved { Preset.Name: var name } => name,
            Stock { Material.Title: var title } => title,
            Layered { Title: var title, Layers: var layers } => string.Join(", ", title.Cons(layers)),
        };

    internal string Source
        => this switch {
            Stored => "In this model",
            Saved { Preset: var preset } => SavedDesigns.Source(preset),
            Stock { Shelf: var shelf } => $"Library: {shelf}",
            Layered { Shelf: var shelf } => shelf,
        };

    internal Seq<string> Terms
        => this switch {
            Stored { Entry: { Kind: var kind, Tags: var tags } } => [kind, tags],
            Saved => [Source],
            Stock { Words: var words } => words,
            Layered { Layers: var layers } => layers,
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
            Layered { Held: var held } => held,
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
        => MaterialBake.InBackground(this is Stored { Entry: { Finish.IsNone: true } entry } ? Surface(doc, entry)
            : Sample(doc).Bind(static sample => Measured(sample.Picture, Some(sample.Width))));

    private Option<SavedDesign> Earlier => this is Saved { Preset.Value: var held } ? held.ToOption() : None;

    internal IO<(Option<Appearance> Look, Option<string> Picture)> Kept(RhinoDoc doc)
        => Earlier.Filter(static saved => saved.Picture.IsSome).Map(static saved => IO.pure((saved.Look, saved.Picture))).IfNone(() => DesignMaterial.Forming.IsSucc
            ? MaterialBake.InBackground(from sample in Sample(doc)
                                        from look in Measured(sample.Picture, Some(sample.Width))
                                        from picture in SavedDesigns.Encoded(sample.Picture)
                                        select (Some(look), Some(picture)))
            : IO.pure((Earlier.Bind(static saved => saved.Look) || Given, Option<string>.None)));

    private IO<(PixelFrame Picture, UnitsNet.Length Width)> Sample(RhinoDoc doc)
        => from design in IO.lift(Design.ToFin(Fault.Of(RhinoReason.Missing, Name)).Bind(identity))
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

    private static Appearance Plain(Color4f color) => Appearance.Of(Palette.Of(color.ToUnicolour()));

    // --- [PICTURES]

    internal ItemPicture.Live Picture(StudioState state)
        => this switch {
            Stored { Entry: var entry } => Picture(state, new Candidate(Some(entry), entry.Finish.Map<MaterialAppearance>(static finish => finish), Some(entry.Name)), None)
                .IfNone(() => Thumbnail(state.Document, entry)),
            Saved or Stock or Layered => new ItemPicture.Live((Content, state.Bench.Gallery.Width, state.Bench.Revision), size =>
                Earlier.Bind(static saved => saved.Picture).Filter(static _ => DesignMaterial.Forming.IsFail).Map(static kept => IO.lift(() => SavedDesigns.Decoded(kept)))
                    .IfNone(() => IO.lift(Design.ToFin(Fault.Of(RhinoReason.Missing, Name)).Bind(identity)).Bind(design => Drawn(state, design, size)))),
        };

    internal static Option<ItemPicture.Live> Picture(StudioState state, Candidate candidate)
        => Picture(state, candidate, Conversions.Present(candidate.Appearance == state.Appearance, state.Identity));

    private static Option<ItemPicture.Live> Picture(StudioState state, Candidate candidate, Option<Key> edited)
        => (candidate.Appearance.Bind(static appearance => Optional(appearance as MaterialFinish)), candidate.Entry) switch {
            (_, { IsSome: true } entry) when DesignMaterial.Forming.IsFail => entry.Map(stored => Thumbnail(state.Document, stored)),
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
        => from resolved in DesignMaterial.Resolve(design, state.Document)
           from extent in IO.lift(PixelExtent.Validated(size.Width, size.Height))
           from shown in MaterialBake.InBackground(Lit(resolved, new DesignPicture(state.Bench.Gallery.Width, extent) {
               Subject = edited.Map<object>(key => (state.Document.RuntimeSerialNumber, key, extent)),
           }).Bind(static picture => IO.lift(() => picture.Shown)))
           select shown;
}

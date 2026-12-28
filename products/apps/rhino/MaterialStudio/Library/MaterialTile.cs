using System.Globalization;
using Rasm.Editing;
using Rasm.Eto.Rendering;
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

    internal sealed record Stock(MaterialStage Stage, MaterialPreset Preset, Guid Id) : MaterialTile {
        private static readonly FrozenDictionary<string, Seq<string>> s_controls = toSeq(MaterialListing.Current.Stages).ToFrozenDictionary(
            static stage => stage.Name,
            static stage => toSeq(stage.Parameters).Bind(static parameter => Seq(MaterialForm.Titled(parameter.Path.Replace('.', '_')), parameter.Meaning)).Distinct().Strict(),
            StringComparer.Ordinal);

        internal static Seq<MaterialTile> All { get; } = toSeq(MaterialListing.Current.Stages).Filter(static stage => stage.Role is material_role.substance)
            .Bind(static stage => toSeq(stage.Presets).Map(MaterialTile (preset) => new Stock(stage, preset, Guid.NewGuid()))).Strict();

        internal Lazy<Fin<MaterialDesign>> Read { get; } = new(() => MaterialDesign.From(Stage, Preset));

        internal Seq<string> Known { get; } = [MaterialForm.Titled(Preset.Name), MaterialForm.Titled(Stage.Name), .. s_controls[Stage.Name],
            .. Preset.Source.ToSeq(), .. Preset.Names.Values.Select(MaterialForm.Titled)];
    }

    private const int LookPixels = 512;
    private static readonly SKColorSpace s_linear = SKColorSpace.CreateSrgbLinear();

    internal Key Key
        => this switch {
            Stored { Entry: var entry } => entry.Key,
            Saved { Preset.Id: var id } => new Key.Named(id.ToString("D", CultureInfo.InvariantCulture)),
            Stock { Stage.Name: var stage, Preset.Name: var name } => new Key.Named(name).Under(new Key.Named(stage)),
        };

    internal string Name
        => this switch {
            Stored { Entry.Name: var name } => name,
            Saved { Preset.Name: var name } => (string)name,
            Stock { Preset.Name: var name } => MaterialForm.Titled(name),
        };

    internal string Source
        => this switch {
            Stored => "In this model",
            Saved { Preset: var preset } => SavedDesigns.Source(preset),
            Stock { Stage.Name: var stage } => $"Library: {MaterialForm.Titled(stage)}",
        };

    internal Seq<string> Terms
        => this switch {
            Stored { Entry: var entry } => [entry.Name, entry.Kind, entry.Tags, .. entry.Finish.Map(static finish => Told(finish.Design)).IfNone([])],
            Saved { Read.Value: var read } => [Name, Source, .. read.Map(Told).IfFail(static _ => [])],
            Stock { Known: var known } => known,
        };

    internal Option<Fin<MaterialDesign>> Design
        => this switch {
            Stored { Entry.Finish: var finish } => finish.Map(static held => Fin.Succ(held.Design)),
            Saved { Read.Value: var read } => Some(read),
            Stock { Read.Value: var read } => Some(read),
        };

    internal bool IsDesign => this is not Stored { Entry.Finish.IsNone: true };

    internal object Content
        => this switch {
            Stored { Entry: var entry } => entry.Finish.Match<object>(Some: static finish => finish.Design, None: () => (entry.Id, entry.Hash)),
            Saved { Preset: var preset } => (preset.Id, preset.Value.Map(static saved => saved.Text).IfFail(static error => error.Message)),
            Stock => Key,
        };

    internal Fin<Subject> Offered
        => this switch {
            Stored { Entry.Id: var id } => new Subject.Stored(id),
            Saved { Preset.Id: var id } => Drafted(id),
            Stock { Id: var id } => Drafted(id),
        };

    private Fin<Subject> Drafted(Guid id)
        => Design.ToFin(Fault.Of(RhinoReason.Missing, Name)).Bind(identity).Map<Subject>(design => new Subject.Draft(id, new MaterialFinish(design), Some(Name)));

    internal Fin<Candidate> Candidate
        => this switch {
            Stored { Entry: var entry } => new Candidate(Some(entry), None, Some(entry.Name)),
            Saved or Stock => Design.ToFin(Fault.Of(RhinoReason.Missing, Name)).Bind(identity)
                .Map(design => new Candidate(None, Some<MaterialAppearance>(new MaterialFinish(design)), Some(Name))),
        };

    private static Seq<string> Told(MaterialDesign design)
        => [.. design.Steps.Bind(static step => step.Stage.Name.Cons(step.Base.Map(MaterialForm.Titled).ToSeq() + step.Name.ToSeq())), .. design.Images, .. design.Origin.ToSeq()];

    // --- [LOOKS]

    internal IO<Appearance> Look(RhinoDoc doc)
        => MaterialBake.InBackground(this switch {
            Stored { Entry: { Finish.IsNone: true } entry } => Surface(doc, entry),
            _ => IO.lift(Design.ToFin(Fault.Of(RhinoReason.Missing, Name)).Bind(identity)).Bind(design => DesignMaterial.Resolve(design, doc))
                .Bind(design => IO.lift(design.Library).Bind(library => library.Pictured(design, LookPixels, Sheet(design.Width, LookPixels))).Bind(picture => Measured(picture, Some(design.Width)))),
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
            Stored { Entry: var entry } => Picture(state, new Candidate(Some(entry), entry.Finish.Map<MaterialAppearance>(static finish => finish), Some(entry.Name)))
                .IfNone(() => Thumbnail(state.Document, entry)),
            Saved or Stock => new ItemPicture.Live((Content, state.Bench.Gallery.Width, state.Bench.Revision), size =>
                IO.lift(Design.ToFin(Fault.Of(RhinoReason.Missing, Name)).Bind(identity)).Bind(design => Drawn(state, design, size))),
        };

    internal static Option<ItemPicture.Live> Picture(StudioState state, Candidate candidate)
        => (candidate.Appearance.Bind(static appearance => Optional(appearance as MaterialFinish)), candidate.Entry) switch {
            ( { IsSome: true } finish, var entry) => finish.Map(held => new ItemPicture.Live(
                (held.Design, state.Bench.Gallery.Width, entry.Map(static stored => stored.Hash), state.Bench.Revision), size => Drawn(state, held.Design, size))),
            (_, var entry) => entry.Map(stored => Thumbnail(state.Document, stored)),
        };

    private static ItemPicture.Live Thumbnail(RhinoDoc doc, MaterialEntry entry)
        => ItemPicture.Live.Of((entry.Id, entry.Hash), size => (
            from content in entry.Content(doc)
            from image in Scopes.Acquired(new ContentPreview(new(size.Width, size.Height)) { Quality = Utilities.PreviewQuality.None }.Image(content))
            from picture in BitmapImages.Of(image)
            select picture).Bracket().OnMainThread);

    private static IO<Rasm.Skia.Media.ImageSource> Drawn(StudioState state, MaterialDesign design, SKSizeI size) {
        int side = int.Max(size.Width, size.Height);
        return DesignMaterial.Resolve(design, state.Document).Bind(resolved => MaterialBake.InBackground(IO.lift(resolved.Library).Bind(library =>
            library.Pictured(resolved, side, static lease => lease.Retain().ToFin(Errors.Cancelled).Bind(static held => MetalImages.Backed(held.Texture, held, s_linear)), Sheet(state.Bench.Gallery.Width, side)))));
    }

    private static material_sheet Sheet(UnitsNet.Length width, int side)
        => MaterialLibrary.QuickSheet with { views = material_view_flags.whole, size = (float)width.Meters, texels = (uint)side, cells = (uint)side };
}

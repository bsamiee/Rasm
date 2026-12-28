using System.Numerics;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Print;
using Rasm.Materials.Interchange;
using Rasm.Materials.Maps;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Materials;
using Rasm.RhinoCommon.PlugIns;
using Rasm.RhinoCommon.PlugIns.Notices;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.RhinoCommon.Units;
using Rasm.Skia;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Panels;
using Rasm.Skia.Styling;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.DocObjects;

namespace MaterialStudio.Editing;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record PictureSheet(FilePath File) {
    public bool Prints { get; init; }
    public Preset<PrintProof> Press { get; init; } = PrintProof.Presets[0];
    public double Width { get; init; }
    public double Margin { get; init; }

    internal static IO<Option<PictureSheet>> Read(FilePath file)
        => (from read in PictureFile.Open(file.To(), static image => image.Pixels(new()).Map(pixels => (Across: pixels.Extent.Width, image.Metadata.Density))).OffMainThread
            let sheet = new PictureSheet(file)
            let stated = read.Density.Filter(static density => density > 0d).Map(density => UnitsNet.Length.FromInches(Quantities.Exact(read.Across / density)))
            select Some(sheet with { Width = stated.IfNone(sheet.Press.Value.Sheet.Paper.SizeWidth).Meters.ToDouble() }))
            | @catch(static error => !error.IsCancellation, static _ => IO.pure(Option<PictureSheet>.None));

    internal static Group<PictureSheet> Rows { get; } = new(
        Row.Of<PictureSheet, Preset<PrintProof>>("Press", static sheet => Some(sheet.Press), static (sheet, press) => sheet with { Press = press },
            static _ => new Domain<Preset<PrintProof>>.Offered(PrintProof.Presets)) with {
            Face = static (_, press) => new Item<Preset<PrintProof>>(press.Title) { Section = press.Family, Terms = press.Synonyms, Note = press.Source },
        },
        Row.Of(Property.Of(static (PictureSheet sheet) => sheet.Width) with { Domain = static _ => new Domain<double>.Measured(Scale.Length.Above(double.Epsilon)) }) with { Name = "Width of the picture" },
        Row.Of(Property.Of(static (PictureSheet sheet) => sheet.Margin) with { Domain = static _ => new Domain<double>.Measured(Scale.Length.Above(0d)) }) with { Name = "Margin around it" });

    internal static bool IsOffered => DesignMaterial.Forming.ToOption().Bind(static forming => forming.Renderer).IsSome;

    internal static Error Refusal { get; } = Error.New("A printed sheet needs a Mac with Metal.");

    internal static IO<Unit> Ask(StudioState state, FilePath file)
        => Read(file).Bind(found => found.Match(
            Some: sheet => StudioPanel.Interface.Ask(state.Document, new Question<PictureSheet>("Print on paper", sheet, Rows) { Accept = "Make Material" }, chosen => chosen.Create(state)),
            None: () => IO.fail<Unit>(Fault.Of(RhinoReason.Unsupported, file))));

    internal IO<Unit> Create(StudioState state)
        => (from picture in PictureFile.Read(File.To())
            let size = new Vector2((float)Width, (float)(Width * picture.Extent.Height / picture.Extent.Width))
            let sheet = Press.Value.Sheet.Sized(Side(size.X), Side(size.Y))
            from finish in MaterialFinish.Of("print", new PrintedSheet(Picture.Of(picture, ColorEncoding.LinearSrgb), picture.Extent, size, Press.Value with { Sheet = sheet }))
            select finish).OffMainThread.Bind(finish => StudioState.Draft(state.Document, finish, Some(Path.GetFileNameWithoutExtension(File.To()))));

    private UnitsNet.Length Side(float picture) => UnitsNet.Length.FromMeters(Quantities.Exact(picture + 2d * Margin));
}

internal sealed record TextureImport(HashMap<TextureType, FilePath> Slots) {
    private static readonly Domain<TextureType>.Offered s_roles = new(TextureType.None.Cons(MaterialTexture.Roles));

    private Option<PictureSheet> Sheet { get; init; }

    private bool Prints => Sheet.Exists(static sheet => sheet.Prints);

    internal static string Title(TextureType role)
        => role switch {
            TextureType.None => "Skip",
            TextureType.PBR_BaseColor => "Base color",
            TextureType.Bump => "Bump or normal",
            TextureType.Opacity => "Opacity",
            _ => StateShape.Worded(string.Join(' ', role.ToString().Split('_').Skip(1))),
        };

    internal static IO<Unit> Browse(StudioState state, bool add = false)
        => StockDialog.Files("Choose Texture Maps", new FileRules(FileChoice.Open), state.Document)
            .Bind(files => Choose(state, files, add));

    internal static IO<Unit> Choose(StudioState state, Seq<FilePath> files, bool add = false)
        => files.Distinct().MapM(file => Images(state.Document, file)).Bind(sources => sources.Bind(identity).Distinct().Strict() switch {
            [] => unitIO,
            var images => TextureSet.Match(images.Map(static file => file.To())).Bind(static matches => Converts(matches)
                    ? new TextureSet().Read(matches).Map(static read => read.Head) : IO.pure(Option<MaterialImport>.None)).OffMainThread.Bind(read => read.Match(
                Some: import => import.AssumedWidth.Match(
                    Some: width => StudioPanel.Interface.Ask(state.Document, Sized("Size of the images", "Repeat width", width, "The images don't say how wide they are. Their relief grows with the width."), real => IO.lift(() => import.Maps.At(real)).OffMainThread.Bind(maps => Laid(state, import.Name, maps, add))),
                    None: () => Laid(state, import.Name, import.Maps, add)),
                None: () => (images is [var only] && !add && PictureSheet.IsOffered ? PictureSheet.Read(only) : IO.pure(Option<PictureSheet>.None))
                    .Bind(sheet => StudioPanel.Interface.Ask(state.Document, Plan(images, add, sheet), chosen => chosen.Create(state, add))))),
        });

    private static IO<Unit> Laid(StudioState state, string name, MaterialMaps maps, bool add)
        => MaterialSampling.Import(maps, Some(state.Document)).Bind(material => add
            ? state.Mapped(current => current.WithTextures(maps, material)) : StudioState.Draft(state.Document, material, Some(name)));

    internal static Question<UnitsNet.Length> Sized(string title, string side, UnitsNet.Length assumed, string help)
        => new(title, assumed, new Group<UnitsNet.Length>(Row.Of<UnitsNet.Length, double>(
            side, static width => Some(width.Meters.ToDouble()), static (_, meters) => UnitsNet.Length.FromMeters(Quantities.Exact(meters)),
            static _ => new Domain<double>.Measured(Scale.Length.Above(double.Epsilon))) with { Help = help })) { Accept = "Use This Size" };

    private static bool Converts(Seq<TextureMatch> matches)
        => matches.ForAll(static match => match.File.IsSome) && matches.Exists(static match => match.File.Exists(static file =>
            file.Channels.Exists(static lane => lane.Inverted || lane.Range.IsSome) || file.Channels.Map(static lane => lane.Property).Distinct().Count > 1));

    private static IO<Seq<FilePath>> Images(RhinoDoc doc, FilePath file)
        => file.Extension.Exists(static extension => string.Equals(extension.Name, "zip", StringComparison.OrdinalIgnoreCase))
            ? from model in IO.lift(() => doc.SavedFile).OnMainThread
              from folder in IO.lift(() => FolderPath.From(model.Match(
                  Some: static path => Path.Join(path.Folder.To(), $"{Path.GetFileNameWithoutExtension(path.To())} textures"),
                  None: static () => Path.Join(FileSettings.LocalProfileDataFolder, nameof(MaterialTexture))))).OnMainThread
              from images in PictureFile.Extract(file, folder).OffMainThread
              from told in when(model.IsNone, Notice.Tell(LocalText.Write("This model has no file yet, so its images are in {folder}", ("folder", folder.To())))).As()
              select images
            : IO.pure(Seq(file));

    private static Question<TextureImport> Plan(Seq<FilePath> files, bool add, Option<PictureSheet> sheet) {
        HashMap<TextureType, FilePath> offered = files.Fold(HashMap<TextureType, FilePath>(), static (slots, file) =>
            MaterialSampling.Suggest(file).Fold(slots, (current, role) => current.TryAdd(role, file)));
        TextureImport initial = new((files, offered.IsEmpty) switch {
            ([var file], true) => offered.Add(TextureType.PBR_BaseColor, file),
            _ => offered,
        }) { Sheet = sheet };
        Group<PictureSheet> print = new(
            Row.Of(static (PictureSheet held) => held.Prints) with {
                Name = "Print it on paper",
                Help = "Makes a poster, a sign or a printed panel at its true size, with the paper, ink and relief of the press. Folds, stains and fading can be added to it afterwards.",
            },
            PictureSheet.Rows with { Shown = static held => held.Prints });
        return new("Texture maps", initial, print.Under<TextureImport>(static plan => plan.Sheet, static (plan, next) => plan with { Sheet = next }), new Group<TextureImport>([
            Row.Show<TextureImport>(nameof(PictureSheet.Refusal), static _ => new View.Text(PictureSheet.Refusal.Message) { Role = TypeRole.Note }) with { Shown = _ => files.Count is 1 && !add && !PictureSheet.IsOffered },
            Row.Show<TextureImport>("Channels", static plan => new View.Text(plan.Slots.Count switch {
                0 => "Choose a channel for each image to use.",
                1 => "One map selected. Choosing its channel again moves it to the new image.",
                var count => LocalText.Write("{count, number} maps selected. Each channel uses one image.", ("count", count)),
            }) { Role = TypeRole.Note }),
            .. files.Map(static file => Row.Of<TextureImport, TextureType>(Path.GetFileName(file.To()),
                plan => Some(plan.Slots.AsIterable().ToSeq().Find(row => row.Value == file).Map(static row => row.Key).IfNone(TextureType.None)),
                (plan, role) => plan.Assigned(file, role),
                static _ => s_roles, Item.KeyOf(file.To())) with {
                Help = file.To(),
                Face = static (_, role) => new Item<TextureType>(Title(role)),
            })]) { Shown = static plan => !plan.Prints }) {
            Accept = add ? "Set Maps" : "Make Material",
        };
    }

    private Fin<TextureImport> Assigned(FilePath file, TextureType role) {
        HashMap<TextureType, FilePath> remaining = Slots.Filter((_, path) => path != file);
        return this with { Slots = role is TextureType.None ? remaining : remaining.AddOrUpdate(role, file) };
    }

    private IO<Unit> Create(StudioState state, bool add)
        => Sheet.Filter(static sheet => sheet.Prints).Match(
            Some: sheet => sheet.Create(state),
            None: () => Slots.IsEmpty switch {
                true => IO.fail<Unit>(Fault.Of(RhinoReason.Missing, nameof(MaterialTexture))),
                false => MaterialTexture.Images(state.Document, Slots.AsIterable().ToSeq())
                    .Bind(maps => add switch {
                        true => state.Mapped(current => current.WithTextures(maps)),
                        false => IO.lift(static () => new PhysicalMaterial())
                            .Bind(material => StudioState.Draft(state.Document, material with { Textures = maps })),
                    }).OnMainThread,
            });
}

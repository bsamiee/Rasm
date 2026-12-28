using System.Globalization;
using MaterialStudio.Delivery;
using MaterialStudio.Editing;
using MaterialStudio.Surfaces;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Materials;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Settings;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Documents.Views;
using Rasm.RhinoCommon.Events;
using Rasm.RhinoCommon.Imaging;
using Rasm.RhinoCommon.Materials;
using Rasm.RhinoCommon.Panels;
using Rasm.RhinoCommon.PlugIns;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.RhinoCommon.Units;
using Rasm.RhinoCommon.Widgets.Interactions;
using Rasm.Skia;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Eto;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;
using Rasm.Storage.Digests;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;
using SkiaSharp;

namespace MaterialStudio.Library;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record MaterialQuery {
    public Option<PhotoRegion> Photo { get; init; }
    public Option<PictureAppearance> Seen { get; init; }
    public Option<Palette> Colors { get; init; }
    public AppearanceSearch Likeness { get; init; } = AppearanceSearch.Default;
    public UnitsNet.Length Width { get; init; } = UnitsNet.Length.FromMeters(1d);
    public Option<LightingSetup> Lighting { get; init; }
    public bool SelectionOnly { get; init; }
    public Option<Key> Tile { get; init; }

    internal bool IsVisual => Photo.IsSome || Colors.IsSome;

    internal Option<PictureAppearance> Look(Option<Photo> opened)
        => Photo.Bind(region => opened.Match(Some: photo => photo.Look(region).ToOption(), None: () => Seen))
            .Map(look => Colors.Map(colors => look with { Palette = colors }).IfNone(look)) || (Photo.IsNone ? Colors.Map(PictureAppearance.Of) : None);

    // --- [CHOICES]

    internal MaterialQuery By(Option<FilePath> photo) => this with { Photo = photo.Map(static file => new PhotoRegion(file)), Seen = None };

    internal Fin<MaterialQuery> With(Palette colors) => With(Colors.ToSeq().Bind(static held => held.Colors) + colors.Colors);

    internal Fin<MaterialQuery> With(Seq<PaletteColor> mix)
        => mix.IsEmpty switch {
            true => this with { Colors = None },
            false => Palette.Of(mix.Map(static color => (color.Color, (double)color.Share))).Map(palette => this with { Colors = Some(palette) }),
        };
}

internal sealed record GalleryContents {
    internal sealed record PhotoRequest(FilePath File, Option<Fin<Photo>> Opened = default);

    internal Seq<MaterialTile> Saved { get; init; }
    internal Option<PhotoRequest> Opening { get; init; }
    internal MaterialLooks Looks { get; init; } = new([]);
    internal Option<Seq<MaterialTile>> Own { get; init; }
    internal Option<Fin<TileCatalog>> Catalog { get; init; }

    internal Option<Photo> Photo => Opening.Bind(static request => request.Opened).Bind(static opened => opened.ToOption());
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class MaterialGallery {
    internal static Arrangement.Gallery Tiles { get; } = new() {
        Tile = new Sizing.Fixed(new StyleLength { Controls = 3f }), Spacing = new StyleLength(6f), FillOdd = false,
    };

    // --- [QUERY]

    private static MaterialQuery Query(StudioState state) => state.Bench.Gallery;

    private static bool HasPhoto(StudioState state) => Query(state).Photo.IsSome;

    private static StudioState Asked(StudioState state, Func<MaterialQuery, MaterialQuery> change)
        => state.With(bench => bench with { Gallery = change(bench.Gallery) });

    private static StudioState Marked(StudioState state, Func<PhotoRegion, PhotoRegion> change) => Asked(state, query => query with { Photo = query.Photo.Map(change) });

    private static StudioState Compared(StudioState state, Func<AppearanceSearch, AppearanceSearch> change) => Asked(state, query => query with { Likeness = change(query.Likeness) });

    private static Fin<StudioState> LeavingOut(StudioState state, Seq<PaletteColor> kept)
        => from region in Query(state).Photo.ToFin(Fault.Of(RhinoReason.Missing, nameof(MaterialQuery.Photo)))
           from photo in state.Photo.ToFin(Fault.Of(RhinoReason.Missing, region.File))
           from whole in photo.Whole(region)
           from some in Fault.Unless(!kept.IsEmpty, RhinoReason.Missing, nameof(Palette))
           select Marked(state, held => held with { LeftOut = whole.Palette.Colors.Filter(color => !kept.Exists(left => left.Oklab == color.Oklab)).Strict() });

    private static IO<Unit> Asking(StudioState state, Func<MaterialQuery, Fin<MaterialQuery>> change)
        => StudioState.Read(state.Document).Bind(now => IO.lift(change(Query(now)))).Bind(query => state.Bring(bench => bench with { Gallery = query }));

    private static IO<Unit> UnderLamps(StudioState state)
        => from stand in Viewports.With(state.Document, ViewportTarget.Active, view => IO.lift(() => (
               Target: new RigTarget.Fixed(view.Viewport.CameraTarget, Quantities.As(UnitsNet.Length.FromMeters(1d), state.Document.ModelUnits)),
               Basis: new RigBasis.View(view.Viewport.Id))))
           from lights in LightRig.Standing(state.Document, stand.Target, stand.Basis)
           from shining in IO.lift(Fault.Unless(!lights.IsEmpty, RhinoReason.Missing, nameof(LightRig)))
           from gamma in Lights.PreProcessGamma(state.Document)
           let setup = LightingSetup.Around(lights, gamma)
           from shown in Asking(state, query => query with { Lighting = Some(setup) })
           select shown;

    internal static Fin<IO<Unit>> Dropped(StudioState state, DataTransfer transfer)
        => transfer switch {
            SKData picture => Pasted(state, picture),
            Seq<FileSystemInfo> files => files.Traverse(static file => FilePath.From(file.FullName)).As().Map(paths => paths switch {
                [var file] when IsPhoto(file) => Looking(state, file),
                _ => MaterialFiles.Import(state, paths),
            }),
            _ => Fault.Of(SkiaReason.Unfit, transfer),
        };

    internal static IO<Unit> Looking(StudioState state, FilePath photo) => Asking(state, query => query.By(Some(photo))) >> StudioPanel.Open(state.Document, StudioTools.Find);

    private static IO<Unit> Pasted(StudioState state, SKData picture)
        => from folder in IO.lift(static () => Session.SettingsFolder)
           from name in IO.lift(() => NamePart.From(string.Create(CultureInfo.InvariantCulture, $"Pasted photo {ContentKeys.Of(nameof(Pasted), picture.AsSpan()):x32}.png")))
           from file in IO.lift(folder.File([name]))
           from written in FilePublication.Together([(file, new BlobSource.Bytes(picture.ToArray()))], FileWriteMode.Overwrite)
           from looked in Looking(state, file)
           from replaced in Query(state).Photo.Map(static region => region.File).Filter(prior => prior.Folder == folder && prior != file).Traverse(static prior => IO.lift(() => File.Delete(prior.To()))).As()
           select unit;

    private static bool IsPhoto(FilePath file)
        => MaterialSampling.Suggest(file).IsNone && file.Extension.Exists(static extension => PictureFile.Extensions.Contains(extension.To())
            && !string.Equals(extension.To(), ImageFormat.Exr.Extension, StringComparison.OrdinalIgnoreCase));

    // --- [ASKING]

    private static readonly Property<StudioState, PhotoRegion> s_photo = Row.Of<StudioState, PhotoRegion>(nameof(MaterialQuery.Photo),
        static state => Query(state).Photo, static (state, region) => Asked(state, query => query with { Photo = Some(region) })).Member;

    private static readonly Seq<Row<StudioState>> s_asked = [
        Row.Of<StudioState, bool>("Photo was cropped", static state => Query(state).Photo.Map(static photo => photo.Cropped),
            static (state, cropped) => Marked(state, photo => photo with { Cropped = cropped, LeftOut = [] })) with {
            Shown = static state => state.Photo.Exists(static photo => photo.FocalLength.IsSome),
            Help = "Turn on if the photo was cropped before you opened it. The camera’s focal length applies to the full frame.",
        },
        Row.Of<StudioState, string>("Length of the line",
            static state => Query(state).Photo.Bind(static photo => photo.Known).Bind(static known => known.Length).Map(length => state.Units.Format(length)),
            static (state, text) => Conversions.Present(text.Trim()).Traverse(given => UnitText.ParseLength(given, state.Units.Length).RunSafe()).As()
                .Map(length => Marked(state, photo => photo with { Known = photo.Known.Map(known => known with { Length = length }) })),
            static _ => new Domain<string>.Text(new TextRules { Placeholder = "215 mm" })) with {
            Shown = static state => Query(state).Photo.Exists(static photo => photo.Known.IsSome),
            Help = "Drag the line across something whose size you know, such as one brick. Without it, only looks are compared and not sizes.",
        },
        Row.Change<StudioState>("Measure Something Known", static state => Marked(state, static photo => photo with { Known = Some(KnownLine.Level) })) with {
            Shown = static state => Query(state).Photo.Exists(static photo => photo.Known.IsNone),
            Help = "Lay a line over something in the photo and type how long it is.",
        },
        Row.Change<StudioState>("Size Unknown", static state => Marked(state, static photo => photo with { Known = None })) with {
            Shown = static state => Query(state).Photo.Exists(static photo => photo.Known.IsSome),
        },
        Row.Of<StudioState, Seq<PaletteColor>>("Colors in the photo",
            static state => Query(state).Photo.Bind(region => state.Photo.Bind(photo => photo.Look(region).ToOption())).Map(static look => look.Palette.Colors),
            LeavingOut).Drawn(static bound => Swatches(bound, weighed: false)) with {
            Shown = static state => state.Photo.IsSome,
            Help = "Leave out what is not the material, such as the mortar or a car.",
        },
        Row.Change<StudioState>("Use Every Color", static state => Marked(state, static photo => photo with { LeftOut = [] })) with {
            Shown = static state => Query(state).Photo.Exists(static photo => !photo.LeftOut.IsEmpty),
        },
        Row.Run<StudioState>("Mix From This Photo…", static state => state.Finish.Bind(static finish => Blend.Of(finish.Design).Find(static blend => blend.Kiln.IsSome))
            .Map(blend => PhotoLots.Ask(state, blend)).ToFin(Fault.Of(RhinoReason.Missing, nameof(Blend)))) with {
            Shown = static state => state.Photo.IsSome && state.Finish.Exists(static finish => Blend.Of(finish.Design).Exists(static blend => blend.Kiln.IsSome)),
            Help = "Mark several courses and measure one known length to match the bricks, bond, mortar and grain for a repair. Without a scale, match the lots and their shares.",
        },
        Row.Change<StudioState>("Stop Looking for the Photo", static state => Asked(state, static query => query.By(None))) with { Shown = HasPhoto },
        Row.Of<StudioState, Seq<PaletteColor>>("Colors", static state => Query(state).Colors.Map(static palette => palette.Colors),
            static (state, mix) => Query(state).With(mix).Map(query => Asked(state, _ => query))).Drawn(static bound => Swatches(bound, weighed: true)) with {
            Shown = static state => Query(state).Colors.IsSome,
            Help = "How much of the material each color covers.",
        },
        Row.Of<StudioState, double>("Color or texture",
            static state => Query(state).Likeness is var held && held.Color + held.Texture > 0f ? Some((double)held.Texture / (held.Color + held.Texture)) : None,
            static (state, share) => Compared(state, held => held with {
                Color = (float)((held.Color + held.Texture) * (1d - share)), Texture = (float)((held.Color + held.Texture) * share),
            }),
            static _ => new Domain<double>.Measured(Scale.Percent)) with {
            Presets = [("Color", 0d), ("Both", (double)AppearanceSearch.Default.Texture / (AppearanceSearch.Default.Color + AppearanceSearch.Default.Texture)), ("Texture", 1d)],
            Shown = HasPhoto,
            Help = "What counts when tiles are put in order.",
        },
        Row.Of<StudioState, bool>("Allow for the light", static state => Some(Query(state).Likeness.Stops > 0f),
            static (state, allowed) => Compared(state, held => held with {
                Stops = allowed ? AppearanceSearch.Default.Stops : 0f, Tint = allowed ? AppearanceSearch.Default.Tint : 0f,
            })) with {
            Shown = static state => Query(state).IsVisual,
            Help = "Match a color seen in shade, at dusk or under a lamp. Turn off to take colors as they stand.",
        },
        Row.Of(static (StudioState state) => state.Bench.Gallery.Likeness.Unmatched) with {
            Name = "Ignore up to",
            Shown = HasPhoto,
            Help = "Share of the marked part that may match nothing, such as a window or a car.",
        },
        Row.Of(static (StudioState state) => state.Bench.Gallery.Likeness.Upright) with {
            Name = "Runs the same way",
            Shown = HasPhoto,
            Help = "A pattern turned on its side counts as another one.",
        },
        Row.Of(Property.Of(static (StudioState state) => state.Bench.Gallery.Width).Mapped(static width => width.Meters.ToDouble(),
            static meters => UnitsNet.Length.FromMeters(Quantities.Exact(meters))) with {
            Domain = static _ => new Domain<double>.Measured(Scale.Length.Above(double.Epsilon) with { Usual = Some((0.1d, 10d)) }),
        }) with {
            Name = "Every tile shows",
            Help = "The same real width in every tile, so sizes compare.",
            Presets = [("0.3 m", 0.3d), ("1 m", 1d), ("3 m", 3d)],
        },
        Row.Run<StudioState>("Use Model Lights", UnderLamps) with {
            Help = "Compare designs at the target of the active view. Choose again after moving a lamp or the camera.",
        },
        Row.Run<StudioState>("Use Studio Lights", static state => Asking(state, static query => query with { Lighting = None })) with {
            Shown = static state => Query(state).Lighting.IsSome,
        },
        Row.Of(static (StudioState state) => state.Bench.Gallery.SelectionOnly) with {
            Name = "On the selection only",
            Shown = static state => !state.Wearing.IsEmpty && state.Wearing.Count < state.Materials.Count,
        },
    ];

    internal static Seq<Group<StudioState>> Groups { get; } = [
        new Group<StudioState> {
            Name = "Find by",
            Actions = [
                Row.Run<StudioState>("Photo…", static state => StockDialog.File("Find by Photo", new FileRules(FileChoice.Open), state.Document)
                    .Bind(file => Asking(state, query => query.By(Some(file))))) with { Help = "Or drop one here." },
                Row.Run<StudioState>("Paste a Photo", static state => IO.lift(static () => EtoTransfer.Copied).OnMainThread.Bind(held => IO.lift(
                    held.Filter(static transfer => transfer is SKData or Seq<FileSystemInfo>).ToFin(Fault.Of(RhinoReason.Missing, nameof(EtoTransfer.Copied))).Bind(transfer => Dropped(state, transfer)))).Bind(identity)) with {
                    Help = "A screenshot, or a picture copied from a page or another program.",
                },
                Row.Run<StudioState>("Color…", static state => StockDialog.Color("Color to Find", state.Document).Bind(color => Asking(state, query => query.With(Palette.Of(color))))),
                Row.Run<StudioState>("Color From the Model", static state => Placement.Sampled(state, "Click a surface with the color you want", material =>
                    MaterialTile.Of(MaterialEntry.Of(material)).Look(state.Document).Bind(look => Asking(state, query => query.With(look.Palette))))) with {
                    Help = "Click a surface and look for its colors.",
                },
            ],
            Content = static (snapshot, words) => (snapshot.Targets.Head.ToSeq().Bind(state => Pictured(state, snapshot)) + s_asked).Map(row => Kept(row, words)),
        },
        new Group<StudioState> {
            Name = "Change in this material",
            Content = static (_, words) => words.Value.Map(Search.Of).ForAll(static asked => asked.Terms.IsEmpty) ? [] : Seq<Row<StudioState>>(ControlEditor.Controls),
            Shown = static state => state.Finish.IsSome,
        },
        new Group<StudioState> {
            Key = new Key.Named(nameof(Found)),
            Content = static (snapshot, words) =>
                from state in snapshot.Targets.Head.ToSeq()
                let typed = words.Value.Map(static held => held.Trim()).Filter(static held => held.Length > 0)
                let found = Found(state, typed)
                from row in found.Note.Map(note => Kept(Row.Show<StudioState>(nameof(FoundTiles.Note), _ => new View.Text(note) { Role = TypeRole.Note }), words)).ToSeq()
                    .Add(Results(found, typed.IsSome))
                select row,
        },
        new Group<StudioState>(
            Row.Run<StudioState>("Choose the Studio Folder…", static state => SavedDesigns.Choose(state.Document)) with { Help = "Everyone who chooses this folder sees the designs kept in it." },
            Row.Run<StudioState>("Stop Using the Studio Folder", static _ => SavedDesigns.Share(None)) with { Shown = static _ => SavedDesigns.Studio.IsSome }) {
            Name = "Where designs are kept", Folded = true,
        },
    ];

    private static Row<StudioState> Kept(Row<StudioState> row, Bound<string> words) => row with { Terms = row.Terms + words.Value.ToSeq() };

    private static Seq<Row<StudioState>> Pictured(StudioState state, Snapshot<StudioState> snapshot)
        => Query(state).Photo.ToSeq().Bind(region => state.Photo.Match(
            Some: photo => Seq<Row<StudioState>>(new Display<StudioState, View>((_, _) => Some(PhotoRegion.Drawn(photo, s_photo.In(snapshot), length => state.Units.Format(length)))) { Name = nameof(MaterialQuery.Photo) })
                + photo.Look(region).Match(Succ: static _ => Seq<string>(), Fail: static error => Seq(error.Message)).Map(Told),
            None: () => Seq(Told(state.Gallery.Opening.Filter(request => request.File == region.File).Bind(static held => held.Opened).Bind(static opened => opened.Match(Succ: static _ => Option<string>.None, Fail: static error => Some(error.Message)))
                .IfNone(LocalText.Write("Opening {file}", ("file", LocalText.Isolated(Path.GetFileName(region.File.To())))))))));

    private static Row<StudioState> Told(string text) => Row.Show<StudioState>(text, _ => new View.Text(text) { Role = TypeRole.Note });

    internal static View Swatches(Bound<Seq<PaletteColor>> bound, bool weighed) {
        Seq<PaletteColor> colors = bound.Value.IfNone([]);
        Sizing side = new Sizing.Fixed(new StyleLength { Controls = 0.6f });
        return new View.Flex(PhysicalAxis.Horizontal, colors.Map((color, index) => (View)new View.Flex(PhysicalAxis.Horizontal,
            ColorPicker.Patch(color.Color) with { Width = side, Height = side },
            weighed && colors.Count > 1
                ? Form.Control(bound.Focused(mix => mix.At(index).Map(static held => (double)held.Share), (mix, share) => Weighed(mix, index, share), Some<Domain<double>>(new Domain<double>.Measured(Scale.Percent)))
                    with { Key = new Key.Ordinal((uint)index).Under(bound.Key), Name = "Share" }, Some(ControlKind.Scrub))
                : new View.Text(LocalText.Culture.Figure(color.Share, "P0")) { Role = TypeRole.Value },
            Buttons.Dismiss(new Key.Ordinal((uint)index), "Leave this color out", bound.Write(EditPhase.Commit, colors.Filter(held => held != color).Strict()))) {
            Align = UnitPoint.Center, Style = StyleRole.Chip,
        })) { Wraps = true, Gap = Gap.Row };
    }

    private static Fin<Seq<PaletteColor>> Weighed(Seq<PaletteColor> mix, int index, double share)
        => from below in Fault.Unless(share < 1d, RhinoReason.OutOfRange, share)
           from shares in Shares.Of(mix.Map(static color => (double)color.Share))
           from moved in shares.With(index, share)
           select mix.Map((color, at) => color with { Share = (float)moved.Rows[at].Part }).Strict();

    // --- [RESULTS]

    private static Seq<MaterialTile> Own(StudioState state) => (state.Materials.Map(MaterialTile.Of) + state.Gallery.Saved).Strict();

    private static FoundTiles Found(StudioState state, Option<string> words) {
        MaterialQuery query = Query(state);
        MaterialSearch asked = words.Fold(new MaterialSearch { Look = query.Look(state.Photo), Likeness = query.Likeness }, static (search, typed) => search with { Words = typed });
        Option<HashSet<Guid>> worn = Conversions.Present(query.SelectionOnly && !state.Wearing.IsEmpty, state.Wearing);
        FoundTiles Offered() => new(Own(state).Filter(tile => tile.IsAmong(worn)) + MaterialTile.Stock);
        return state.Gallery.Catalog.Filter(_ => words.IsSome || asked.Look.IsSome)
            .Map(made => made.Bind(catalog => catalog.Find(asked, state.Gallery.Looks, worn, state.Finish.Map(held => (state.Identity, state.Title, held.Design))))
                .IfFail(error => Offered() with { Note = Some(error.Message) }))
            .IfNone(Offered);
    }

    private static Items<StudioState, MaterialTile> Results(FoundTiles found, bool worded)
        => (Row.Each<StudioState, MaterialTile>("Materials", _ => Some(found.Tiles)) with {
            Ordered = false,
            Removable = false,
            Identity = Some<Func<MaterialTile, Key>>(static tile => tile.Key),
            Selected = Some<Field<StudioState>>(Row.Of<StudioState, Option<Key>>("Tile on the wall", static state => Some(state.Bench.Gallery.Tile),
                (state, key) => key.Traverse(id => found.Tiles.Find(tile => tile.Key == id).ToFin(Fault.Of(RhinoReason.Missing, id)).Bind(tile => Offered(state, tile))).As()
                    .Map(subject => state.With(bench => Tried(bench, key, subject))))),
            Face = Faced,
            Indexed = Some<Func<StudioState, MaterialTile, IndexEntry>>(static (_, tile) => new IndexEntry(tile.Name.Cons(tile.Terms)) { Section = tile.Source }),
            Matched = Some<Func<StudioState, MaterialTile, Option<SearchMatch>>>((state, tile) => found.Matches.Find(tile.Key).Map(match => new SearchMatch(Fraction.Clamped((float)match.Score)) {
                Facts = match.Why.Bind(clue => Reasons(state, tile, clue)) + (tile.IsListed ? [] : Seq(new SearchFact(tile.Source))),
            })),
            Followed = Some<Func<StudioState, MaterialTile, SearchFact, IO<Unit>>>(static (state, tile, fact) => Taken(state, tile, fact.Place)),
            Hovered = Some<Func<StudioState, Option<MaterialTile>, IO<Unit>>>(static (state, tile) => IO.lift(tile.Traverse(held => Offered(state, held)).As())
                .Bind(subject => state.Bring(bench => bench with { Hovered = subject }))),
            Activated = Some<Func<StudioState, MaterialTile, IO<Unit>>>(Activated),
            Carried = Some<Func<StudioState, Seq<MaterialTile>, Func<EditPhase, IO<bool>>>>(static (state, tiles) => tiles.Head.Map(tile => Carried(state, tile)).IfNone(static () => static _ => IO.pure(value: false))),
            Viewed = Some<Func<StudioState, HashSet<Key>, IO<Unit>>>((state, _) => Cataloged(state, worded)),
            Renamed = Some<Func<StudioState, MaterialTile, Edit<string>, IO<Unit>>>(static (state, tile, edit) => when(edit.Phase == EditPhase.Commit,
                IO.lift(edit.From(Some(tile.Name))).Bind(name => Renamed(state, tile, name))).As()),
        }).Styled(arrangement: Some<Arrangement>(Tiles));

    private static Item<MaterialTile> Faced(StudioState state, MaterialTile tile)
        => new Item<MaterialTile>(tile.Name) {
            Section = tile.Source,
            Note = tile.Entry.Bind(static entry => entry.Finish).Map(held => state.Units.Format(held.Width)),
            Progress = Conversions.Present(Query(state).IsVisual && tile.Given.IsNone && !tile.IsLaid, tile).Bind(held => state.Gallery.Looks.Find(held).Match(
                Some: static look => look.Match(Succ: static _ => Option<Progress>.None, Fail: static error => Some<Progress>(new Progress.Failed(error))),
                None: static () => Some<Progress>(new Progress.Waiting()))),
            Actions = [
                Row.Run<MaterialTile>("Apply", held => (Offered(state, held), state.Target).Apply((subject, target) => state.Assign(subject, target)).As()) with { Shown = _ => state.Target.IsSucc },
                Row.Run<MaterialTile>("Work on It", held => Taken(state, held)),
                Row.Run<MaterialTile>("Compare with This", held => held.Offered.Map(subject => state.Bring(bench => bench.Comparing(subject)) >> StudioPanel.Open(state.Document, StudioTools.Compare))) with {
                    Shown = _ => state.Appearance.IsSome,
                },
                Row.Run<MaterialTile>("Select Its Uses", held => Stored(held).Map(entry => new MaterialTarget.Uses(entry.Id).Select(state.Document).Map(static _ => unit))) with {
                    Shown = static held => held.Entry.IsSome,
                },
                Row.Run<MaterialTile>("Show in Rhino Materials", held => Stored(held).Map(entry => Contents.ShowMaterials(state.Document, [entry.Id]))) with {
                    Shown = static held => held.Entry.IsSome,
                },
                Keeping(state, "Keep in Mine", static () => Some(SavedDesigns.Mine)),
                Keeping(state, "Keep with This Model", static () => Some(SavedDesigns.Model)),
                Keeping(state, "Keep in the Studio Folder", static () => SavedDesigns.Studio),
                Row.Run<MaterialTile>("Delete", held => held.Kept.ToFin(Fault.Of(RhinoReason.Missing, held.Name))
                    .Map(preset => SavedDesigns.Library.Delete(Some(state.Document), preset, Some($"Delete {held.Name}")))) with {
                    Shown = static held => held.Kept.IsSome, Emphasis = Emphasis.Destructive,
                },
            ],
        }.Styled(picture: Some<ItemPicture>(tile.Picture(state)));

    private static Seq<SearchFact> Reasons(StudioState state, MaterialTile tile, MaterialClue clue) {
        return clue switch {
            MaterialClue.Told { Kind: MaterialAnswerKind.Layer } => [],
            MaterialClue.Told { Text: var text, Place: var place } => tile.Name.Contains(text, StringComparison.OrdinalIgnoreCase) ? []
                : [new SearchFact(text) { Place = Conversions.Present(place.Length > 0, place) }],
            MaterialClue.Alike { Words: { IsEmpty: false } words, Difference.Color: var difference } => [new SearchFact(string.Join(' ', words)) {
                Share = Alike(difference.Distance), Color = difference.Matches.Head.Map(static pair => pair.Second.Color),
            }],
            MaterialClue.Alike { Difference: { Color: var color, Texture: var texture } } => [
                new SearchFact("color") { Share = Alike(color.Distance) },
                .. texture.Map(static held => new SearchFact("texture") { Share = Alike(held.Distance) }).ToSeq(),
                .. texture.Bind(static held => held.Coarseness).Bind(static times => times switch {
                    >= 1.3f => Some(LocalText.Write("about {times, number} times coarser", ("times", double.Round(times, 1, MidpointRounding.ToEven)))),
                    <= 1f / 1.3f => Some(LocalText.Write("about {times, number} times finer", ("times", double.Round(1d / times, 1, MidpointRounding.ToEven)))),
                    _ => Option<string>.None,
                }).Map(static size => new SearchFact(size)).ToSeq(),
                .. texture.Bind(static held => held.ImpliedWidth).Map(width => new SearchFact(LocalText.Write("if the photo is {width} wide", ("width", state.Units.Format(width))))).ToSeq(),
            ],
        };

        static Option<Fraction> Alike(float distance) => Some(Fraction.Clamped(1f - distance));
    }

    // --- [TILES]

    private static Fin<MaterialEntry> Stored(MaterialTile tile) => tile.Entry.ToFin(Fault.Of(RhinoReason.Missing, tile.Name));

    private static Fin<Subject> Offered(StudioState state, MaterialTile tile) => tile.Offered.Map(state.Known);

    private static Workbench Tried(Workbench bench, Option<Key> tile, Option<Subject> subject)
        => bench with { Gallery = bench.Gallery with { Tile = tile }, Tried = subject, Hovered = None };

    private static IO<Unit> Taken(StudioState state, MaterialTile tile, Option<string> place = default)
        => IO.lift(tile.Offered).Bind(subject => StudioState.Open(state.Document, subject is Subject.Draft ? subject with { Id = Guid.NewGuid() } : subject,
            from at in place
            from design in tile.Design.ToOption()
            from control in design.Field(at)
            select control.Name.IfNone(control.Property.Name)));

    private static IO<Unit> Activated(StudioState state, MaterialTile tile)
        => (state.Bench.Tried.IsSome && state.Bench.Gallery.Tile == Some(tile.Key), state.Target.IsSucc) switch {
            (false, _) => IO.lift(Offered(state, tile)).Bind(subject => state.Bring(bench => Tried(bench, Some(tile.Key), Some(subject)))),
            (true, true) => state.Bring(static bench => bench with { Hovered = None })
                >> StudioState.Read(state.Document).Bind(static shown => IO.lift(shown.Applied)).Bind(identity),
            (true, false) => Taken(state, tile),
        };

    private static Func<EditPhase, IO<bool>> Carried(StudioState state, MaterialTile tile)
        => new SurfaceTool(static hit => SurfaceTarget.Accepts(hit.Object),
            (hit, keys) => IO.lift(Offered(state, tile)).Bind(subject => state.Assign(subject, Reach.Under(state, hit, keys).Target))) {
            Hovered = (hit, keys) => IO.lift(hit.Traverse(_ => Offered(state, tile)).As()).Bind(subject => state.Bring(bench => bench with {
                Aimed = hit.Map(over => Reach.Under(state, over, keys)).Map(static aim => (aim.Reach, aim.Target, Option<MaterialPlacement>.None)),
                Hovered = subject,
            })),
        }.Carried(state.Document);

    private static Command<MaterialTile> Keeping(StudioState state, string name, Func<Option<PresetLocation>> to)
        => Row.Run<MaterialTile>(name, tile => to().ToFin(Fault.Of(RhinoReason.Missing, nameof(SavedDesigns.Studio))).Map(place =>
            from appearance in tile.Appearance(state.Document)
            from seen in tile.Seen(state.Document)
            from kept in SavedDesigns.Keep(state.Document, appearance, tile.Name, seen, place)
            select kept)) with {
            Shown = tile => tile.Keeps && to().Exists(place => tile.Kept.ForAll(preset => preset.Location != Some(place))),
        };

    private static IO<Unit> Renamed(StudioState state, MaterialTile tile, string name)
        => (tile.Entry, tile.Kept) switch {
            ( { IsSome: true } entry, _) => entry.Traverse(held => held.Content(state.Document).Bind(content => StudioState.Renamed(content, name))).As().Map(static _ => unit),
            (_, { IsSome: true } kept) => kept.Traverse(preset => SavedDesigns.Library.Save(Some(state.Document), preset with { Name = name }, Some($"Rename {tile.Name}"))).As().Map(static _ => unit),
            _ => IO.fail<Unit>(Fault.Of(RhinoReason.Unwritable, tile.Name)),
        };

    // --- [CONTENTS]

    private static Preference<MaterialQuery> Place { get; } = Preference.Current(new MaterialQuery());

    private static Ref<GalleryContents> Held(RhinoDoc doc) => doc.RuntimeData.GetValue(typeof(GalleryContents), static _ => Ref(new GalleryContents()));

    internal static IO<GalleryContents> Read(RhinoDoc doc) => Held(doc).ValueIO;

    internal static HostEvent<Unit> Changed(RhinoDoc doc) => HostEvent.Of(Held(doc)).Signal();

    internal static IO<Unit> Follow(RhinoDoc doc, Atom<Workbench> bench) {
        Ref<GalleryContents> contents = Held(doc);
        HostEvent<Workbench> moved = HostEvent.Of(bench).Distinct(static _ => unit, static current => current.Gallery);
        StateReading<Seq<PresetEntry<SavedDesign>>> saved = SavedDesigns.Library.Of(Some(doc));
        IO<Unit> listed = from presets in saved.Read
                          from tiles in presets.MapM(preset => MaterialTile.Of(doc, preset))
                          from known in MaterialLooks.Know(tiles.Choose(static tile => tile.Kept.Bind(static preset => preset.Value.ToOption()).Bind(static design => design.Look).Map(look => (tile.Content, look))))
                          from kept in contents.Exchange(held => held with { Saved = tiles })
                          select unit;
        IO<Unit> looked = MaterialLooks.Read.Bind(looks => contents.Exchange(held => held with { Looks = looks })).Map(static _ => unit);
        IO<Unit> settle = from current in bench.ValueIO
                          from opened in Opened(contents, current.Gallery.Photo.Map(static region => region.File))
                          from state in StudioState.Read(doc)
                          let query = Query(state)
                          let seen = query.Photo.Bind(region => state.Photo.Bind(photo => photo.Whole(region).ToOption())) || query.Seen
                          from kept in Place.Write(query with { Seen = seen })
                          from cataloged in Cataloged(state, worded: false)
                          select unit;
        return from place in Place.Read
               from restored in StudioState.Bring(doc, current => current with { Gallery = place })
               from first in listed >> looked
               from relisted in HostEvent.Of(saved.Changed).PerTurn().Within(_ => listed >> StudioState.Read(doc).Bind(state => Cataloged(state, worded: false)), Rasm.RhinoCommon.Events.Delivery.Started)
               from measured in MaterialLooks.Changed.PerTurn().Within(_ => looked)
               from released in Scopes.Released(Opened(contents, None))
               from settled in moved.PerTurn().Within(_ => settle, Rasm.RhinoCommon.Events.Delivery.Started)
               from opened in Scopes.Forked(settle)
               select unit;
    }

    private static IO<Unit> Cataloged(StudioState state, bool worded) {
        Ref<GalleryContents> contents = Held(state.Document);
        Seq<MaterialTile> own = Own(state);
        bool visual = Query(state).IsVisual;
        IO<Fin<TileCatalog>> made = TileCatalog.Of(own).OffMainThread.Map(static catalog => Fin.Succ(catalog))
            | @catch(static error => IO.pure(Fin.Fail<TileCatalog>(error)));
        return from prior in contents.Exchange(held => held.Own == Some(own) ? held : held with { Own = Some(own), Catalog = None })
               from started in when(prior.Own != Some(own), IO.lift(() => ignore(Session.StartAsync(made.Bind(catalog =>
                   contents.Exchange(held => held.Own == Some(own) ? held with { Catalog = Some(catalog) } : held)).Map(static _ => unit))))).As()
               from measured in when(worded || visual, MaterialLooks.Measure(state.Document, visual ? own + MaterialTile.Stock : own)).As()
               select unit;
    }

    private static IO<Unit> Opened(Ref<GalleryContents> contents, Option<FilePath> file) {
        Option<GalleryContents.PhotoRequest> next = file.Map(static path => new GalleryContents.PhotoRequest(path));
        bool Same(GalleryContents held) => held.Opening.Map(static request => request.File) == file;
        return contents.Exchange(held => Same(held) ? held : held with { Opening = next })
            .Bind(prior => Same(prior) ? unitIO : IO.lift(() => prior.Photo.Iter(static photo => photo.Picture.Dispose()))
                >> next.Traverse(Open).As().Map(unit));

        IO<Unit> Open(GalleryContents.PhotoRequest request) {
            bool Current(GalleryContents held) => held.Opening.Exists(active => ReferenceEquals(active, request));
            return (Photo.Open(request.File).Map(static photo => Fin.Succ(photo)) | @catch(RhinoResults.NotCancelled, static error => IO.pure(Fin.Fail<Photo>(error))))
                .Bind(result => contents.Exchange(held => Current(held) ? held with { Opening = Some(request with { Opened = Some(result) }) } : held)
                    .Map(prior => Current(prior) ? unit : result.ToOption().Iter(static photo => photo.Picture.Dispose())).Uninterrupted);
        }
    }
}

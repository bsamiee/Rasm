using MaterialStudio.Delivery;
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
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.Widgets.Interaction;
using Rasm.Skia;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;
using Rasm.Storage.Files;
using Rhino;

namespace MaterialStudio.Library;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record GalleryPosition {
    public MaterialQuery Query { get; init; } = MaterialQuery.Everything;
    public UnitsNet.Length Width { get; init; } = UnitsNet.Length.FromMeters(1d);
    public bool SelectionOnly { get; init; }
    public Option<Key> Tile { get; init; }
}

internal sealed record GalleryContents {
    internal static GalleryContents Empty { get; } = new();

    internal Seq<MaterialTile> Saved { get; init; }
    internal Option<(FilePath File, Option<Fin<Photo>> Opened)> Opening { get; init; }
    internal MaterialLooks Looks { get; init; } = new([]);
    internal Option<Seq<MaterialTile>> Own { get; init; }
    internal Option<Fin<TileCatalog>> Catalog { get; init; }

    internal Option<Photo> Photo => Opening.Bind(static held => held.Opened).Bind(static opened => opened.ToOption());
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class MaterialGallery {
    internal static Arrangement.Gallery Tiles { get; } = new() {
        Tile = new Sizing.Fixed(new StyleLength { Controls = 3f }), Spacing = new StyleLength(6f), FillOdd = false,
    };

    // --- [PHOTO]

    private static readonly Field<StudioState, PhotoRegion> s_photo = Row.Of<StudioState, PhotoRegion>(nameof(MaterialQuery.Photo),
        static state => state.Bench.Gallery.Query.Photo, static (state, region) => Asked(state, query => query with { Photo = Some(region) }));

    private static readonly Field<StudioState, string> s_length = Row.Of<StudioState, string>("Length of the line",
        static state => state.Bench.Gallery.Query.Photo.Bind(static photo => photo.Known).Map(known => known.Length.Map(length => state.Units.Format(length)).IfNone("")),
        static (state, text) => Conversions.Present(text.Trim()).Traverse(given => UnitText.ParseLength(given, state.Units.Length).RunSafe()).As()
            .Map(length => Marked(state, photo => photo with { Known = photo.Known.Map(known => known with { Length = length }) })),
        static _ => new Domain<string>.Text(new TextRules { Placeholder = "215 mm" })) with {
        Shown = static state => state.Bench.Gallery.Query.Photo.Exists(static photo => photo.Known.IsSome),
        Help = "Drag the line across something whose size you know, such as one brick. Without it, only looks are compared and not sizes.",
    };

    private static readonly Seq<Row<StudioState>> s_measures = [
        s_length,
        Row.Change<StudioState>("Measure Something Known", static state => Marked(state, static photo => photo with { Known = Some(KnownLine.Level) })) with {
            Shown = static state => state.Bench.Gallery.Query.Photo.Exists(static photo => photo.Known.IsNone),
            Help = "Lay a line over something in the photo and type how long it is.",
        },
        Row.Change<StudioState>("Size Unknown", static state => Marked(state, static photo => photo with { Known = None })) with { Shown = s_length.Shown },
        Row.Of<StudioState, Seq<PaletteColor>>("Colors in the photo",
            static state => state.Bench.Gallery.Query.Photo.Bind(region => state.Gallery.Photo.Bind(photo => photo.Look(region).ToOption())).Map(static look => look.Palette.Colors),
            LeavingOut).Drawn(static bound => Swatches(bound, weighed: false)) with {
            Shown = static state => state.Gallery.Photo.IsSome && state.Bench.Gallery.Query.Photo.IsSome,
            Help = "Leave out what is not the material, such as the mortar or a car.",
        },
        Row.Change<StudioState>("Use Every Color", static state => Marked(state, static photo => photo with { LeftOut = [] })) with {
            Shown = static state => state.Bench.Gallery.Query.Photo.Exists(static photo => !photo.LeftOut.IsEmpty),
        },
    ];

    // --- [LIKENESS]

    private static readonly Seq<Row<StudioState>> s_likeness = [
        Row.Of<StudioState, Seq<PaletteColor>>("Colors", static state => state.Bench.Gallery.Query.Colors.Map(static palette => palette.Colors),
            static (state, mix) => state.Bench.Gallery.Query.With(mix).Map(query => Asked(state, _ => query))).Drawn(static bound => Swatches(bound, weighed: true)) with {
            Shown = static state => state.Bench.Gallery.Query.Colors.IsSome,
            Help = "How much of the material each color covers.",
        },
        Row.Of<StudioState, double>("Color or texture",
            static state => state.Bench.Gallery.Query.Likeness is var held && held.Color + held.Texture > 0f ? Some((double)held.Texture / (held.Color + held.Texture)) : None,
            static (state, share) => Compared(state, held => held with {
                Color = (float)((held.Color + held.Texture) * (1d - share)), Texture = (float)((held.Color + held.Texture) * share),
            }),
            static _ => new Domain<double>.Measured(Scale.Percent)) with {
            Presets = [("Color", 0d), ("Both", (double)AppearanceSearch.Default.Texture / (AppearanceSearch.Default.Color + AppearanceSearch.Default.Texture)), ("Texture", 1d)],
            Shown = static state => state.Bench.Gallery.Query.Photo.IsSome,
            Help = "What counts when tiles are put in order.",
        },
        Row.Of<StudioState, bool>("Allow for the light", static state => Some(state.Bench.Gallery.Query.Likeness.Stops > 0f),
            static (state, allowed) => Compared(state, held => held with {
                Stops = allowed ? AppearanceSearch.Default.Stops : 0f, Tint = allowed ? AppearanceSearch.Default.Tint : 0f,
            })) with {
            Shown = static state => state.Bench.Gallery.Query.IsVisual,
            Help = "Match a color seen in shade, at dusk or under a lamp. Turn off to take colors as they stand.",
        },
        Row.Of(static (StudioState state) => state.Bench.Gallery.Query.Likeness.Unmatched) with {
            Name = "Ignore up to",
            Shown = static state => state.Bench.Gallery.Query.Photo.IsSome,
            Help = "Share of the marked part that may match nothing, such as a window or a car.",
        },
        Row.Of(static (StudioState state) => state.Bench.Gallery.Query.Likeness.Upright) with {
            Name = "Runs the same way",
            Shown = static state => state.Bench.Gallery.Query.Photo.IsSome,
            Help = "A pattern turned on its side counts as another one.",
        },
    ];

    private static readonly Seq<Row<StudioState>> s_tiles = [
        Row.Of(Property.Of(static (StudioState state) => state.Bench.Gallery.Width).Mapped(static width => width.Meters.ToDouble(),
            static meters => UnitsNet.Length.FromMeters(Quantities.Exact(meters))) with {
            Domain = static _ => new Domain<double>.Measured(Scale.Length.Above(double.Epsilon) with { Usual = Some((0.1d, 10d)) }),
        }) with {
            Name = "Every tile shows",
            Help = "The same real width in every tile, so sizes compare.",
            Presets = [("0.3 m", 0.3d), ("1 m", 1d), ("3 m", 3d)],
        },
        Row.Of(static (StudioState state) => state.Bench.Gallery.SelectionOnly) with {
            Name = "On the selection only",
            Shown = static state => !state.Wearing.IsEmpty && state.Wearing.Count < state.Materials.Count,
        },
    ];

    // --- [GROUPS]

    private static readonly Group<StudioState> s_asking = new() {
        Name = "Find by",
        Actions = [
            Row.Run<StudioState>("Photo…", static state => Browse(state)) with { Help = "Or drop one here." },
            Row.Run<StudioState>("Color…", static state => StockDialog.Color("Color to Find", state.Document)
                .Bind(color => Coloring(state, Palette.Of(color)))),
            Row.Run<StudioState>("Color From the Model", static state => Sampled(state)) with { Help = "Click a surface and look for its colors." },
        ],
        Content = static (snapshot, words) => snapshot.Targets.Head.ToSeq().Bind(state => Pictured(state, snapshot) + s_measures + s_likeness + s_tiles).Map(row => Kept(row, words)),
    };

    private static readonly Group<StudioState> s_controls = new() {
        Name = "Change in this material",
        Content = static (_, words) => words.Value.Map(Search.Of).ForAll(static asked => asked.Terms.IsEmpty) ? [] : Seq<Row<StudioState>>(StudioTools.Controls),
        Shown = static state => state.Finish.IsSome,
    };

    private static readonly Group<StudioState> s_found = new() {
        Key = new Key.Named(nameof(Found)),
        Content = static (snapshot, words) => snapshot.Targets.Head.ToSeq().Bind(state => Listed(Found(state, words.Value.IfNone("").Trim()), words)),
    };

    private static readonly Group<StudioState> s_folders = new(
        Row.Run<StudioState>("Choose the Studio Folder…", static state => SavedDesigns.Choose(state.Document)) with { Help = "Everyone who chooses this folder sees the designs kept in it." },
        Row.Run<StudioState>("Stop Using the Studio Folder", static _ => SavedDesigns.Share(None)) with { Shown = static _ => SavedDesigns.Studio.IsSome }) {
        Name = "Where designs are kept", Folded = true,
    };

    internal static Seq<Group<StudioState>> Groups { get; } = [s_asking, s_controls, s_found, s_folders];

    private static Row<StudioState> Kept(Row<StudioState> row, Bound<string> words) => row with { Terms = row.Terms + words.Value.ToSeq() };

    // --- [QUERY]

    private static StudioState Asked(StudioState state, Func<MaterialQuery, MaterialQuery> change)
        => state with { Bench = state.Bench with { Gallery = state.Bench.Gallery with { Query = change(state.Bench.Gallery.Query) } } };

    private static StudioState Marked(StudioState state, Func<PhotoRegion, PhotoRegion> change) => Asked(state, query => query with { Photo = query.Photo.Map(change) });

    private static StudioState Compared(StudioState state, Func<AppearanceSearch, AppearanceSearch> change) => Asked(state, query => query with { Likeness = change(query.Likeness) });

    private static Fin<StudioState> LeavingOut(StudioState state, Seq<PaletteColor> kept)
        => from region in state.Bench.Gallery.Query.Photo.ToFin(Fault.Of(RhinoReason.Missing, nameof(MaterialQuery.Photo)))
           from photo in state.Gallery.Photo.ToFin(Fault.Of(RhinoReason.Missing, region.File))
           from whole in photo.Whole(region)
           from some in Fault.Unless(!kept.IsEmpty, RhinoReason.Missing, nameof(Palette))
           select Marked(state, held => held with { LeftOut = whole.Palette.Colors.Filter(color => !kept.Exists(left => left.Oklab == color.Oklab)).Strict() });

    private static IO<Unit> Asking(StudioState state, Func<MaterialQuery, Fin<MaterialQuery>> change)
        => IO.lift(change(state.Bench.Gallery.Query)).Bind(query => state.Bring(bench => bench with { Gallery = bench.Gallery with { Query = query } }));

    private static IO<Unit> Coloring(StudioState state, Palette colors) => Asking(state, query => query.With(colors));

    private static IO<Unit> Browse(StudioState state)
        => StockDialog.File("Find by Photo", new FileRules(FileChoice.Open), state.Document).Bind(file => Asking(state, query => query.By(Some(file))));

    internal static Fin<IO<Unit>> Dropped(StudioState state, Seq<FileSystemInfo> files)
        => files.Traverse(static file => FilePath.From(file.FullName)).As().Bind(paths => paths switch {
            [var file] when IsPhoto(file) => Fin.Succ(Asking(state, query => query.By(Some(file))) >> StudioPanel.Open(state.Document, StudioTools.Find)),
            _ => MaterialFiles.Dropped(state, files),
        });

    private static bool IsPhoto(FilePath file)
        => MaterialSampling.Suggest(file).IsNone && file.Extension.Exists(static extension => ImageFile.Extensions.Contains(extension.To())
            && !string.Equals(extension.To(), ImageFormat.Exr.Extension, StringComparison.OrdinalIgnoreCase));

    private static IO<Unit> Sampled(StudioState state)
        => MainLoop.Turn >> Prompt.Of("Click a surface with the color you want", new PointRequest()
            .OnFaces(hit => hit.Object.Document?.RuntimeSerialNumber == state.Document.RuntimeSerialNumber), picked =>
                from hit in IO.lift(picked.Face.ToFin(Fault.Of(RhinoReason.Missing, nameof(FaceHit))))
                from material in new SurfaceTarget(hit.Piece.Object.Id, hit.Face).Material(state.Document)
                from look in new MaterialTile.Stored(MaterialEntry.Of(material)).Look(state.Document)
                from asked in Coloring(state, look.Palette)
                select unit).Ask(state.Document);

    // --- [RESULTS]

    private static FoundTiles Found(StudioState state, string words) {
        MaterialQuery query = state.Bench.Gallery.Query;
        MaterialSearch asked = new() { Words = words, Look = query.Look(state.Gallery.Photo).ToOption().Bind(identity), Likeness = query.Likeness };
        FoundTiles offered = new(Offered(state));
        return state.Gallery.Catalog.Filter(_ => asked.Words.Length > 0 || asked.Look.IsSome)
            .Map(made => made.Bind(catalog => catalog.Find(asked, offered.Tiles, state.Gallery.Looks, state.Finish.Map(held => (state.Identity, state.Title, held.Design))))
                .IfFail(error => offered with { Note = Some(error.Message) }))
            .IfNone(offered);
    }

    private static Seq<Row<StudioState>> Listed(FoundTiles found, Bound<string> words)
        => found.Note.Map(note => Kept(Row.Show<StudioState>(nameof(FoundTiles.Note), _ => new View.Text(note) { Role = TypeRole.Note }), words)).ToSeq()
            + Seq<Row<StudioState>>(Results(found, words.Value.Exists(static typed => !string.IsNullOrWhiteSpace(typed))));

    private static Seq<MaterialTile> Offered(StudioState state)
        => Own(state).Filter(tile => !state.Bench.Gallery.SelectionOnly || state.Wearing.IsEmpty || tile is not MaterialTile.Stored { Entry.Id: var id } || state.Wearing.Contains(id))
            + MaterialTile.Stock.All;

    private static Seq<MaterialTile> Own(StudioState state) => (state.Materials.Map(static MaterialTile (entry) => new MaterialTile.Stored(entry)) + state.Gallery.Saved).Strict();

    private static Items<StudioState, MaterialTile> Results(FoundTiles found, bool worded)
        => (Row.Each<StudioState, MaterialTile>("Materials", _ => Some(found.Tiles)) with {
            Ordered = false,
            Removable = false,
            Identity = Some<Func<MaterialTile, Key>>(static tile => tile.Key),
            Selected = Some<Field<StudioState>>(Row.Of<StudioState, Option<Key>>("Tile on the wall", static state => Some(state.Bench.Gallery.Tile),
                (state, key) => key.Traverse(id => found.Tiles.Find(tile => tile.Key == id).ToFin(Fault.Of(RhinoReason.Missing, id)).Bind(static tile => tile.Offered)).As()
                    .Map(subject => state with { Bench = state.Bench with { Gallery = state.Bench.Gallery with { Tile = key }, Tried = subject, Hovered = None } }))),
            Face = Faced,
            Indexed = Some<Func<StudioState, MaterialTile, IndexEntry>>(static (_, tile) => new IndexEntry(tile.Name.Cons(tile.Terms)) { Section = tile.Source }),
            Matched = Some<Func<StudioState, MaterialTile, Option<SearchMatch>>>((state, tile) => found.Matches.Find(tile.Key).Map(match => Answered(state, tile, match))),
            Followed = Some<Func<StudioState, MaterialTile, SearchFact, IO<Unit>>>(static (state, tile, _) => Taken(state, tile)),
            Hovered = Some<Func<StudioState, Option<MaterialTile>, IO<Unit>>>(static (state, tile) => IO.lift(tile.Traverse(static held => held.Offered).As())
                .Bind(subject => state.Bring(bench => bench with { Hovered = subject }))),
            Activated = Some<Func<StudioState, MaterialTile, IO<Unit>>>(Activated),
            Carried = Some<Func<StudioState, Seq<MaterialTile>, Func<EditPhase, IO<bool>>>>(static (state, tiles) => tiles.Head.Map(tile => Carried(state, tile)).IfNone(static () => static _ => IO.pure(false))),
            Viewed = Some<Func<StudioState, HashSet<Key>, IO<Unit>>>((state, _) => Cataloged(state) >> Measured(state, worded)),
            Renamed = Some<Func<StudioState, MaterialTile, Edit<string>, IO<Unit>>>(static (state, tile, edit) => when(edit.Phase == EditPhase.Commit,
                IO.lift(edit.From(Some(tile.Name))).Bind(name => Renamed(state, tile, name))).As()),
        }).Styled(arrangement: Some<Arrangement>(Tiles));

    private static Item<MaterialTile> Faced(StudioState state, MaterialTile tile)
        => new Item<MaterialTile>(tile.Name) {
            Section = tile.Source,
            Note = tile is MaterialTile.Stored { Entry.Finish: var finish } ? finish.Map(held => state.Units.Format(held.Width)) : None,
            Progress = Conversions.Present(state.Bench.Gallery.Query.IsVisual && tile.Given.IsNone && tile is not MaterialTile.Layered, tile).Bind(held => state.Gallery.Looks.Find(held).Match(
                Some: static look => look.Match(Succ: static _ => Option<Progress>.None, Fail: static error => Some<Progress>(new Progress.Failed(error))),
                None: static () => Some<Progress>(new Progress.Waiting()))),
            Actions = [
                Row.Run<MaterialTile>("Apply", held => Applied(state, held)) with { Shown = _ => state.Reach.Target(state).IsSome },
                Row.Run<MaterialTile>("Work on It", held => Taken(state, held)),
                Row.Run<MaterialTile>("Compare with This", held => held.Offered.Map(subject => state.Bring(bench => bench with { Rival = Some(subject) }))),
                Row.Run<MaterialTile>("Select Its Uses", held => Entry(held).Map(entry => new MaterialTarget.Uses(entry.Id).Select(state.Document).Map(static _ => unit))) with {
                    Shown = static held => held is MaterialTile.Stored,
                },
                Row.Run<MaterialTile>("Show in Rhino Materials", held => Entry(held).Map(entry => Contents.ShowMaterials(state.Document, [entry.Id]))) with {
                    Shown = static held => held is MaterialTile.Stored,
                },
                Keeping(state, "Keep in Mine", static () => Some(SavedDesigns.Mine)),
                Keeping(state, "Keep with This Model", static () => Some(SavedDesigns.Model)),
                Keeping(state, "Keep in the Studio Folder", static () => SavedDesigns.Studio),
                Row.Run<MaterialTile>("Delete", held => Saved(held).Map(preset => SavedDesigns.Library.Delete(Some(state.Document), preset, Some($"Delete {held.Name}")))) with {
                    Shown = static held => held is MaterialTile.Saved, Emphasis = Emphasis.Destructive,
                },
            ],
        }.Styled(picture: Some<ItemPicture>(tile.Picture(state)));

    // --- [REASONS]

    private static SearchMatch Answered(StudioState state, MaterialTile tile, MaterialMatch match)
        => new(Fraction.Clamped((float)match.Score)) {
            Facts = match.Why.Bind(clue => Reasons(state, tile, clue)) + (tile is MaterialTile.Stock ? [] : Seq(new SearchFact(tile.Source))),
        };

    private static Seq<SearchFact> Reasons(StudioState state, MaterialTile tile, MaterialClue clue)
        => clue switch {
            MaterialClue.Told { Fact: MaterialFact.Layer } => [],
            MaterialClue.Told { Text: var text, Place: var place } => tile.Name.Contains(text, StringComparison.OrdinalIgnoreCase) ? []
                : [new SearchFact(text) { Place = Conversions.Present(place.Length > 0, place) }],
            MaterialClue.Colored { Words: var words, Difference: var difference } => [new SearchFact(string.Join(' ', words)) {
                Share = Alike(difference.Distance), Color = difference.Matches.Head.Map(static pair => pair.Second.Color),
            }],
            MaterialClue.Alike { Difference: { Color: var color, Texture: var texture } } => [
                new SearchFact("color") { Share = Alike(color.Distance) },
                .. texture.Map(static held => new SearchFact("texture") { Share = Alike(held.Distance) }).ToSeq(),
                .. texture.Bind(static held => held.Coarseness).Bind(static times => times switch {
                    >= 1.3f => Some(string.Create(LocalText.Culture, $"about {times:0.#} times coarser")),
                    <= 1f / 1.3f => Some(string.Create(LocalText.Culture, $"about {1f / times:0.#} times finer")),
                    _ => Option<string>.None,
                }).Map(static size => new SearchFact(size)).ToSeq(),
                .. texture.Bind(static held => held.ImpliedWidth).Map(width => new SearchFact($"if the photo is {state.Units.Format(width)} wide")).ToSeq(),
            ],
        };

    private static Option<Fraction> Alike(float distance) => Some(Fraction.Clamped(1f - distance));

    // --- [TILES]

    private static Fin<MaterialEntry> Entry(MaterialTile tile)
        => tile is MaterialTile.Stored { Entry: var entry } ? entry : Fault.Of(RhinoReason.Missing, tile.Name);

    private static Fin<Preset<SavedDesign>> Saved(MaterialTile tile)
        => tile is MaterialTile.Saved { Preset: var preset } ? preset : Fault.Of(RhinoReason.Missing, tile.Name);

    private static Fin<IO<Unit>> Applied(StudioState state, MaterialTile tile)
        => (tile.Candidate, state.Reach.Target(state).ToFin(Fault.Of(RhinoReason.Missing, nameof(SurfaceTarget)))).Apply((candidate, target) => state.Assign(candidate, target)).As();

    private static IO<Unit> Taken(StudioState state, MaterialTile tile)
        => IO.lift(tile.Offered).Bind(subject => subject switch {
            Subject.Stored { Id: var id } => StudioState.Open(state.Document, id),
            Subject.Draft { Appearance: var appearance, Name: var name } => StudioState.Draft(state.Document, appearance, name),
            Subject.Selection => unitIO,
        });

    private static IO<Unit> Activated(StudioState state, MaterialTile tile)
        => (state.Bench.Tried.IsSome && state.Bench.Gallery.Tile == Some(tile.Key), state.Reach.Target(state).IsSome) switch {
            (false, _) => IO.lift(tile.Offered).Bind(subject => state.Bring(bench => bench with {
                Gallery = bench.Gallery with { Tile = Some(tile.Key) },
                Tried = Some(subject),
                Hovered = None,
            })),
            (true, true) => state.Bring(static bench => bench with { Hovered = None })
                >> StudioState.Read(state.Document).Bind(static shown => IO.lift(shown.Applied)).Bind(identity),
            (true, false) => Taken(state, tile),
        };

    private static Func<EditPhase, IO<bool>> Carried(StudioState state, MaterialTile tile)
        => new SurfaceTool(static hit => SurfaceTarget.Accepts(hit.Object),
            (hit, keys) => IO.lift(tile.Candidate).Bind(candidate => state.Assign(candidate, Reach.Under(state, hit, keys).Target))) {
            Hovered = (hit, keys) => IO.lift(hit.Traverse(_ => tile.Offered).As()).Bind(subject => state.Bring(bench => bench with {
                Carried = hit.Map(over => Reach.Under(state, over, keys)),
                Hovered = subject,
            })),
        }.Carried(state.Document);

    private static Command<MaterialTile> Keeping(StudioState state, string name, Func<Option<PresetLocation>> to)
        => Row.Run<MaterialTile>(name, tile =>
            from place in to().ToFin(Fault.Of(RhinoReason.Missing, nameof(SavedDesigns.Studio)))
            from design in tile.Design.ToFin(Fault.Of(RhinoReason.Unsupported, tile.Name)).Bind(identity)
            select tile.Kept(state.Document).Bind(kept => SavedDesigns.Keep(state.Document, design, tile.Name, kept, place))) with {
            Shown = tile => tile.IsDesign && to().Exists(place => tile is not MaterialTile.Saved { Preset.Location: var at } || at != Some(place)),
        };

    private static IO<Unit> Renamed(StudioState state, MaterialTile tile, string name)
        => tile switch {
            MaterialTile.Stored { Entry: var entry } => entry.Content(state.Document).Bind(content => StudioState.Renamed(content, name)),
            MaterialTile.Saved { Preset: var preset } =>
                SavedDesigns.Library.Save(Some(state.Document), preset with { Name = name }, Some($"Rename {tile.Name}")).Map(static _ => unit),
            MaterialTile.Stock or MaterialTile.Layered => IO.fail<Unit>(Fault.Of(RhinoReason.Unwritable, tile.Name)),
        };

    internal static Option<ItemPicture.Live> Picture(StudioState state, Candidate candidate) => MaterialTile.Picture(state, candidate);

    // --- [ASKED]

    internal static Seq<View> Chips(Snapshot<StudioState> snapshot)
        => snapshot.Targets.Head.ToSeq().Bind(static state =>
            state.Bench.Gallery.Query.Photo.Map(_ => Chip([new View.Text("Photo") { Role = TypeRole.Label }], "Stop looking for the photo",
                    Asking(state, static query => query.By(None)))).ToSeq()
                + state.Bench.Gallery.Query.Colors.ToSeq().Bind(palette => palette.Colors.Map(color => Chip([Patch(color)], "Stop looking for this color",
                    Asking(state, query => query.With(palette.Colors.Filter(held => held != color)))))));

    private static Seq<Row<StudioState>> Pictured(StudioState state, Snapshot<StudioState> snapshot)
        => (from region in state.Bench.Gallery.Query.Photo
            let view = state.Gallery.Photo.Filter(photo => photo.File == region.File).Match(
                Some: photo => PhotoRegion.Drawn(photo, s_photo.Member.In(snapshot), length => state.Units.Format(length)),
                None: () => new View.Text(state.Gallery.Opening.Bind(static held => held.Opened).Bind(static opened => opened.Match(Succ: static _ => Option<string>.None, Fail: static error => Some(error.Message)))
                    .IfNone($"Opening {Path.GetFileName(region.File.To())}")) { Role = TypeRole.Note })
            let refused = state.Gallery.Photo.Bind(photo => photo.Look(region).Match(Succ: static _ => Option<Error>.None, Fail: static error => Some(error)))
            select Seq<Row<StudioState>>(new Display<StudioState, View>((_, _) => Some(view)) { Name = nameof(MaterialQuery.Photo) })
                + refused.Map(Row<StudioState> (error) => Row.Show<StudioState>("Refused", _ => new View.Text(error.Message) { Role = TypeRole.Note })).ToSeq())
            .IfNone([]);

    private static View Swatches(Bound<Seq<PaletteColor>> bound, bool weighed) {
        Seq<PaletteColor> colors = bound.Value.IfNone([]);
        return new View.Flex(PhysicalAxis.Horizontal, colors.Map((color, index) => Chip([
            Patch(color),
            weighed && colors.Count > 1
                ? Form.Control(bound.Focused(mix => mix.At(index).Map(static held => (double)held.Share), (mix, share) => Weighed(mix, index, share), Some<Domain<double>>(new Domain<double>.Measured(Scale.Percent)))
                    with { Key = new Key.Ordinal((uint)index).Under(bound.Key), Name = "Share" }, Some(ControlKind.Scrub))
                : new View.Text(LocalText.Culture.Figure(color.Share, "P0")) { Role = TypeRole.Value },
        ], "Leave this color out", bound.Write(EditPhase.Commit, colors.Filter(held => held != color).Strict())))) { Wraps = true, Gap = Gap.Row };
    }

    private static Fin<Seq<PaletteColor>> Weighed(Seq<PaletteColor> mix, int index, double share)
        => from below in Fault.Unless(share < 1d, RhinoReason.OutOfRange, share)
           from shares in Shares.Of(mix.Map(static color => (double)color.Share))
           from moved in shares.With(index, share)
           select mix.Map((color, at) => color with { Share = (float)moved.Rows[at].Part }).Strict();

    private static View Patch(PaletteColor color)
        => ColorPicker.Patch(color.Color) with {
            Width = new Sizing.Fixed(new StyleLength { Controls = 0.6f }),
            Height = new Sizing.Fixed(new StyleLength { Controls = 0.6f }),
        };

    private static View Chip(Seq<View> face, string help, IO<Unit> remove)
        => new View.Flex(PhysicalAxis.Horizontal, face.Add(Buttons.Dismiss(new Key.Named(help), help, remove))) { Align = UnitPoint.Center, Style = StyleRole.Chip };

    // --- [CONTENTS]

    private static Preference<GalleryPosition> Place { get; } = Preference.Current(new GalleryPosition());

    internal static IO<Unit> Load => SavedDesigns.Load;

    private static Ref<GalleryContents> Held(RhinoDoc doc) => doc.RuntimeData.GetValue(typeof(GalleryContents), static _ => Ref(GalleryContents.Empty));

    internal static IO<GalleryContents> Read(RhinoDoc doc) => Held(doc).ValueIO;

    internal static HostEvent<Unit> Changed(RhinoDoc doc) => HostEvent.Of(Held(doc)).Signal();

    internal static IO<Unit> Follow(RhinoDoc doc, HostEvent<GalleryPosition> moved) {
        Ref<GalleryContents> contents = Held(doc);
        StateReading<Seq<Preset<SavedDesign>>> saved = SavedDesigns.Library.Of(Some(doc));
        IO<Unit> listed = from presets in saved.Read
                          let tiles = presets.Map(static preset => new MaterialTile.Saved(preset)).Strict()
                          from known in MaterialLooks.Know(tiles.Choose(static tile => tile.Preset.Value.ToOption().Bind(static design => design.Look).Map(look => (tile.Content, look))))
                          from kept in contents.Exchange(held => held with { Saved = tiles.Map(static MaterialTile (tile) => tile).Strict() })
                          select unit;
        IO<Unit> looked = MaterialLooks.Read.Bind(looks => contents.Exchange(held => held with { Looks = looks })).Map(static _ => unit);
        return from place in Place.Read
               from restored in StudioState.Bring(doc, bench => bench with { Gallery = place })
               from first in listed >> looked
               from relisted in HostEvent.Of(saved.Changed).PerTurn().Within(_ => listed >> StudioState.Read(doc).Bind(Cataloged), Rasm.RhinoCommon.Documents.Events.Delivery.Started)
               from measured in MaterialLooks.Changed.PerTurn().Within(_ => looked)
               from settled in moved.PerTurn().Within(_ => Settled(doc, contents), Rasm.RhinoCommon.Documents.Events.Delivery.Started)
               from opened in Scopes.Forked(Settled(doc, contents))
               select unit;
    }

    private static IO<Unit> Settled(RhinoDoc doc, Ref<GalleryContents> contents)
        => from before in StudioState.Read(doc)
           let query = before.Bench.Gallery.Query
           from opened in Opened(contents, query.Photo.Map(static region => region.File))
           from held in contents.ValueIO
           let seen = query.Photo.Bind(region => held.Photo.Filter(photo => photo.File == region.File).Bind(photo => photo.Whole(region).ToOption())) || query.Seen
           from kept in Place.Write(before.Bench.Gallery with { Query = query with { Seen = seen } })
           from cataloged in Cataloged(before)
           from measured in Measured(before, worded: false)
           select unit;

    private static IO<Unit> Measured(StudioState state, bool worded)
        => state.Bench.Gallery.Query.IsVisual ? MaterialLooks.Measure(state.Document, Offered(state)) : when(worded, MaterialLooks.Measure(state.Document, Own(state))).As();

    private static IO<Unit> Cataloged(StudioState state) {
        Ref<GalleryContents> contents = Held(state.Document);
        Seq<MaterialTile> own = Own(state);
        IO<Fin<TileCatalog>> made = MaterialBake.InBackground(TileCatalog.Of(own)).Map(static catalog => Fin.Succ(catalog))
            | @catch(static error => IO.pure(Fin.Fail<TileCatalog>(error)));
        return from prior in contents.Exchange(held => held.Own == Some(own) ? held : held with { Own = Some(own) })
               from started in when(prior.Own != Some(own), IO.lift(() => ignore(Session.StartAsync(made.Bind(catalog =>
                   contents.Exchange(held => held.Own == Some(own) ? held with { Catalog = Some(catalog) } : held)).Map(static _ => unit))))).As()
               select unit;
    }

    private static IO<Unit> Opened(Ref<GalleryContents> contents, Option<FilePath> file)
        => contents.Exchange(held => held.Opening.Map(static row => row.File) == file ? held
                : held with { Opening = file.Map(static path => (File: path, Opened: Option<Fin<Photo>>.None)) })
            .Bind(prior => when(prior.Opening.Map(static row => row.File) != file,
                IO.lift(() => prior.Photo.Iter(static photo => photo.Picture.Dispose()))
                >> file.Traverse(path => (Photo.Open(path).Map(static photo => Fin.Succ(photo)) | @catch(static error => IO.pure(Fin.Fail<Photo>(error))))
                    .Bind(photo => contents.Exchange(held => held.Opening.Exists(row => row.File == path)
                        ? held with { Opening = Some((File: path, Opened: Some(photo))) } : held))).As().Map(static _ => unit)).As());
}

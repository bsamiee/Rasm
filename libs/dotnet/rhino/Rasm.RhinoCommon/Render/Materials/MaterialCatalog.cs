using System.Globalization;
using System.Runtime.CompilerServices;
using System.Text;
using Rasm.Imaging.Files;
using Rasm.Imaging.Materials;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Materials;
using Rasm.RhinoCommon.Display.Conduits;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.PlugIns;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.StockDialogs;
using Rasm.RhinoCommon.Viewport;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Styling;
using Rasm.Storage.Digests;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Render;
using SkiaSharp;

namespace Rasm.RhinoCommon.Render.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record MaterialVariety(MaterialStage Stage, MaterialPreset Preset) {
    public string Name => MaterialForm.Titled(Preset.Name);

    public Fin<MaterialDesign> Design => MetalMaterial.Varied(Stage, Preset);

    internal Key Key => new Key.Named($"{Stage.Name}.{Preset.Name}");

    internal Seq<string> Terms => [
        Name, MaterialForm.Titled(Stage.Name),
        .. toSeq(Stage.Parts).Choose(part => Preset.Names.TryGetValue(part.Path, out string? named) ? Some(MaterialForm.Titled(named)) : None),
        .. Preset.Source.ToSeq(),
    ];
}

public sealed record MaterialCatalog(RhinoDoc Document, Seq<Guid> Selected, Seq<MetalMaterial> Kept, Option<MetalMaterial> Edited, Option<MaterialDesign> Design) {
    private static readonly ConditionalWeakTable<RhinoDoc, Atom<Seq<ObjectLook>>> s_looks = [];
    private static readonly ConditionalWeakTable<RhinoDoc, Atom<Option<MaterialDesign>>> s_hovered = [];

    private static readonly Seq<(MaterialStage Stage, Seq<MaterialVariety> Varieties)> s_substances = toSeq(MaterialListing.Current.Stages)
        .Filter(static stage => stage.Role is material_role.substance && !stage.Presets.IsEmpty)
        .Map(static stage => (stage, toSeq(stage.Presets).Map(preset => new MaterialVariety(stage, preset)).Strict())).Strict();

    private static readonly Arrangement.Gallery s_gallery = new() {
        Tile = new Sizing.Share(Fraction.Create(1f / 3f)), Spacing = new Metric.Points(4f), RowHeight = Some<Func<int, Metric>>(static _ => new Metric.Points(96f)),
    };

    // --- [INTERFACE]

    public static RhinoInterface<MaterialCatalog> Shown(Type identity, TimeProvider clock)
        => new(identity, new(
            new Tool<MaterialCatalog>("Materials", new Group<MaterialCatalog> {
                Content = static (snapshot, _, _, query) => snapshot.Targets.Head.ToSeq().Bind(catalog => Offered(query.Value.IfNone(""), snapshot.Format.Culture)),
            }) {
                Actions = [Row.Run<MaterialCatalog>("Open Design", static catalog => Asked(FileChoice.Open, "Open Design", catalog.Document).Bind(static file => IO.lift(() => Opened(file.To()))).Bind(catalog.Assign))],
            },
            new Tool<MaterialCatalog>("This File", new Group<MaterialCatalog> { Content = static (snapshot, _, _, _) => snapshot.Targets.Head.ToSeq().Bind(static catalog => catalog.Listed) }),
            new Tool<MaterialCatalog>("Edit", MaterialForm.Steps.Under<MaterialCatalog>(static catalog => catalog.Design, static (catalog, design) => catalog with { Design = Some(design) })) {
                Shown = static catalog => catalog.Design.IsSome,
                Actions = [Row.Run<MaterialCatalog>("Save Design", static catalog => IO.lift(catalog.Design.ToFin(Fault.Of(RhinoReason.Missing, nameof(Design)))).Bind(design =>
                    Asked(FileChoice.Save, "Save Design", catalog.Document).Bind(file => FilePublication.Write(file, stream => IO.lift(() => stream.Write(Encoding.UTF8.GetBytes(design.To())))))))],
            }) {
            Switcher = new Arrangement.Tabs(),
            LivePictures = new() { Concurrency = 1 },
            Dropped = Some<Func<MaterialCatalog, Seq<FileSystemInfo>, Fin<IO<Unit>>>>(static (catalog, files) =>
                files.Traverse(static file => Opened(file.FullName)).As().Map(designs => designs.IterM(catalog.Assign))),
        }, Of) {
            Clock = clock,
            Observe = static (doc, _) => new ViewConduit {
                Binding = new ConduitBinding.Bound(doc, [new ViewportSet.Every(ViewTypeFilter.All, Details: true)]), LiveOnly = true, Looks = Some(Looks(doc)),
            }.Enable(new Redraw.AllViews(Deferred: true)),
        };

    private static IO<FilePath> Asked(FileChoice choice, string title, RhinoDoc doc)
        => new ValueDialog<FilePath>(LocalText.Of(title), ValueKind.File(new FileRules(choice) { Kinds = [("Design", ["json"])] })).Ask(Some(doc));

    private static Fin<MaterialDesign> Opened(string path) => MaterialDesign.From(File.ReadAllText(path));

    private static Atom<Seq<ObjectLook>> Looks(RhinoDoc doc) => s_looks.GetValue(doc, static _ => Atom(Seq<ObjectLook>()));

    private static Atom<Option<MaterialDesign>> Hovered(RhinoDoc doc) => s_hovered.GetValue(doc, static _ => Atom(Option<MaterialDesign>.None));

    // --- [ROWS]

    private static Seq<Row<MaterialCatalog>> Offered(string text, CultureInfo culture) {
        Search search = Search.Of(text.Trim());
        return s_substances.Map(substance => (substance.Stage, Varieties: substance.Varieties
                .Filter(variety => search.Terms.IsEmpty || variety.Terms.Exists(term => search.Matches(term, culture))).Strict()))
            .Filter(static substance => !substance.Varieties.IsEmpty)
            .Map(static substance => Tiles(substance.Stage.Name, MaterialForm.Titled(substance.Stage.Name), _ => substance.Varieties, static variety => variety.Key,
                static variety => variety.Design, static (_, variety) => new Item<MaterialVariety>(variety.Name) {
                    Terms = variety.Terms,
                    Note = Some(string.Create(CultureInfo.CurrentCulture, $"{variety.Stage.Width:0.##} m")),
                    Picture = Some<ItemPicture>(new ItemPicture.Live(variety, size => IO.lift(() => variety.Design).Bind(design => Pictured(design, size)))),
                })).Strict();
    }

    private Seq<Row<MaterialCatalog>> Listed
        => [Tiles("kept", "This File", static catalog => catalog.Kept, static material => new Key.Named(material.Id.ToString("D")),
            static material => material.Binding.Read(), static (_, material) => new Item<MetalMaterial>(material.Name) {
                Picture = Some<ItemPicture>(new ItemPicture.Live((material.Id, material.Binding.State), size => IO.lift(() => material.Binding.Read()).Bind(design => Pictured(design, size)))),
            })];

    private static Row<MaterialCatalog> Tiles<T>(string key, string name, Func<MaterialCatalog, Seq<T>> rows, Func<T, Key> identity, Func<T, Fin<MaterialDesign>> design,
        Func<MaterialCatalog, T, Item<T>> face) where T : notnull
        => new Group<MaterialCatalog>(new Items<MaterialCatalog, T>(new(new Key.Named(key), name, catalog => Some(rows(catalog)))) {
            Arrangement = s_gallery,
            Ordered = false, Removable = false,
            Identity = Some(identity),
            Hovered = Some<Func<MaterialCatalog, Option<T>, IO<Unit>>>((catalog, item) => IO.lift(() => item.Traverse(design).As()).Bind(catalog.Try)),
            Activated = Some<Func<MaterialCatalog, T, IO<Unit>>>((catalog, item) => IO.lift(() => design(item)).Bind(catalog.Assign)),
            Face = face,
        }) { Name = name, Key = new Key.Named($"{key}[]"), Arrangement = s_gallery };

    // --- [PICTURES]

    private static IO<Rasm.Skia.Media.ImageSource> Pictured(MaterialDesign design, SKSizeI size)
        => from root in IO.lift(HostLifecycle.SettingsDirectory)
           let side = int.Max(size.Width, size.Height)
           from file in IO.lift(FilePath.From(Path.Join(root.To(), nameof(MaterialCatalog), $"{ContentKeys.Of(nameof(MaterialCatalog), stream =>
               stream.Text(design.To()).Text(MaterialListing.Current.Digest).Integer(side)):x32}{RasterCodec.Png.Suffix}")))
           from drawn in unless(File.Exists(file.To()),
               from library in MaterialLibrary.Default
               from picture in library.Pictured(design, side)
               from encoded in IO.lift(MaterialTexture.Displayed(picture))
               from written in FilePublication.Write(file, stream => new ImageFile.Raster(encoded, Alpha: true, new RasterCodec.Png(Wide: false)).Write(FileMetadata.Empty, stream), durability: Durability.Atomic)
               select written).As()
           from source in IO.lift(() => Rasm.Skia.Media.ImageSource.Encoded.Validated(SKData.Create(file.To())))
           select (Rasm.Skia.Media.ImageSource)source;

    // --- [WALL]

    private IO<Unit> Try(Option<MaterialDesign> design)
        => from hovered in Hovered(Document).SwapIO(_ => design)
           from tried in design.Filter(_ => !Selected.IsEmpty).Match(
               Some: held => MaterialBake.Of(held, MaterialDetail.Moving).Bind(bake => IO.lift(() => {
                   Material worn = new();
                   _ = bake.Written(worn, Document.ModelUnits);
                   return new ObjectLook(new ObjectScope { Objects = Selected }, [new LookEffect.Shaded(worn)]);
               })).OnMainThread.Bind(look => when(Hovered(Document).Value.Exists(held.Equals), Looks(Document).SwapIO(_ => Seq(look)).Map(unit)).As()),
               None: () => Looks(Document).SwapIO(static _ => []).Map(unit))
           select unit;

    private IO<Unit> Assign(MaterialDesign design)
        => (from material in MetalMaterial.Shared(Document, design)
            from rows in Scopes.Acquired(IO.lift(() => Selected.Map(id => new ObjRef(Document, id)).Strict()))
            from assigned in rows.IsEmpty
                ? Contents.Attach(Document, material) >> Contents.Select(Document, RenderContentKind.Material, [material.Id])
                : Contents.Assign(Document, material, new ContentTarget.Objects(rows))
            from cleared in Try(None)
            select unit).Bracket().OnMainThread;

    // --- [STATE]

    public static StateSource<MaterialCatalog> Of(RhinoDoc doc)
        => new(Read(doc).Map(static catalog => Seq(catalog)),
            (DocumentEvents.SelectionChanged.In(doc).Signal() + DocumentEvents.AttributesChanged.In(doc).Signal()
                + ContentEvent.Family.Of<ContentEvent.Changed>().In(doc).Signal()).PerTurn().Signal().Feed,
            commit => from current in Read(doc)
                      from next in IO.lift(() => commit.Change(current))
                      from written in when(next.Design != current.Design, Commits.Commit(doc, commit.Name,
                          current.Edited.Traverse(material => next.Design.Traverse(design => material.Binding.Change(_ => design)).As()).As()).Map(static _ => unit)).As()
                      select unit);

    private static IO<MaterialCatalog> Read(RhinoDoc doc)
        => from selection in Selection.Read(doc)
           from catalog in IO.lift(() => {
               Seq<Guid> selected = selection.Objects.Map(static row => row.Id).Strict();
               Option<MetalMaterial> edited = selected.Choose(id => Optional(doc.Objects.FindId(id)?.GetRenderMaterial(frontMaterial: true) as MetalMaterial)).Head;
               return new MaterialCatalog(doc, selected, toSeq(doc.RenderMaterials.OfType<MetalMaterial>()).Strict(), edited, edited.Map(static material => material.Binding.State));
           }).OnMainThread
           select catalog;
}

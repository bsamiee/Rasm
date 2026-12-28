using System.Collections.Concurrent;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics.CodeAnalysis;
using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.RhinoCommon.Render.Lighting;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.RhinoCommon.UI.Views;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.Render;
using SuperLinq;

namespace Rasm.RhinoCommon.Render.Content;

// --- [TYPES] ---------------------------------------------------------------------------

public enum UngroupReach { Content, Descendants, Unused }

public readonly union ContentRef(Guid, int, string);

public closed record ContentSource {
    public sealed record Type(Guid TypeId) : ContentSource;
    public sealed record Library(FilePath File) : ContentSource;
    public sealed record Xml([StringSyntax(StringSyntaxAttribute.Xml)] string Text) : ContentSource;
    public sealed record Copy(RenderContent Content) : ContentSource;
    public sealed record Instance(RenderContent Content) : ContentSource;
    public sealed record Basic(Material Material) : ContentSource;
    public sealed record Physical(RenderMaterial Material, RenderTexture.TextureGeneration Textures = RenderTexture.TextureGeneration.Allow) : ContentSource;
    public sealed record Image(FilePath File) : ContentSource;
    public sealed record Raster(System.Drawing.Bitmap Pixels) : ContentSource;
    public sealed record Environment(SimulatedEnvironment Simulation) : ContentSource;
    public sealed record Panorama(
        FilePath File, SimulatedEnvironment.BackgroundProjections Projection = SimulatedEnvironment.BackgroundProjections.Spherical) : ContentSource;
    public sealed record Sky(bool DocumentSun, double Intensity) : ContentSource;
}

public closed record ContentReplacement {
    public sealed record With(RenderContent Content) : ContentReplacement;
    public sealed record OfType(Guid TypeId, bool KeepParameters = true) : ContentReplacement;
}

public sealed record ContentBrowser(RenderContentKind Kinds) {
    public Option<Guid> Type { get; init; }
    public Option<Guid> Instance { get; init; }
    public Utilities.ContentNewExistingFlags Flags { get; init; }
    public Option<string> Category { get; init; }
    public Seq<string> Categories { get; init; }
    public Seq<Guid> Types { get; init; }

    public IO<(Utilities.ContentNewExistingResults Choice, Seq<Guid> Contents)> Show(RhinoDoc doc)
        => IO.lift(() => Utilities.ShowContentNewExistingBrowser(
                doc, Conversions.Unset(Type), Conversions.Unset(Instance), Kinds, Flags, Conversions.Unset(Category), Categories, Types, out Guid[] contents) switch {
                    Utilities.ContentNewExistingResults.None => Fin.Fail<(Utilities.ContentNewExistingResults Choice, Seq<Guid> Contents)>(Errors.Cancelled),
                    var choice => (Choice: choice, Contents: toSeq(contents)),
                }).OnMainThread;
}

public sealed record ContentChange(uint Document, RenderContentKind Kind, Option<Guid> Content) {
    public bool Covers(Guid id) => Content.ForAll(content => content == id);
}

public sealed record ContentRows<TRow> where TRow : notnull {
    internal ContentRows(Seq<(Guid Id, TRow Row)> held) => (Held, Rows) = (held, held.Map(static entry => entry.Row).Strict());

    internal Seq<(Guid Id, TRow Row)> Held { get; }

    public Seq<TRow> Rows { get; }

    public Option<TRow> Find(Guid id) => Held.Find(entry => entry.Id == id).Map(static entry => entry.Row);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Contents {
    private sealed record ContentTable(
        Type Type, RenderContentKind Kind, Func<RhinoDoc, IEnumerable<RenderContent>> Rows,
        Func<RhinoDoc, RenderContent, bool> Add, Func<RhinoDoc, RenderContent, bool> Remove) {
        public static ContentTable Of<T>(
            RenderContentKind kind, Func<RhinoDoc, IEnumerable<T>> rows, Func<RhinoDoc, T, bool> add, Func<RhinoDoc, T, bool> remove) where T : RenderContent
            => new(typeof(T), kind, rows, (doc, content) => content is T typed && add(doc, typed), (doc, content) => content is T typed && remove(doc, typed));

        public bool Holds(RenderContent content) => Type.IsInstanceOfType(content);

        public bool Serves(Type wanted) => Type.IsAssignableFrom(wanted) || wanted.IsAssignableFrom(Type);
    }

    private static readonly Seq<ContentTable> s_tables = [
        ContentTable.Of(RenderContentKind.Material, static doc => doc.RenderMaterials,
            static (doc, content) => doc.RenderMaterials.Add(content), static (doc, content) => doc.RenderMaterials.Remove(content)),
        ContentTable.Of(RenderContentKind.Environment, static doc => doc.RenderEnvironments,
            static (doc, content) => doc.RenderEnvironments.Add(content), static (doc, content) => doc.RenderEnvironments.Remove(content)),
        ContentTable.Of(RenderContentKind.Texture, static doc => doc.RenderTextures,
            static (doc, content) => doc.RenderTextures.Add(content), static (doc, content) => doc.RenderTextures.Remove(content)),
    ];

    private static readonly ConditionalWeakTable<RenderContent, Action> s_pending = [];

    private static readonly Seq<string> s_gains = ["intensity", "multiplier", "rdk-texture-adjust-multiplier"];

    internal static bool Covers(RenderContentKind kinds, RenderContent content) => s_tables.Exists(table => kinds.HasFlag(table.Kind) && table.Holds(content));

    private static Fin<ContentTable> Table(RenderContent content) => s_tables.Find(table => table.Holds(content)).ToFin(Fault.Of(RhinoReason.Mismatched, (content.Id, content.GetType())));

    private static Seq<RenderContent> Listed(RhinoDoc doc, Func<ContentTable, bool> tables) => s_tables.Filter(tables).Bind(table => Conversions.Rows(table.Rows(doc)));

    public static Seq<T> Listed<T>(RhinoDoc doc) where T : RenderContent
        => Listed(doc, static table => table.Serves(typeof(T))).Choose(static content => Optional(content as T)).Strict();

    internal static bool Lists<T>(RenderContentKind kind) where T : RenderContent => s_tables.Exists(table => table.Kind == kind && table.Serves(typeof(T)));

    public static Option<T> Live<T>(RhinoDoc doc, Guid id) where T : RenderContent
        => Optional(RenderContent.FromId(doc, id) as T).Filter(content => Conversions.Serial(Top(content).DocumentOwner) == Some(doc.RuntimeSerialNumber));

    private static RenderContent Top(RenderContent content) => content.TopLevelParent ?? content;

    private static Seq<string> Slots(RenderContent content)
        => toSeq(LanguageExt.List.unfold(content, static held => Optional(held.Parent).Map(parent => (held.ChildSlotName, parent)))).Rev().Strict();

    public static Seq<RenderContent> Children(RenderContent content)
        => toSeq(LanguageExt.List.unfold(Optional(content.FirstChild), static child => child.Map(static held => (held, Optional(held.NextSibling))))).Strict();

    public static Seq<RenderContent> Tree(RenderContent root) => toSeq(SuperEnumerable.TraverseDepthFirst(root, static item => Children(item))).Strict();

    public static Seq<RenderMaterial> Materials(RhinoObject owner, Option<ComponentIndex> picked = default) {
        Seq<ComponentIndex> parts = picked.Match(Some: static part => Seq(part), None: () => ComponentIndex.Unset.Cons(Conversions.Rows(owner.SubobjectMaterialComponents)));
        Option<RenderMaterial> back = picked.Exists(static part => part.IsSet) ? None : Optional(owner.GetRenderMaterial(frontMaterial: false));
        return toSeq((parts.Choose(part => Optional(owner.GetRenderMaterial(part))) + back.ToSeq()).DistinctBy(static material => material.Id));
    }

    [Description("Rows of the material table that stand for these materials, or for one that takes its look from them")]
    internal static Seq<Material> Assigned(RhinoDoc doc, Seq<Guid> materials) {
        FrozenSet<Guid> shown = (materials + Listed<RenderMaterial>(doc).Filter(held => held is IAppearanceContent { Follows: var followed } && followed.Exists(source => materials.Exists(id => id == source)))
            .Map(static held => held.Id)).ToFrozenSet();
        return toSeq(doc.Materials).Filter(row => !row.IsDeleted && !row.IsReference && shown.Contains(row.RenderMaterialInstanceId)).Strict();
    }

    [Description("How many objects and layers wear a material, or one that takes its look from it. It is right as soon as an edit is made, where Rhino counts the uses of a content later. A face painted on its own is not counted")]
    public static IO<int> Uses(RhinoDoc doc, Guid material) => IO.lift(() => Assigned(doc, [material]).Sum(static row => row.UseCount)).OnMainThread;

    private static IO<T> Changing<T>(RhinoDoc doc, IO<T> body)
        => (Scopes.Acquired(IO.lift(() => doc.RenderMaterials.BeginChange(RenderContent.ChangeContexts.Program)), _ => IO.lift(doc.RenderMaterials.EndChange)) >> body).Bracket();

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "set_AutoDelete")]
    internal static extern void SetOwnership(RenderContent content, bool owned);

    // --- [CHANGES]

    private static readonly HostEvent<ContentChange> s_removed = new(nameof(RenderContent.ContentDeleted), static deliver => Scopes.Attached(
        from leaving in IO.lift(static () => new ConcurrentDictionary<Guid, ContentChange>())
        from before in HostEvent.Of<RenderContentEventArgs>(static h => RenderContent.ContentDeleting += h, static h => RenderContent.ContentDeleting -= h)
            .Choose(static args => Touched(args.Content).Map(change => (args.Content.Id, Change: change)))
            .Subscribe(row => leaving[row.Id] = row.Change)
        from after in HostEvent.Of<RenderContentEventArgs>(static h => RenderContent.ContentDeleted += h, static h => RenderContent.ContentDeleted -= h)
            .Choose(args => Optional(args.Content).Bind(content => leaving.TryRemove(content.Id, out ContentChange? change) ? Some(change) : None))
            .Subscribe(deliver)
        select unit));

    private static readonly HostEvent<ContentChange> s_described =
        RenderEvents.ContentTextChanged.WithHeadless().Choose(static text => text.Document.Bind(doc => Live<RenderContent>(doc, text.Content)).Bind(Touched))
        + RenderEvents.ContentAutoDeletion.WithHeadless().Choose(static change => change.Document.Bind(doc => Live<RenderContent>(doc, change.Content)).Bind(Touched))
        | HostEvent.Empty<ContentChange>();

    public static DocumentEvent<ContentChange> Changes { get; } = new(
        nameof(Changes),
        (HostEvent.Of<RenderContentEventArgs>(static h => RenderContent.ContentAdded += h, static h => RenderContent.ContentAdded -= h).Choose(static args => Touched(args.Content))
            + HostEvent.Of<RenderContentEventArgs>(static h => RenderContent.ContentRenamed += h, static h => RenderContent.ContentRenamed -= h).Choose(static args => Touched(args.Content))
            + HostEvent.Of<RenderContentEventArgs>(static h => RenderContent.ContentReplaced += h, static h => RenderContent.ContentReplaced -= h).Choose(static args => Touched(args.Content))
            + HostEvent.Of<RenderContentChangedEventArgs>(static h => RenderContent.ContentChanged += h, static h => RenderContent.ContentChanged -= h)
                .Choose(static args => Touched(args.Content))
            + s_removed
            + s_described
            + DocumentEvents.ContentsChanged.Choose(static table => Conversions.Serial(table.Change.Document).ToSeq().Bind(document => table.Change switch {
                RhinoDoc.RenderMaterialAssignmentChangedEventArgs assigned => Seq(assigned.OldRenderMaterial, assigned.NewRenderMaterial)
                    .Choose(static id => Conversions.Present(id)).Map(id => new ContentChange(document, table.Kind, Some(id))),
                { EventType: RhinoDoc.RenderContentTableEventType.Loaded or RhinoDoc.RenderContentTableEventType.Cleared } => Seq(new ContentChange(document, table.Kind, None)),
                _ => [],
            }))).Subscribe,
        static change => Some(change.Document));

    private static Option<ContentChange> Touched(RenderContent? content)
        => from top in Optional(content).Map(Top)
           from document in Conversions.Serial(top.DocumentOwner)
           from table in s_tables.Find(held => held.Holds(top))
           select new ContentChange(document, table.Kind, Some(top.Id));

    // --- [FINDING]

    public static IO<Seq<T>> Rows<T>(RhinoDoc doc) where T : RenderContent => IO.lift(() => Listed<T>(doc)).OnMainThread;

    [Description("A row for each content of a document. A content that changes has its own row read again, and the others stay as they were read")]
    public static ReadModel<ContentRows<TRow>> Rows<T, TRow>(Func<T, TRow> read) where T : RenderContent where TRow : notnull {
        return new(HostEvent.Empty<uint>(), All) {
            Updates = doc => Changes.In(doc).Choose(change => Conversions.Present(Lists<T>(change.Kind), change.Content))
                .Choose(named => Some((ContentRows<TRow> rows) => named.Match(Some: id => IO.lift(() => Reread(doc, rows, id)), None: () => All(doc)))),
        };

        IO<ContentRows<TRow>> All(RhinoDoc doc) => Rows<T>(doc).Map(contents => new ContentRows<TRow>(contents.Map(content => (content.Id, Row: read(content))).Strict()));

        ContentRows<TRow> Reread(RhinoDoc doc, ContentRows<TRow> rows, Guid id) {
            Seq<(Guid Id, TRow Row)> live = Live<T>(doc, id).Map(content => (Id: id, Row: read(content))).ToSeq();
            return new(rows.Find(id).IsSome ? rows.Held.Bind(entry => entry.Id == id ? live : Seq(entry)).Strict() : rows.Held + live);
        }
    }

    public static IO<Option<T>> TryFind<T>(RhinoDoc doc, ContentRef address) where T : RenderContent
        => IO.lift(Fin<Option<T>> () => address switch {
            Guid id => Live<T>(doc, id),
            int index => Conversions.Present(index).Bind(at => Listed<T>(doc).At(at)),
            string name => Listed<T>(doc).Filter(content => string.Equals(content.Name, name, StringComparison.Ordinal)).Take(2).Strict() switch {
                [] => Option<T>.None,
                [var only] => Some(only),
                _ => Fault.Of(RhinoReason.Repeated, name),
            },
        }).OnMainThread;

    public static IO<T> Find<T>(RhinoDoc doc, ContentRef address) where T : RenderContent {
        object? wanted = address.Value;
        return TryFind<T>(doc, address).Bind(found => IO.lift(found.ToFin(Fault.Of(RhinoReason.Missing, (typeof(T), wanted)))));
    }

    public static Fin<RenderContent> ChildAt(RenderContent content, params Seq<string> slots)
        => slots.FoldM(content, static (held, slot) => Conversions.Required(held.FindChild(slot), subject: (held.Id, slot))).As();

    // --- [MAKING]

    public static IO<T> Add<T>(RhinoDoc doc, IO<T> create) where T : RenderContent
        => Pending(create).Bind(made => Attach(doc, made).Map(_ => made)).Bracket().OnMainThread;

    public static IO<RenderContent> Create(RhinoDoc doc, ContentSource source, Option<string> name = default)
        => Scopes.Transfer(source switch {
            ContentSource.Type { TypeId: var id } => Calls.Of(() => RenderContentType.NewContentFromTypeId(id, doc)),
            ContentSource.Library { File: var file } => Calls.Of(() => RenderContent.LoadFromFile(file.To())),
            ContentSource.Xml { Text: var text } => Calls.Of(() => RenderContent.FromXml(text, doc)).Map(static content => {
                SetOwnership(content, owned: true);
                return content;
            }),
            ContentSource.Copy { Content: var content } => Calls.Of(content.MakeCopy),
            ContentSource.Instance { Content: var content } => Calls.Of(content.MakeGroupInstance),
            ContentSource.Basic { Material: var material } => Calls.Of<RenderContent>(() => RenderMaterial.FromMaterial(material, doc)),
            ContentSource.Physical { Material: IAppearanceContent held, Textures: var textures } => held.Physical(doc, textures).Map<RenderContent>(identity),
            ContentSource.Physical { Material: var material, Textures: var textures } =>
                IO.lift(() => (Native: material.TypeId == ContentUuids.PhysicallyBasedMaterialType, Owner: material.DocumentAssoc ?? doc))
                    .Bind(origin => origin switch {
                        { Native: true } when origin.Owner.RuntimeSerialNumber == doc.RuntimeSerialNumber => Calls.Of(material.MakeCopy),
                        { Native: true } => PhysicalMaterial.Read(material).Bind(state => state.Create(doc, Some(material.Name))).Map<RenderContent>(identity),
                        _ => when(textures is RenderTexture.TextureGeneration.Allow, Prepare(origin.Owner, [material])).As()
                            >> Scopes.Acquired(Calls.Of(() => material.ConvertToPhysicallyBased(textures)?.Material))
                                .Bind(physical => Calls.Of<RenderContent>(() => RenderMaterial.FromMaterial(physical, doc))).Bracket().OnMainThread,
                    }),
            ContentSource.Image { File: var file } => use(() => new SimulatedTexture(doc) { Filename = file.To() })
                .Bind(simulated => Calls.Of<RenderContent>(() => RenderTexture.NewBitmapTexture(simulated, doc))).Bracket(),
            ContentSource.Raster { Pixels: var pixels } => Calls.Of<RenderContent>(() => RenderTexture.NewBitmapTexture(pixels, doc)),
            ContentSource.Environment { Simulation: var simulation } => Calls.Of<RenderContent>(() => RenderEnvironment.NewBasicEnvironment(simulation, doc)),
            ContentSource.Panorama { File: var file, Projection: var projection } =>
                (from image in use(() => new SimulatedTexture(doc) { Filename = file.To() })
                 from simulation in use(() => new SimulatedEnvironment { BackgroundImage = image, BackgroundProjection = projection })
                 from made in Calls.Of<RenderContent>(() => RenderEnvironment.NewBasicEnvironment(simulation, doc))
                 select made).Bracket(),
            ContentSource.Sky { DocumentSun: var sun, Intensity: var intensity } => Scopes.Transfer(Create(doc, new ContentSource.Type(ContentUuids.BasicEnvironmentType)), basic =>
                from environment in IO.lift(() => Conversions.Cast<RenderEnvironment>(basic, basic.TypeId))
                let slot = environment.TextureChildSlotName
                from childed in Edit(basic, Child(new ContentSource.Type(ContentUuids.PhysicalSkyTextureType), slot))
                from sky in IO.lift(() => ChildAt(basic, slot))
                from gain in Gain(sky)
                from lit in Write(sky, ("use-document-sun", sun), (gain.Parameter, intensity))
                select basic),
        }, created =>
            from associated in IO.lift(() => created.DocumentAssoc ??= doc)
            from named in (name || Optional(source as ContentSource.Panorama).Map(static panorama => Path.GetFileNameWithoutExtension(panorama.File.To())))
                .Traverse(title => IO.lift(() => created.SetName(title, renameEvents: false, ensureNameUnique: false))).As()
            select created).OnMainThread;

    internal static IO<(string Parameter, double Value)> Gain(RenderContent texture, Option<Seq<string>> named = default) {
        Seq<string> parameters = named.IfNone(s_gains);
        return parameters.FoldM(Option<(string Parameter, double Value)>.None, (found, parameter) => found.IsSome
                ? IO.pure(found)
                : texture.ReadParameter<double>(parameter).Map(value => value.Map(held => (Parameter: parameter, Value: held))))
            .Bind(found => IO.lift(() => Conversions.Required(found, subject: (texture.Id, parameters))));
    }

    // --- [DOCUMENT]

    public static IO<T> Pending<T>(IO<T> create) where T : RenderContent
        => Scopes.Acquired(create.Bind(static content => IO.lift(() =>
            (Content: content, Pending: content.DocumentOwner is null && s_pending.TryAdd(content, content.Dispose))).OnMainThread),
            static held => when(held.Pending, IO.lift(() => {
                _ = s_pending.Remove(held.Content, out Action? release);
                release?.Invoke();
            }).OnMainThread).As()).Map(static held => held.Content);

    private static bool Adopted(RenderContent content, bool accepted) {
        _ = accepted && s_pending.Remove(content);
        return accepted;
    }

    public static IO<Unit> BeforeRender<T>(Func<T, IO<Unit>> prepare) where T : RenderContent
        => DocumentEvents.Each(doc => {
            Rhino.DocObjects.Tables.RuntimeDocumentDataTable data = doc.RuntimeData;
            (Type, Guid) key = (typeof(RenderContent), typeof(T).GUID);
            Func<RenderContent, CancellationToken, Task> run = (content, token) =>
                IO.lift(() => Conversions.Cast<T>(content, doc.RuntimeSerialNumber)).Bind(prepare).RunAsync(token).AsTask();
            return Scopes.Acquired(IO.lift(() => ignore(data[key] = run)), _ =>
                IO.lift(() => ignore(ReferenceEquals(data.TryGetValue<Func<RenderContent, CancellationToken, Task>>(key), run) && data.Remove(key))).OnMainThread);
        }, HeadlessSources.All, coalesce: false).Scoped();

    public static IO<Unit> Ready(RhinoDoc doc, Option<RenderMaterial> materialOverride = default)
        => RenderSettingsSource.Read(doc, settings => use(() => settings.GroundPlane).Map(ground => {
            Seq<RenderContent> materials = materialOverride.Match(
                Some: static material => Seq<RenderContent>(material),
                None: () => Worn(doc).Map<RenderContent>(identity));
            return (materials + Listed<RenderTexture>(doc).Filter(static texture => texture.UseCount() > 0).Map<RenderContent>(identity)
                + RenderEnvironments.ForRendering(doc, settings).Choose(static row => row.Environment.Map<RenderContent>(identity))
                + Conversions.Present(ground.Enabled, ground.MaterialInstanceId).Bind(id => Optional<RenderContent>(doc.RenderMaterials.Find(id))).ToSeq()).Strict();
        }).Bracket()).Bind(active => Prepare(doc, active));

    internal static Seq<RenderMaterial> Worn(RhinoDoc doc) {
        FrozenSet<Guid> assigned = toSeq(doc.Materials).Filter(static row => !row.IsDeleted).Map(static row => row.RenderMaterialInstanceId).ToFrozenSet();
        return Listed<RenderMaterial>(doc).Filter(material => assigned.Contains(material.Id) || material.UseCount() > 0).Strict();
    }

    private static IO<Unit> Prepare(RhinoDoc doc, Seq<RenderContent> roots)
        => IO.lift(() => roots.Distinct().Bind(Tree).Choose(content =>
            Optional(doc.RuntimeData.TryGetValue<Func<RenderContent, CancellationToken, Task>>((typeof(RenderContent), content.TypeId)))
                .Map(prepare => IO.liftAsync(env => prepare(content, env.Token).ToUnit()))
                || Optional(content as IAppearanceContent).Map(static held => held.Prepare())).Strict())
            .OnMainThread.Bind(static work => work.IterM(identity));

    public static IO<Unit> Attach(RhinoDoc doc, params Seq<RenderContent> contents) {
        return IO.lift(() => contents.Distinct().Map(Fin<Option<(RenderContent Content, ContentTable Table)>> (RenderContent content) => content.DocumentOwner switch {
            null => Table(content).Map(table => Some((Content: content, Table: table))),
            { RuntimeSerialNumber: var serial } when serial == doc.RuntimeSerialNumber => Option<(RenderContent Content, ContentTable Table)>.None,
            var owner => Fault.Of(RhinoReason.Mismatched, (content.Id, doc.RuntimeSerialNumber, owner.RuntimeSerialNumber)),
        }).Traverse(identity).As())
            .Bind(rows => rows.Somes() switch {
                [] => unitIO,
                var floating => Commits.Commit(doc, floating[0].Content.Name, Added(floating)).Map(static _ => unit),
            }).OnMainThread;

        IO<Unit> Added(Seq<(RenderContent Content, ContentTable Table)> floating) {
            IO<Unit> added = Changing(doc, floating.IterM(row => EditTransaction.Created(
                Calls.Accepted(() => Adopted(row.Content, row.Table.Add(doc, row.Content))).Map(_ => row.Content.Id),
                id => IO.lift(() => Live<RenderContent>(doc, id)).Bind(live => live.Traverse(held =>
                    Calls.Accepted(() => row.Table.Remove(doc, held)) >> IO.lift(held.Dispose)).As().Map(static _ => unit))).Map(static _ => unit)));
            return floating.Count switch {
                1 => added,
                _ => Batch(added, floating.Count),
            };
        }
    }

    public static IO<Unit> Remove(RhinoDoc doc, params Seq<RenderContent> contents)
        => contents.Distinct().Strict() switch {
            [] => unitIO,
            [var first, ..] and var leaving => Commits.Commit(doc, first.Name,
                Released(doc, leaving.Map(static content => content.Id).ToFrozenSet()) >> Changing(doc, leaving.IterM(content => Removed(doc, content)))).Map(static _ => unit).OnMainThread,
        };

    private static IO<Unit> Released(RhinoDoc doc, FrozenSet<Guid> leaving)
        => from layers in IO.lift(() => Conversions.Rows(doc.Layers).Filter(layer => !layer.IsDeleted && !layer.IsReference
               && Optional(layer.RenderMaterial).Exists(worn => leaving.Contains(worn.Id))).Map(static layer => layer.Id).Strict())
           from bared in layers.IterM(id => Layers.Table.Put(doc, id, [LayerSteps.Material(doc, None)]).Map(static _ => unit))
           from uses in RenderEnvironments.Read(doc)
           let lit = uses.Filter(row => row.Content.Exists(leaving.Contains)).Map(static row => row with { Content = None, Overrides = false }).Strict()
           from unlit in unless(lit.IsEmpty, RenderEnvironments.Write(doc, lit)).As()
           from grounded in RenderSettingsSource.Read(doc, static settings => settings.GroundPlane, ground => Fin.Succ(leaving.Contains(ground.MaterialInstanceId)))
           from cleared in when(grounded, RenderSettingsSource.Edit(doc, RenderSettingsSource.Part(static settings => settings.GroundPlane,
               Step.Set(static (GroundPlane ground) => ground.MaterialInstanceId, Guid.Empty)))).As()
           select unit;

    private static IO<Unit> Removed(RhinoDoc doc, RenderContent content)
        => IO.lift(Table(content)).Bind(table => Undoable(doc, undo => undo.ModifyContent(content), EditTransaction.Recorded(
            Scopes.Acquired(IO.pure(content), static held => when(IO.lift(() => held.DocumentOwner is null), IO.lift(held.Dispose)).As()),
            Calls.Accepted(() => table.Remove(doc, content)).Map(static _ => unit),
            (held, _) => Calls.Accepted(() => table.Add(doc, held)).Map(static _ => unit))));

    [Description("Takes out what nothing in the model shows, of the contents named or of all, and answers which contents went. One that is named goes as soon as the edit that let go of it is made, where Rhino counts uses later. RhinoDoc.Purge also clears the wallpaper of every named view, whatever it is asked for")]
    public static IO<Seq<Guid>> Purge(RhinoDoc doc, RenderContentKind kinds, Option<Seq<Guid>> among = default)
        => (from used in Used(doc)
            from unused in IO.lift(() => Listed(doc, table => kinds.HasFlag(table.Kind)).Filter(content => !content.IsReference() && !used.Contains(content.Id)
                && among.Match(Some: named => named.Exists(id => id == content.Id), None: () => content.UseCount() is 0)).Strict())
            let ids = unused.Map(static content => content.Id).Strict()
            from removed in Remove(doc, unused)
            select ids).OnMainThread;

    [Description("What objects, layers, the ground and the environments show, with what those take their look from, as Rhino counts uses later than the edit that changed them")]
    public static IO<FrozenSet<Guid>> Used(RhinoDoc doc)
        => from grounded in RenderSettingsSource.Read(doc, static settings => settings.GroundPlane, static ground => Fin.Succ(ground.MaterialInstanceId))
           from lit in RenderEnvironments.Read(doc)
           from standing in ObjectTarget.All.Every(ObjectType.AnyObject).In(doc)
           from worn in IO.lift(() => (standing.Bind(static owner => Materials(owner))
               + Conversions.Rows(doc.Layers).Filter(static layer => !layer.IsDeleted).Choose(static layer => Optional(layer.RenderMaterial))).Strict())
           select (worn.Map(static material => material.Id) + worn.Choose(static material => Optional(material as IAppearanceContent)).Choose(static held => held.Follows)
               + lit.Choose(static row => row.Content)).Add(grounded).ToFrozenSet();

    // --- [EDITS]

    public static IO<RenderContent> Edit(RenderContent content, params Seq<Step<RenderContent>> steps)
        => Edited(content, steps, doc => Recorded(doc, content, Changed(content, RenderContent.ChangeContexts.Program, steps)));

    public static IO<RenderContent> Write(RenderContent content, params Seq<(string Name, object Value)> parameters)
        => Edited(content, Written(parameters), doc => Recorded(
            doc, content, undo => parameters.ForAll(row => undo.TweakContent(content, row.Name)),
            parameters.MapM(row => content.ReadParameter<object>(row.Name).Map(value => value.Map(found => (row.Name, Value: found)))),
            Changed(content, RenderContent.ChangeContexts.Program, Written(parameters)),
            static (target, prior) => Changed(target, RenderContent.ChangeContexts.Program, Written(prior.Somes()))));

    private static Seq<Step<RenderContent>> Written(Seq<(string Name, object Value)> parameters)
        => parameters.Map(row => Step.Write<RenderContent>(target => target.WriteParameter(row.Name, row.Value))).Strict();

    private static IO<RenderContent> Edited(RenderContent content, Seq<Step<RenderContent>> steps, Func<RhinoDoc, IO<RenderContent>> recorded)
        => steps.IsEmpty ? IO.pure(content) : IO.lift(() => Optional(content.DocumentOwner)).Bind(owner => owner.Match(
            Some: recorded,
            None: () => Changed(content, RenderContent.ChangeContexts.Ignore, steps))).OnMainThread;

    private static IO<RenderContent> Recorded(RhinoDoc doc, RenderContent content, IO<RenderContent> edit)
        => Recorded(doc, content, undo => undo.ModifyContent(content), Pending(Calls.Of(() => Top(content).MakeCopy())), edit, (target, prior) => IO.lift(() => Swapped(doc, Top(target), prior)));

    private static IO<RenderContent> Recorded<TPrior>(
        RhinoDoc doc, RenderContent content, Func<ContentUndoHelper, bool> record, IO<TPrior> prior, IO<RenderContent> edit, Func<RenderContent, TPrior, IO<RenderContent>> restore)
        => Commits.Commit(doc, content.Name, Undoable(doc, record,
            Restorable(doc, content, prior, Changing(doc, edit), (target, held) => Changing(doc, restore(target, held)).Map(static _ => unit))));

    private static IO<T> Undoable<T>(RhinoDoc doc, Func<ContentUndoHelper, bool> record, IO<T> edit)
        => (from undo in use(() => new ContentUndoHelper(doc))
            from recorded in Calls.Accepted(() => !doc.UndoRecordingIsActive || record(undo))
            from edited in edit
            select edited).Bracket();

    internal static IO<T> Restorable<TPrior, T>(RhinoDoc doc, RenderContent content, IO<TPrior> prior, IO<T> write, Func<RenderContent, TPrior, IO<Unit>> restore)
        => IO.lift(() => (Top: Top(content).Id, Slots: Slots(content))).Bind(place => EditTransaction.Recorded(prior, write, (held, _) => IO.lift(() => Live<RenderContent>(doc, place.Top))
            .Bind(live => live.Traverse(top => IO.lift(() => ChildAt(top, place.Slots)).Bind(target => restore(target, held))).As().Map(static _ => unit))));

    private static Fin<RenderContent> Swapped(RhinoDoc doc, RenderContent content, RenderContent by) {
        Guid id = content.Id;
        return Fault.Unless(Adopted(by, content.Replace(by)), RhinoReason.Declined, id).Bind(_ => {
            SetOwnership(by, owned: false);
            return Live<RenderContent>(doc, id).ToFin(Fault.Of(RhinoReason.Missing, id));
        });
    }

    internal static RenderContent.ChangeContexts Context(RenderContent content)
        => content.DocumentOwner is null ? RenderContent.ChangeContexts.Ignore : RenderContent.ChangeContexts.Program;

    internal static IO<RenderContent> Changed(RenderContent content, RenderContent.ChangeContexts context, Seq<Step<RenderContent>> steps)
        => (Scopes.Acquired(IO.lift(() => content.BeginChange(context)), _ => IO.lift(content.EndChange)) >> EditStage.InPlace<RenderContent>().Apply(content, steps)).Bracket();

    public static IO<RenderContent> Replace(RenderContent content, ContentReplacement by)
        => Calls.Of(() => content.DocumentOwner).Bind(doc => Recorded(doc, content, by switch {
            ContentReplacement.With { Content: var replacement } => IO.lift(() => Swapped(doc, content, replacement)),
            ContentReplacement.OfType { TypeId: var type, KeepParameters: var keep } => Calls.Of(() => Utilities.ChangeContentType(content, type, keep)),
        })).OnMainThread;

    public static IO<Unit> Save(RenderContent content, FilePath file, RenderContent.EmbedFilesChoice embed = RenderContent.EmbedFilesChoice.AlwaysEmbed)
        => Calls.Accepted(() => content.SaveToFile(file.To(), embed)).OnMainThread;

    public static unsafe IO<Unit> Refresh(RenderContent content)
        => IO.lift(() => Native.Value<byte>(content, _ => HostNative.rhino_content_refresh((CRhRdkContent*)content.CppPointer), content)).Map(static _ => unit).OnMainThread;

    public static uint Hash(RenderContent content, CrcRenderHashFlags flags = CrcRenderHashFlags.Normal, Seq<string> excluded = default, Option<LinearWorkflow> workflow = default)
        => workflow.Match(
            Some: held => content.RenderHashExclude(flags | CrcRenderHashFlags.ExcludeLinearWorkflow, string.Join(';', excluded), held),
            None: () => content.RenderHashExclude(flags, string.Join(';', excluded)));

    public static Step<RenderContent> Child(ContentSource source, string slot, params Seq<Step<RenderContent>> edits)
        => new(target => (from doc in IO.lift(() => Conversions.Required(target.DocumentAssoc, subject: (target.Id, slot)))
                          from child in Pending(Create(doc, source))
                          from ready in edits switch {
                              [] => IO.pure(child),
                              _ => Changed(child, RenderContent.ChangeContexts.Ignore, edits),
                          }
                          from set in Calls.Accepted(() => Adopted(ready, target.SetChild(ready, slot)))
                          select target).Bracket().OnMainThread, (Source: source, Slot: slot));

    public static Step<RenderContent> Ungrouped(UngroupReach reach = UngroupReach.Content)
        => new(content => Calls.Accepted(() => reach switch {
            UngroupReach.Content => content.Ungroup(),
            UngroupReach.Descendants => content.UngroupRecursive(),
            UngroupReach.Unused => content.SmartUngroupRecursive(),
        }).Map(_ => content), reach);

    // --- [EDITOR]

    public static IO<Unit> ShowMaterials(RhinoDoc doc, Seq<Guid> materials = default)
        => new HostPanel(Rhino.UI.PanelIds.Materials).Show(doc)
            >> when(!materials.IsEmpty, Select(doc, RenderContentKind.Material, materials)).As();

    public static unsafe IO<Seq<Guid>> Selection(RhinoDoc doc, RenderContentKind kind)
        => IO.lift(() => Native.Rows<Guid, Guid>(kind, identity, rows => HostNative.rhino_content_selection_read(doc.RuntimeSerialNumber, (rhino_content_kind)kind, *rows)))
            .OnMainThread;

    public static unsafe IO<Unit> Select(RhinoDoc doc, RenderContentKind kind, Seq<Guid> contents)
        => IO.lift(() => Native.Value<byte>((kind, contents), _ => {
            fixed (Guid* ids = contents.AsSpan())
                return HostNative.rhino_content_selection_set(doc.RuntimeSerialNumber, (rhino_content_kind)kind, ids, (nuint)contents.Count);
        })).Map(static _ => unit).OnMainThread;

    public static unsafe IO<T> Batch<T>(IO<T> work, Option<int> expectedChanges = default, bool waitCursor = false)
        => iff(
            IO.lift(static () => Native.Available),
            Native.Acquire((expectedChanges, waitCursor), (session, handle) => HostNative.rhino_content_hold_add(session, Conversions.Unset(expectedChanges), waitCursor, handle))
                .Bind(_ => work).Bracket(),
            work).As();
}

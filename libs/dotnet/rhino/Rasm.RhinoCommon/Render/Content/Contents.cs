using System.Collections.Generic;
using System.Diagnostics.CodeAnalysis;
using System.Runtime.CompilerServices;
using Rasm.Data.Files;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.Content;

// --- [TYPES] ---------------------------------------------------------------------------

public enum UngroupReach { Content, Descendants, Unused }

// --- [MODELS] --------------------------------------------------------------------------

public closed record ContentSource {
    public sealed record Type(Guid TypeId) : ContentSource;

    public sealed record Library(FilePath File) : ContentSource;

    public sealed record Xml([StringSyntax(StringSyntaxAttribute.Xml)] string Text) : ContentSource;

    public sealed record Copy(RenderContent Content) : ContentSource;

    public sealed record Instance(RenderContent Content) : ContentSource;

    public sealed record Basic(Material Material) : ContentSource;

    public sealed record Physical(RenderMaterial Material, RenderTexture.TextureGeneration Textures = RenderTexture.TextureGeneration.Allow) : ContentSource;

    public sealed record Image(FilePath File) : ContentSource;

    public sealed record Bitmap(System.Drawing.Bitmap Pixels) : ContentSource;

    public sealed record Environment(SimulatedEnvironment Simulation) : ContentSource;

    public sealed record Sky(bool DocumentSun, double Intensity) : ContentSource;
}

public closed record ContentReplacement {
    public sealed record With(RenderContent Content) : ContentReplacement;

    public sealed record OfType(Guid TypeId, bool KeepParameters = true) : ContentReplacement;
}

public closed record ContentTarget {
    public sealed record Objects(Seq<ObjRef> Rows) : ContentTarget {
        public RenderMaterial.AssignToSubFaceChoices Faces { get; init; } = RenderMaterial.AssignToSubFaceChoices.Keep;
        public RenderMaterial.AssignToBlockChoices Blocks { get; init; } = RenderMaterial.AssignToBlockChoices.Always;
        public bool Interactive { get; init; }
    }

    public sealed record Layers(Seq<ComponentRef<Layer>> Rows) : ContentTarget;

    public sealed record Ground : ContentTarget;

    public sealed record Surroundings(RenderSettings.EnvironmentUsage Usage, bool Overrides = true) : ContentTarget;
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

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Contents {

    // --- [TABLES]

    private sealed record ContentTable(
        RenderContentKind Kind, PurgeFilter Purged, Func<RenderContent, bool> Holds, Func<RhinoDoc, IEnumerable<RenderContent>> Rows,
        Func<RhinoDoc, RenderContent, bool> Add, Action<RhinoDoc> Begin, Action<RhinoDoc> End) {
        public static ContentTable Of<T>(
            RenderContentKind kind, PurgeFilter purged, Func<RhinoDoc, IEnumerable<T>> rows, Func<RhinoDoc, T, bool> add, Action<RhinoDoc> begin, Action<RhinoDoc> end)
            where T : RenderContent
            => new(kind, purged, static content => content is T, rows, (doc, content) => content is T typed && add(doc, typed), begin, end);
    }

    private static readonly Seq<ContentTable> s_tables = [
        ContentTable.Of<RenderMaterial>(RenderContentKind.Material, PurgeFilter.Materials, static doc => doc.RenderMaterials, static (doc, content) => doc.RenderMaterials.Add(content),
            static doc => doc.RenderMaterials.BeginChange(RenderContent.ChangeContexts.Program), static doc => doc.RenderMaterials.EndChange()),
        ContentTable.Of<RenderEnvironment>(RenderContentKind.Environment, PurgeFilter.Environments, static doc => doc.RenderEnvironments, static (doc, content) => doc.RenderEnvironments.Add(content),
            static doc => doc.RenderEnvironments.BeginChange(RenderContent.ChangeContexts.Program), static doc => doc.RenderEnvironments.EndChange()),
        ContentTable.Of<RenderTexture>(RenderContentKind.Texture, PurgeFilter.Textures, static doc => doc.RenderTextures, static (doc, content) => doc.RenderTextures.Add(content),
            static doc => doc.RenderTextures.BeginChange(RenderContent.ChangeContexts.Program), static doc => doc.RenderTextures.EndChange()),
    ];

    private static readonly Seq<string> s_gains = ["intensity", "multiplier", "rdk-texture-adjust-multiplier"];

    private const string DocumentSun = "use-document-sun";

    internal static RenderContentKind KindOf(RenderContent content) => Table(content).Map(static table => table.Kind).IfFail(RenderContentKind.None);

    private static Fin<ContentTable> Table(RenderContent content)
        => s_tables.Find(table => table.Holds(content)).ToFin(Fault.Of(RhinoReason.Mismatched, (content.Id, content.GetType())));

    private static IEnumerable<RenderContent> Listed(RhinoDoc doc, RenderContentKind kinds) => s_tables.AsEnumerable().Where(table => kinds.HasFlag(table.Kind)).SelectMany(table => table.Rows(doc));

    private static IO<T> Changing<T>(RhinoDoc doc, ContentTable table, IO<T> body)
        => (Products.Acquired(IO.lift(() => table.Begin(doc)), _ => IO.lift(() => table.End(doc))) >> body).Bracket();

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "set_AutoDelete")]
    private static extern void AutoDelete(RenderContent content, bool autoDelete);

    [UnsafeAccessor(UnsafeAccessorKind.Field)]
    internal static extern ref int RuntimeSerialNumber(RenderContent content);

    internal static IO<RenderContent> Kept(RenderContent content) => IO.lift(() => AutoDelete(content, autoDelete: false)).Map(_ => content);

    // --- [SOURCES]

    public static IO<RenderContent> Create(RhinoDoc doc, ContentSource source, Option<string> name = default)
        => source switch {
            ContentSource.Type { TypeId: var id } => Made(source, name, () => RenderContentType.NewContentFromTypeId(id, doc), IO.pure),
            ContentSource.Library { File: var file } => Made(source, name, () => RenderContent.LoadFromFile(file.To()), Kept),
            ContentSource.Xml { Text: var text } => Made(source, name, () => RenderContent.FromXml(text, doc), Kept),
            ContentSource.Copy { Content: var content } => Made(source, name, content.MakeCopy, IO.pure),
            ContentSource.Instance { Content: var content } => Made(source, name, content.MakeGroupInstance, IO.pure),
            ContentSource.Basic { Material: var material } => Made(source, name, () => RenderMaterial.CreateBasicMaterial(material, doc), IO.pure),
            ContentSource.Physical { Material: var material, Textures: var textures } =>
                Made(source, name, () => RenderMaterial.CreateBasicMaterial(material.ConvertToPhysicallyBased(textures).Material, doc), IO.pure),
            ContentSource.Image { File: var file } => use(() => new SimulatedTexture(doc) { Filename = file.To() })
                .Bind(simulated => Made(source, name, () => RenderTexture.NewBitmapTexture(simulated, doc), IO.pure))
                .Bracket(),
            ContentSource.Bitmap { Pixels: var pixels } => Made(source, name, () => RenderTexture.NewBitmapTexture(pixels, doc), IO.pure),
            ContentSource.Environment { Simulation: var simulation } => Made(source, name, () => RenderEnvironment.NewBasicEnvironment(simulation, doc), IO.pure),
            ContentSource.Sky { DocumentSun: var sun, Intensity: var intensity } => Made(source, name, () => RenderContentType.NewContentFromTypeId(ContentUuids.BasicEnvironmentType, doc), created =>
                from environment in IO.lift(() => Conversions.Cast<RenderEnvironment>(created, source))
                let slot = environment.TextureChildSlotName
                from childed in Edit(created, RenderContent.ChangeContexts.Program, Child(new ContentSource.Type(ContentUuids.PhysicalSkyTextureType), slot))
                from sky in IO.lift(() => Conversions.Required(created.FindChild(slot), subject: (created.Id, slot)))
                from gain in s_gains.FoldM(Option<string>.None, (found, parameter) => found.IsSome
                        ? IO.pure(found)
                        : new ParameterOwner.Content(sky).Read<double>(parameter).Map(held => held.Map(_ => parameter)))
                    .Bind(found => IO.lift(() => Conversions.Required(found, subject: (sky.Id, s_gains))))
                from lit in Edit(sky, RenderContent.ChangeContexts.Program,
                    Step.Write<RenderContent>(texture => new ParameterOwner.Content(texture).Write(DocumentSun, sun)),
                    Step.Write<RenderContent>(texture => new ParameterOwner.Content(texture).Write(gain, intensity)))
                select created),
        };

    private static IO<RenderContent> Made(ContentSource source, Option<string> name, Func<RenderContent?> make, Func<RenderContent, IO<RenderContent>> then)
        => (from made in Products.Acquired(IO.lift(() => Conversions.Required(make(), subject: source)))
            from named in name.Traverse(title => IO.lift(() => made.SetName(title, renameEvents: false, ensureNameUnique: false))).As()
            from finished in then(made)
            select finished).BracketFail();

    // --- [ROWS]

    public static IO<Seq<RenderContent>> Rows(RhinoDoc doc, RenderContentKind kinds) => IO.lift(() => toSeq(Listed(doc, kinds)).Strict());

    public static IO<RenderContent> Resolve(RhinoDoc doc, RenderContentKind kinds, ComponentRef<RenderContent> row, Seq<string> slots = default)
        => IO.lift(() => (row switch {
            ComponentRef<RenderContent>.ById { Id: var id } => Fin.Succ(Optional(RenderContent.FromId(doc, id)).Filter(found => kinds.HasFlag(KindOf(found)))),
            ComponentRef<RenderContent>.ByIndex { Index: var index } => Fin.Succ(Optional(Listed(doc, kinds).ElementAtOrDefault(index))),
            ComponentRef<RenderContent>.ByName { Name: var name } => toSeq(Listed(doc, kinds).Where(content => string.Equals(content.Name, name, StringComparison.Ordinal)).Take(2)) switch {
                [_, _] => Fault.Of(RhinoReason.Repeated, (kinds, name)),
                var named => Fin.Succ(named.Head),
            },
        })
            .Bind(found => Conversions.Required(found, subject: (kinds, row)))
            .Bind(top => slots.FoldM(top, static (content, slot) => Conversions.Required(content.FindChild(slot), subject: (content.Id, slot))).As()));

    // --- [DOCUMENT]

    public static IO<Unit> Attach(RhinoDoc doc, params Seq<RenderContent> contents)
        => IO.lift(() => contents.Traverse(content => Table(content).Map(table => (Content: content, Table: table))).As())
            .Bind(rows => rows.Head.Traverse(first => Changing(doc, first.Table, Products.Each(rows.Map(row => Products.Accepted(() => row.Table.Add(doc, row.Content)))))).As())
            .Map(static _ => unit);

    public static IO<Unit> Assign(RhinoDoc doc, RenderContent content, ContentTarget target)
        => from attached in when(!Optional(content.DocumentOwner).Exists(owner => owner.RuntimeSerialNumber == doc.RuntimeSerialNumber), Attach(doc, content)).As()
           from assigned in (content, target) switch {
               (RenderMaterial material, ContentTarget.Objects { Rows: var rows, Faces: var faces, Blocks: var blocks, Interactive: var interactive }) =>
                   Products.Accepted(() => material.AssignTo(rows, faces, blocks, interactive)),
               (RenderMaterial material, ContentTarget.Layers { Rows: var rows }) => rows.MapM(row => Layers.Table.Put(doc, Some(row), [
                   Step.Set<Layer, RenderMaterial>(static layer => layer.RenderMaterial, static (layer, value) => layer.RenderMaterial = value, material)])).Map(static _ => unit),
               (RenderMaterial material, ContentTarget.Ground) => Surrounded(doc, settings => use(() => settings.GroundPlane).Bind(ground => IO.lift(() => ground.MaterialInstanceId = material.Id)).Map(static _ => unit)),
               (RenderEnvironment environment, ContentTarget.Surroundings { Usage: var usage, Overrides: var overrides }) => Surrounded(doc, settings =>
                   (IO.lift(() => settings.SetRenderEnvironment(usage, environment)) >> IO.lift(() => settings.SetRenderEnvironmentOverride(usage, overrides))).As()),
               (_, ContentTarget.Objects or ContentTarget.Layers or ContentTarget.Ground or ContentTarget.Surroundings) =>
                   IO.fail<Unit>(Fault.Of(RhinoReason.Mismatched, (KindOf(content), target))),
           }
           select unit;

    private static IO<Unit> Surrounded(RhinoDoc doc, Func<RenderSettings, IO<Unit>> edit)
        => (from settings in use(() => doc.RenderSettings)
            from edited in edit(settings)
            from written in IO.lift(() => doc.RenderSettings = settings)
            select unit).Bracket();

    public static IO<Seq<Guid>> Purge(RhinoDoc doc, RenderContentKind kinds)
        => from before in Rows(doc, kinds)
           let tables = s_tables.Filter(table => kinds.HasFlag(table.Kind))
           from purged in tables.Head.Traverse(first => Changing(doc, first, IO.lift(() => doc.Purge(tables.Fold(PurgeFilter.None, static (filter, table) => filter | table.Purged), quiet: true)))).As()
           from after in Rows(doc, kinds)
           let remaining = toHashSet(after.Map(static content => content.Id))
           select before.Map(static content => content.Id).Filter(id => !remaining.Contains(id)).Strict();

    // --- [EDITS]

    public static IO<RenderContent> Edit(RenderContent content, RenderContent.ChangeContexts context, params Seq<Step<RenderContent>> steps)
        => (from owner in IO.lift(() => Optional(content.DocumentOwner))
            from undo in owner.Traverse(static doc => use(() => new ContentUndoHelper(doc))).As()
            from recorded in IO.lift(() => undo.Iter(held => held.ModifyContent(content)))
            from table in IO.lift(Table(content))
            let edit = Products.Acquired(IO.lift(() => content.BeginChange(context)), _ => IO.lift(content.EndChange)) >> EditStage.InPlace<RenderContent>().Apply(content, steps)
            from edited in owner.Match(Some: doc => Changing(doc, table, edit.As()), None: () => edit.As())
            select edited).Bracket();

    public static IO<RenderContent> Replace(RenderContent content, ContentReplacement by)
        => by switch {
            ContentReplacement.With { Content: var replacement } => Products.Accepted(() => content.Replace(replacement)).Map(_ => replacement),
            ContentReplacement.OfType { TypeId: var type, KeepParameters: var keep } => Products.Of(() => Utilities.ChangeContentType(content, type, keep)),
        };

    public static IO<Unit> Save(RenderContent content, FilePath file, RenderContent.EmbedFilesChoice embed = RenderContent.EmbedFilesChoice.AlwaysEmbed)
        => Products.Accepted(() => content.SaveToFile(file.To(), embed));

    public static uint Hash(RenderContent content, CrcRenderHashFlags flags = CrcRenderHashFlags.Normal, Seq<string> excluded = default, Option<LinearWorkflow> workflow = default)
        => workflow.Match(
            Some: held => content.RenderHashExclude(flags, string.Join(';', excluded), held),
            None: () => content.RenderHashExclude(flags, string.Join(';', excluded)));

    public static Step<RenderContent> Child(ContentSource source, string slot)
        => new(target => (from doc in IO.lift(() => Conversions.Required(target.DocumentAssoc, subject: (target.Id, slot)))
                          from child in Products.Acquired(Create(doc, source))
                          from set in Products.Accepted(() => target.SetChild(child, slot))
                          select target).BracketFail(), (Source: source, Slot: slot));

    public static Step<RenderContent> Ungrouped(UngroupReach reach = UngroupReach.Content)
        => new(content => Products.Accepted(() => reach switch {
            UngroupReach.Content => content.Ungroup(),
            UngroupReach.Descendants => content.UngroupRecursive(),
            UngroupReach.Unused => content.SmartUngroupRecursive(),
        }).Map(_ => content), reach);

    // --- [EDITOR]

    public static unsafe IO<Seq<Guid>> Selection(RhinoDoc doc, RenderContentKind kind)
        => IO.lift(() => Native.Rows<Guid, Guid>(kind, static id => id, rows => HostNative.rasm_rhino_content_selection_read(doc.RuntimeSerialNumber, (rasm_rhino_content_kind)kind, *rows)))
            .OnMainThread;

    public static unsafe IO<Unit> Select(RhinoDoc doc, RenderContentKind kind, Seq<Guid> contents)
        => IO.lift(() => Native.Value<byte>((kind, contents), _ => {
            fixed (Guid* ids = contents.AsSpan()) {
                return HostNative.rasm_rhino_content_selection_set(doc.RuntimeSerialNumber, (rasm_rhino_content_kind)kind, ids, (nuint)contents.Count);
            }
        })).Map(static _ => unit).OnMainThread;

    public static unsafe IO<T> Batch<T>(IO<T> work, Option<int> expectedChanges = default, bool waitCursor = false)
        => iff(
            IO.lift(static () => Native.Available),
            Native.Acquire((expectedChanges, waitCursor), (session, handle) => Held(session, handle, expectedChanges, waitCursor)).Bind(_ => work).Bracket(),
            work).As();

    private static unsafe rasm_rhino_status Held(rasm_rhino_session* session, rasm_rhino_handle* handle, Option<int> expectedChanges, bool waitCursor) {
        rasm_rhino_hold hold = new() {
            kind = rasm_rhino_hold_kind.content_changes,
            data = new() { contents = new() { expected_changes = Conversions.Unset(expectedChanges), wait_cursor = waitCursor } },
        };
        return DocumentNative.rasm_rhino_hold_add(session, &hold, handle);
    }
}

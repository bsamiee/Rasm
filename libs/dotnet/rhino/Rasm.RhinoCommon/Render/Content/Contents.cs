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
    public sealed record Existing(Guid Id) : ContentSource;

    public sealed record Named(string Name) : ContentSource;

    public sealed record Indexed(int Index) : ContentSource;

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
        RenderContentKind Kind, PurgeFilter Purged, Func<RenderContent, bool> Holds, Func<RhinoDoc, IEnumerable<RenderContent>> Rows, Func<RhinoDoc, RenderContent, bool> Add) {
        public static ContentTable Of<T>(RenderContentKind kind, PurgeFilter purged, Func<RhinoDoc, IEnumerable<T>> rows, Func<RhinoDoc, T, bool> add) where T : RenderContent
            => new(kind, purged, static content => content is T, rows, (doc, content) => content is T typed && add(doc, typed));
    }

    private static readonly Seq<ContentTable> s_tables = [
        ContentTable.Of(RenderContentKind.Material, PurgeFilter.Materials, static doc => doc.RenderMaterials, static (doc, content) => doc.RenderMaterials.Add(content)),
        ContentTable.Of(
            RenderContentKind.Environment, PurgeFilter.Environments, static doc => doc.RenderEnvironments, static (doc, content) => doc.RenderEnvironments.Add(content)),
        ContentTable.Of(RenderContentKind.Texture, PurgeFilter.Textures, static doc => doc.RenderTextures, static (doc, content) => doc.RenderTextures.Add(content)),
    ];

    private static readonly RenderContentKind s_kinds = s_tables.Fold(RenderContentKind.None, static (kinds, table) => kinds | table.Kind);

    private static readonly Seq<string> s_gains = ["intensity", "multiplier", "rdk-texture-adjust-multiplier"];

    internal static bool Covers(RenderContentKind kinds, RenderContent content) => s_tables.Exists(table => kinds.HasFlag(table.Kind) && table.Holds(content));

    private static Fin<ContentTable> Table(RenderContent content)
        => s_tables.Find(table => table.Holds(content)).ToFin(Fault.Of(RhinoReason.Mismatched, (content.Id, content.GetType())));

    private static Seq<RenderContent> Listed(RhinoDoc doc, RenderContentKind kinds) => s_tables.Filter(table => kinds.HasFlag(table.Kind)).Bind(table => toSeq(table.Rows(doc)));

    private static IO<T> Changing<T>(RhinoDoc doc, IO<T> body)
        => (Scopes.Acquired(IO.lift(() => doc.RenderMaterials.BeginChange(RenderContent.ChangeContexts.Program)), _ => IO.lift(doc.RenderMaterials.EndChange)) >> body).Bracket();

    internal static IO<RenderContent> Kept(RenderContent content) => IO.lift(() => GC.SuppressFinalize(content)).Map(_ => content);

    internal static bool Custom(RenderContent content) => content.GetType().Assembly != typeof(RenderContent).Assembly && content.CppPointer != nint.Zero;

    // --- [SOURCES]

    public static IO<RenderContent> Resolve(RhinoDoc doc, RenderContentKind kinds, ContentSource source, Seq<string> slots = default)
        => (from top in source switch {
            ContentSource.Existing { Id: var id } => IO.lift(() => Conversions.Required(RenderContent.FromId(doc, id), subject: source)),
            ContentSource.Indexed { Index: var index } => IO.lift(() => Conversions.Required(Listed(doc, kinds).At(index), subject: (kinds, source))),
            ContentSource.Named { Name: var name } => IO.lift(Fin<RenderContent> () => Listed(doc, kinds).Filter(content => string.Equals(content.Name, name, StringComparison.Ordinal)).Take(2) switch {
                [var only] => only,
                [] => Fault.Of(RhinoReason.Missing, (kinds, source)),
                _ => Fault.Of(RhinoReason.Repeated, (kinds, source)),
            }),
            ContentSource.Type or ContentSource.Library or ContentSource.Xml or ContentSource.Copy or ContentSource.Instance or ContentSource.Basic or ContentSource.Physical
                or ContentSource.Image or ContentSource.Raster or ContentSource.Environment or ContentSource.Sky =>
                    Scopes.Acquired(Create(doc, source), content => Discard(content, source is ContentSource.Xml)),
        }
            from covered in IO.lift(() => Fault.Unless(Covers(kinds, top), RhinoReason.Mismatched, (kinds, top.Id)))
            from found in IO.lift(() => slots.FoldM(top, static (content, slot) => Conversions.Required(content.FindChild(slot), subject: (content.Id, slot))).As())
            from attached in when(top.DocumentOwner is null, Attach(doc, top)).As()
            select found).BracketFail();

    public static IO<RenderContent> Create(RhinoDoc doc, ContentSource source, Option<string> name = default)
        => source switch {
            ContentSource.Existing or ContentSource.Named or ContentSource.Indexed => Resolve(doc, s_kinds, source).Bind(found => Made(source, name, found.MakeCopy, IO.pure)),
            ContentSource.Type { TypeId: var id } => Made(source, name, () => RenderContentType.NewContentFromTypeId(id, doc), IO.pure),
            ContentSource.Library { File: var file } => Made(source, name, () => RenderContent.LoadFromFile(file.To()), IO.pure),
            ContentSource.Xml { Text: var text } => Made(source, name, () => RenderContent.FromXml(text, doc), IO.pure),
            ContentSource.Copy { Content: var content } => Made(source, name, content.MakeCopy, IO.pure),
            ContentSource.Instance { Content: var content } => Made(source, name, content.MakeGroupInstance, IO.pure),
            ContentSource.Basic { Material: var material } => Made(source, name, () => RenderMaterial.CreateBasicMaterial(material, doc), IO.pure),
            ContentSource.Physical { Material: var material, Textures: var textures } =>
                Made(source, name, () => RenderMaterial.CreateBasicMaterial(material.ConvertToPhysicallyBased(textures).Material, doc), IO.pure),
            ContentSource.Image { File: var file } => use(() => new SimulatedTexture(doc) { Filename = file.To() })
                .Bind(simulated => Made(source, name, () => RenderTexture.NewBitmapTexture(simulated, doc), IO.pure))
                .Bracket(),
            ContentSource.Raster { Pixels: var pixels } => Made(source, name, () => RenderTexture.NewBitmapTexture(pixels, doc), IO.pure),
            ContentSource.Environment { Simulation: var simulation } => Made(source, name, () => RenderEnvironment.NewBasicEnvironment(simulation, doc), IO.pure),
            ContentSource.Sky { DocumentSun: var sun, Intensity: var intensity } => Made(source, name, () => RenderContentType.NewContentFromTypeId(ContentUuids.BasicEnvironmentType, doc), created =>
                from environment in IO.lift(() => Conversions.Cast<RenderEnvironment>(created, source))
                let slot = environment.TextureChildSlotName
                from childed in Edit(created, RenderContent.ChangeContexts.Program, Child(new ContentSource.Type(ContentUuids.PhysicalSkyTextureType), slot))
                from sky in IO.lift(() => Conversions.Required(created.FindChild(slot), subject: (created.Id, slot)))
                from gain in Gain(sky)
                from lit in Edit(sky, RenderContent.ChangeContexts.Program,
                    Step.Write<RenderContent>(texture => new ParameterOwner.Content(texture).Write("use-document-sun", sun)),
                    Step.Write<RenderContent>(texture => new ParameterOwner.Content(texture).Write(gain.Parameter, intensity)))
                select created),
        };

    private static IO<Unit> Discard(RenderContent content, bool fromXml)
        => IO.lift(Fin<Unit> () => (content.TopLevel, content.DocumentOwner, fromXml) switch {
                (true, null, true) when !Custom(content) => DiscardXml(content),
                (true, null, _) => fun(content.Dispose)(),
                _ => unit,
            }).OnMainThread;

    private static unsafe Fin<Unit> DiscardXml(RenderContent content)
        => Native.Available
            ? Native.Value<byte>(content.Id, _ => HostNative.rhino_content_discard((void*)content.CppPointer), content).Map(static _ => unit)
            : fun(() => {
                SetXmlOwnership(content, owned: true);
                content.Dispose();
            })();

    // RhinoCommon does not grant ownership of built-in XML temporaries on hosts without the SDK export.
    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "set_AutoDelete")]
    private static extern void SetXmlOwnership(RenderContent content, bool owned);

    internal static IO<(string Parameter, double Value)> Gain(RenderContent texture, Option<Seq<string>> named = default) {
        ParameterOwner.Content owner = new(texture);
        Seq<string> parameters = named.IfNone(s_gains);
        return parameters.FoldM(Option<(string Parameter, double Value)>.None, (found, parameter) => found.IsSome
                ? IO.pure(found)
                : owner.Read<double>(parameter).Map(value => value.Map(held => (Parameter: parameter, Value: held))))
            .Bind(found => IO.lift(() => Conversions.Required(found, subject: (texture.Id, parameters))));
    }

    private static IO<RenderContent> Made(ContentSource source, Option<string> name, Func<RenderContent?> make, Func<RenderContent, IO<RenderContent>> then)
        => (from made in Scopes.Acquired(IO.lift(() => Conversions.Required(make(), subject: source)), content => Discard(content, source is ContentSource.Xml))
            from named in name.Traverse(title => IO.lift(() => made.SetName(title, renameEvents: false, ensureNameUnique: false))).As()
            from finished in then(made)
            select finished).BracketFail();

    // --- [DOCUMENT]

    public static IO<Seq<RenderContent>> Rows(RhinoDoc doc, RenderContentKind kinds) => IO.lift(() => Listed(doc, kinds).Strict());

    public static IO<Unit> Attach(RhinoDoc doc, params Seq<RenderContent> contents)
        => IO.lift(() => contents.Traverse(content => Table(content).Map(table => (Content: content, Table: table))).As())
            .Bind(rows => Changing(doc, rows.MapM(row => Calls.Accepted(() => row.Table.Add(doc, row.Content)))))
            .Map(static _ => unit);

    public static IO<Unit> Assign(RhinoDoc doc, RenderContent content, ContentTarget target)
        => from attached in when(!Optional(content.DocumentOwner).Exists(owner => owner.RuntimeSerialNumber == doc.RuntimeSerialNumber), Attach(doc, content)).As()
           from assigned in (content, target) switch {
               (RenderMaterial material, ContentTarget.Objects { Rows: var rows, Faces: var faces, Blocks: var blocks, Interactive: var interactive }) =>
                   Calls.Accepted(() => material.AssignTo(rows, faces, blocks, interactive)),
               (RenderMaterial material, ContentTarget.Layers { Rows: var rows }) => rows.MapM(row => Layers.Table.Put(doc, Some(row), [
                   Step.Set<Layer, RenderMaterial>(static layer => layer.RenderMaterial, static (layer, value) => layer.RenderMaterial = value, material)])).Map(static _ => unit),
               (RenderMaterial material, ContentTarget.Ground) =>
                   Surrounded(doc, settings => use(() => settings.GroundPlane).Bind(ground => IO.lift(() => ground.MaterialInstanceId = material.Id)).Map(static _ => unit)),
               (RenderEnvironment environment, ContentTarget.Surroundings { Usage: var usage, Overrides: var overrides }) =>
                   Surrounded(doc, settings => IO.lift(() => settings.SetRenderEnvironment(usage, environment)) >> IO.lift(() => settings.SetRenderEnvironmentOverride(usage, overrides))),
               (_, ContentTarget.Objects or ContentTarget.Layers or ContentTarget.Ground or ContentTarget.Surroundings) =>
                   IO.fail<Unit>(Fault.Of(RhinoReason.Mismatched, (content.GetType(), target))),
           }
           select unit;

    private static IO<Unit> Surrounded(RhinoDoc doc, Func<RenderSettings, IO<Unit>> edit)
        => (from settings in use(() => doc.RenderSettings)
            from edited in edit(settings)
            from written in IO.lift(() => doc.RenderSettings = settings)
            select unit).Bracket();

    public static IO<Seq<Guid>> Purge(RhinoDoc doc, RenderContentKind kinds)
        => from before in Rows(doc, kinds)
           from purged in Changing(doc, IO.lift(() => doc.Purge(s_tables.Filter(table => kinds.HasFlag(table.Kind)).Fold(PurgeFilter.None, static (filter, table) => filter | table.Purged), quiet: true)))
           from after in Rows(doc, kinds)
           let remaining = toHashSet(after.Map(static content => content.Id))
           select before.Map(static content => content.Id).Filter(id => !remaining.Contains(id)).Strict();

    // --- [EDITS]

    public static IO<RenderContent> Edit(RenderContent content, RenderContent.ChangeContexts context, params Seq<Step<RenderContent>> steps)
        => IO.lift(() => Optional(content.DocumentOwner)).Bind(owner => owner.Match(
            Some: doc => iff(
                doc.UndoRecordingEnabled,
                Commits.Commit(doc, content.Name, Recorded(doc, content, Changed(content, context, steps))).Map(static committed => committed.Value),
                Changing(doc, Changed(content, context, steps))).As(),
            None: () => Changed(content, context, steps)));

    private static IO<RenderContent> Recorded(RhinoDoc doc, RenderContent content, IO<RenderContent> edit)
        => (from undo in use(() => new ContentUndoHelper(doc))
            from recorded in IO.lift(() => undo.ModifyContent(content))
            from edited in Changing(doc, edit)
            select edited).Bracket();

    private static IO<RenderContent> Changed(RenderContent content, RenderContent.ChangeContexts context, Seq<Step<RenderContent>> steps)
        => (Scopes.Acquired(IO.lift(() => content.BeginChange(context)), _ => IO.lift(content.EndChange)) >> EditStage.InPlace<RenderContent>().Apply(content, steps)).Bracket();

    public static IO<RenderContent> Replace(RenderContent content, ContentReplacement by)
        => by switch {
            ContentReplacement.With { Content: var replacement } => Calls.Accepted(() => content.Replace(replacement)).Map(_ => replacement),
            ContentReplacement.OfType { TypeId: var type, KeepParameters: var keep } => Calls.Of(() => Utilities.ChangeContentType(content, type, keep)),
        };

    public static IO<Unit> Save(RenderContent content, FilePath file, RenderContent.EmbedFilesChoice embed = RenderContent.EmbedFilesChoice.AlwaysEmbed)
        => Calls.Accepted(() => content.SaveToFile(file.To(), embed));

    public static uint Hash(RenderContent content, CrcRenderHashFlags flags = CrcRenderHashFlags.Normal, Seq<string> excluded = default, Option<LinearWorkflow> workflow = default)
        => workflow.Match(
            Some: held => content.RenderHashExclude(flags, string.Join(';', excluded), held),
            None: () => content.RenderHashExclude(flags, string.Join(';', excluded)));

    public static Step<RenderContent> Child(ContentSource source, string slot)
        => new(target => (from doc in IO.lift(() => Conversions.Required(target.DocumentAssoc, subject: (target.Id, slot)))
                          from child in Scopes.Acquired(Create(doc, source), content => Discard(content, source is ContentSource.Xml))
                          from set in Calls.Accepted(() => target.SetChild(child, slot))
                          select target).BracketFail(), (Source: source, Slot: slot));

    public static Step<RenderContent> Ungrouped(UngroupReach reach = UngroupReach.Content)
        => new(content => Calls.Accepted(() => reach switch {
            UngroupReach.Content => content.Ungroup(),
            UngroupReach.Descendants => content.UngroupRecursive(),
            UngroupReach.Unused => content.SmartUngroupRecursive(),
        }).Map(_ => content), reach);

    // --- [EDITOR]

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
            Native.Acquire((expectedChanges, waitCursor), (session, handle) => Held(session, handle, expectedChanges, waitCursor)).Bind(_ => work).Bracket(),
            work).As();

    private static unsafe rhino_status Held(rhino_session* session, rhino_handle* handle, Option<int> expectedChanges, bool waitCursor) {
        rhino_hold hold = new() {
            kind = rhino_hold_kind.content_changes,
            data = new() { contents = new() { expected_changes = Conversions.Unset(expectedChanges), wait_cursor = waitCursor } },
        };
        return DocumentNative.rhino_hold_add(session, &hold, handle);
    }
}

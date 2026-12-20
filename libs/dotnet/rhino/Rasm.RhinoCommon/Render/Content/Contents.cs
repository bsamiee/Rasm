using System.Collections.Generic;
using System.Diagnostics.CodeAnalysis;
using System.Runtime.CompilerServices;
using Rasm.Storage.Files;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.RhinoCommon.Render.Settings;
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

    private static Fin<ContentTable> Table(RenderContent content) => s_tables.Find(table => table.Holds(content)).ToFin(Fault.Of(RhinoReason.Mismatched, (content.Id, content.GetType())));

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
            ContentSource.Named { Name: var name } => IO.lift(Fin<RenderContent> ()
                => Listed(doc, kinds).Filter(content => string.Equals(content.Name, name, StringComparison.Ordinal)).Take(2) switch {
                    [var only] => only,
                    [] => Fault.Of(RhinoReason.Missing, (kinds, source)),
                    _ => Fault.Of(RhinoReason.Repeated, (kinds, source)),
                }),
            ContentSource.Type or ContentSource.Library or ContentSource.Xml or ContentSource.Copy or ContentSource.Instance or ContentSource.Basic or ContentSource.Physical
                or ContentSource.Image or ContentSource.Raster or ContentSource.Environment or ContentSource.Sky =>
                    Scopes.Acquired(Create(doc, source), content => Discard(source, content)),
        }
            from covered in IO.lift(() => Fault.Unless(Covers(kinds, top), RhinoReason.Mismatched, (kinds, top.Id)))
            from found in IO.lift(() => slots.FoldM(top, static (content, slot) => Conversions.Required(content.FindChild(slot), subject: (content.Id, slot))).As())
            from attached in Attach(doc, top)
            select found).BracketFail().OnMainThread;

    public static IO<RenderContent> Create(RhinoDoc doc, ContentSource source, Option<string> name = default)
        => (from created in Scopes.Acquired(source switch {
            ContentSource.Existing or ContentSource.Named or ContentSource.Indexed => Resolve(doc, s_kinds, source).Bind(static found => Calls.Of(found.MakeCopy)),
            ContentSource.Type { TypeId: var id } => Calls.Of(() => RenderContentType.NewContentFromTypeId(id, doc)),
            ContentSource.Library { File: var file } => Calls.Of(() => RenderContent.LoadFromFile(file.To())),
            ContentSource.Xml { Text: var text } => Calls.Of(() => RenderContent.FromXml(text, doc)),
            ContentSource.Copy { Content: var content } => Calls.Of(content.MakeCopy),
            ContentSource.Instance { Content: var content } => Calls.Of(content.MakeGroupInstance),
            ContentSource.Basic { Material: var material } => Calls.Of<RenderContent>(() => RenderMaterial.CreateBasicMaterial(material, doc)),
            ContentSource.Physical { Material: var material, Textures: var textures } =>
                IO.lift(() => material.TypeId == ContentUuids.PhysicallyBasedMaterialType
                    && (material.DocumentAssoc is not { } owner || owner.RuntimeSerialNumber == doc.RuntimeSerialNumber))
                    .Bind(native => native ? Calls.Of(material.MakeCopy)
                        : Scopes.Acquired(Calls.Of(() => material.ConvertToPhysicallyBased(textures)?.Material))
                            .Bind(physical => Calls.Of<RenderContent>(() => RenderMaterial.FromMaterial(physical, doc))).Bracket()),
            ContentSource.Image { File: var file } => (from simulated in use(() => new SimulatedTexture(doc))
                                                       from assigned in IO.lift(() => ignore(simulated.Filename = file.To()))
                                                       from bitmap in Calls.Of<RenderContent>(() => RenderTexture.NewBitmapTexture(simulated, doc))
                                                       select bitmap).Bracket(),
            ContentSource.Raster { Pixels: var pixels } => Calls.Of<RenderContent>(() => RenderTexture.NewBitmapTexture(pixels, doc)),
            ContentSource.Environment { Simulation: var simulation } => Calls.Of<RenderContent>(() => RenderEnvironment.NewBasicEnvironment(simulation, doc)),
            ContentSource.Sky => Calls.Of(() => RenderContentType.NewContentFromTypeId(ContentUuids.BasicEnvironmentType, doc)),
        }, content => Discard(source, content))
            from associated in IO.lift(() => Optional(created).Filter(static content => content.DocumentAssoc is null).Iter(content => content.DocumentAssoc = doc))
            from named in name.Traverse(title => IO.lift(() => created.SetName(title, renameEvents: false, ensureNameUnique: false))).As()
            from configured in source is ContentSource.Sky { DocumentSun: var sun, Intensity: var intensity }
                ? from environment in IO.lift(() => Conversions.Cast<RenderEnvironment>(created, source))
                  let slot = environment.TextureChildSlotName
                  from childed in Edit(created, RenderContent.ChangeContexts.Program, Child(new ContentSource.Type(ContentUuids.PhysicalSkyTextureType), slot))
                  from sky in IO.lift(() => Conversions.Required(created.FindChild(slot), subject: (created.Id, slot)))
                  from gain in Gain(sky)
                  from lit in Edit(sky, RenderContent.ChangeContexts.Program,
                      Step.Write<RenderContent>(texture => new ParameterOwner.Content(texture).Write("use-document-sun", sun)),
                      Step.Write<RenderContent>(texture => new ParameterOwner.Content(texture).Write(gain.Parameter, intensity)))
                  select unit
                : unitIO
            select created).BracketFail().OnMainThread;

    private static IO<Unit> Discard(ContentSource source, RenderContent content)
        => IO.lift(Fin<Unit> () => (content.TopLevel, content.DocumentOwner, source is ContentSource.Xml) switch {
            (true, null, true) when !Custom(content) => DiscardXml(content),
            (true, null, _) => fun(content.Dispose)(),
            _ => unit,
        }).OnMainThread;

    private static unsafe Fin<Unit> DiscardXml(RenderContent content)
        => Native.Available
            ? Native.Value<byte>(content.Id, _ => HostNative.rhino_content_discard((void*)content.CppPointer), content).Map(static _ => unit)
            : fun(() => {
                SetOwnership(content, owned: true);
                content.Dispose();
            })();

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "set_AutoDelete")]
    private static extern void SetOwnership(RenderContent content, bool owned);

    internal static IO<(string Parameter, double Value)> Gain(RenderContent texture, Option<Seq<string>> named = default) {
        ParameterOwner.Content owner = new(texture);
        Seq<string> parameters = named.IfNone(s_gains);
        return parameters.FoldM(Option<(string Parameter, double Value)>.None, (found, parameter) => found.IsSome
                ? IO.pure(found)
                : owner.Read<double>(parameter).Map(value => value.Map(held => (Parameter: parameter, Value: held))))
            .Bind(found => IO.lift(() => Conversions.Required(found, subject: (texture.Id, parameters))));
    }

    // --- [DOCUMENT]

    public static IO<Seq<RenderContent>> Rows(RhinoDoc doc, RenderContentKind kinds) => IO.lift(() => Listed(doc, kinds).Strict()).OnMainThread;

    public static IO<Unit> Attach(RhinoDoc doc, params Seq<RenderContent> contents)
        => IO.lift(() => contents.Map(Fin<Option<(RenderContent Content, ContentTable Table)>> (RenderContent content) => content.DocumentOwner switch {
            null => Table(content).Map(table => Some((Content: content, Table: table))),
            { RuntimeSerialNumber: var serial } when serial == doc.RuntimeSerialNumber => Option<(RenderContent Content, ContentTable Table)>.None,
            var owner => Fault.Of(RhinoReason.Mismatched, (content.Id, doc.RuntimeSerialNumber, owner.RuntimeSerialNumber)),
        }).Traverse(identity).As())
            .Bind(rows => rows.Somes() switch {
                [] => unitIO,
                var floating => Changing(doc, floating.IterM(row => Calls.Accepted(() => row.Table.Add(doc, row.Content)))),
            }).OnMainThread;

    public static IO<Unit> Assign(RhinoDoc doc, RenderContent content, ContentTarget target)
        => IO.lift(Fin<IO<Unit>> () => (content, target) switch {
            (RenderMaterial material, ContentTarget.Objects { Rows: var rows, Faces: var faces, Blocks: var blocks, Interactive: var interactive }) =>
                Calls.Accepted(() => material.AssignTo(rows, faces, blocks, interactive)),
            (RenderMaterial material, ContentTarget.Layers { Rows: var rows }) => rows.IterM(row => Layers.Table.Put(doc, Some(row), [
                Step.Set<Layer, RenderMaterial>(static layer => layer.RenderMaterial, static (layer, value) => layer.RenderMaterial = value, material)]).Map(unit)),
            (RenderMaterial material, ContentTarget.Ground) => RenderSettingsSource.Edit(doc, RenderSettingsSource.Part(static settings => settings.GroundPlane,
                Step.Set<GroundPlane, Guid>(static ground => ground.MaterialInstanceId, static (ground, id) => ground.MaterialInstanceId = id, material.Id))),
            (RenderEnvironment environment, ContentTarget.Surroundings { Usage: var usage, Overrides: var overrides }) =>
                IO.lift(() => new EnvironmentUse(usage, Some(environment.Id), overrides)).Bind(row => RenderEnvironments.Write(doc, row)),
            (_, ContentTarget.Objects or ContentTarget.Layers or ContentTarget.Ground or ContentTarget.Surroundings) =>
                Fault.Of(RhinoReason.Mismatched, (content.GetType(), target)),
        }).Bind(apply => Attach(doc, content) >> apply).OnMainThread;

    public static IO<Seq<Guid>> Purge(RhinoDoc doc, RenderContentKind kinds)
        => (from before in Rows(doc, kinds).Map(static rows => rows.Map(static content => content.Id).Strict())
            from purged in Changing(doc, IO.lift(() => doc.Purge(
                s_tables.Filter(table => kinds.HasFlag(table.Kind)).Fold(PurgeFilter.None, static (filter, table) => filter | table.Purged), quiet: true)))
            from after in Rows(doc, kinds)
            let remaining = toHashSet(after.Map(static content => content.Id))
            select before.Filter(id => !remaining.Contains(id)).Strict()).OnMainThread;

    // --- [EDITS]

    public static IO<RenderContent> Edit(RenderContent content, RenderContent.ChangeContexts context, params Seq<Step<RenderContent>> steps)
        => IO.lift(() => Optional(content.DocumentOwner)).Bind(owner => owner.Match(
            Some: doc => Commits.Commit(doc, content.Name, Recorded(doc, content, Changed(content, context, steps))).Map(static committed => committed.Value),
            None: () => Changed(content, context, steps))).OnMainThread;

    private static IO<RenderContent> Recorded(RhinoDoc doc, RenderContent content, IO<RenderContent> edit)
        => (from undo in use(() => new ContentUndoHelper(doc))
            from recorded in IO.lift(() => undo.ModifyContent(content))
            from edited in Changing(doc, edit)
            select edited).Bracket();

    private static IO<RenderContent> Changed(RenderContent content, RenderContent.ChangeContexts context, Seq<Step<RenderContent>> steps)
        => (Scopes.Acquired(IO.lift(() => content.BeginChange(context)), _ => IO.lift(content.EndChange)) >> EditStage.InPlace<RenderContent>().Apply(content, steps)).Bracket();

    public static IO<RenderContent> Replace(RenderContent content, ContentReplacement by)
        => (by switch {
            ContentReplacement.With { Content: var replacement } =>
                from owner in Calls.Of(() => content.DocumentOwner)
                from replaced in Calls.Accepted(() => content.Replace(replacement))
                from transferred in IO.lift(() => SetOwnership(replacement, owned: false))
                select replacement,
            ContentReplacement.OfType { TypeId: var type, KeepParameters: var keep } => Calls.Of(() => Utilities.ChangeContentType(content, type, keep)),
        }).OnMainThread;

    public static IO<Unit> Save(RenderContent content, FilePath file, RenderContent.EmbedFilesChoice embed = RenderContent.EmbedFilesChoice.AlwaysEmbed)
        => Calls.Accepted(() => content.SaveToFile(file.To(), embed)).OnMainThread;

    public static uint Hash(RenderContent content, CrcRenderHashFlags flags = CrcRenderHashFlags.Normal, Seq<string> excluded = default, Option<LinearWorkflow> workflow = default)
        => workflow.Match(
            Some: held => content.RenderHashExclude(flags, string.Join(';', excluded), held),
            None: () => content.RenderHashExclude(flags, string.Join(';', excluded)));

    public static Step<RenderContent> Child(ContentSource source, string slot, params Seq<Step<RenderContent>> edits)
        => new(target => (from doc in IO.lift(() => Conversions.Required(target.DocumentAssoc, subject: (target.Id, slot)))
                          from child in Scopes.Acquired(Create(doc, source), content => Discard(source, content))
                          from ready in edits.IsEmpty ? IO.pure(child) : Changed(child, RenderContent.ChangeContexts.Program, edits)
                          from set in Calls.Accepted(() => target.SetChild(ready, slot))
                          select target).BracketFail().OnMainThread, (Source: source, Slot: slot));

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

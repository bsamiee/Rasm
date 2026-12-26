using System.Collections.Generic;
using System.Diagnostics.CodeAnalysis;
using System.Runtime.CompilerServices;
using Rasm.Storage.Files;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.RhinoCommon.UI.Views;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.Render;
using SuperLinq;

namespace Rasm.RhinoCommon.Render.Content;

// --- [TYPES] ---------------------------------------------------------------------------

public enum UngroupReach { Content, Descendants, Unused }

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
        public Option<Plane> Frame { get; init; }
        public Option<TexturePlacement> Mapping { get; init; }

        internal Fin<IO<Unit>> Assignment(RhinoDoc doc, RenderMaterial material) {
            return Owners(doc, Rows).Map(owners => Assign()
                >> Frame.Traverse(plane => owners.IterM(id => Calls.Of(() => doc.Objects.FindId(id))
                    .Bind(owner => TexturePlacement.Framed(owner, plane)))).As().Map(unit)
                >> Mapping.Traverse(mapping => owners.IterM(id => Calls.Of(() => doc.Objects.FindId(id)).Bind(mapping.Assign))).As().Map(unit));

            IO<Unit> Assign() {
                (Seq<ObjRef> whole, Seq<ObjRef> parts) = Rows.Partition(row => Faces is RenderMaterial.AssignToSubFaceChoices.Keep || !row.GeometryComponentIndex.IsSet);
                return when(!whole.IsEmpty, Calls.Accepted(() => material.AssignTo(whole, Faces, Blocks, Interactive))).As()
                    >> when(!parts.IsEmpty, Calls.Accepted(() => material.AssignTo(parts, RenderMaterial.AssignToSubFaceChoices.Keep, Blocks, Interactive))).As();
            }
        }
    }

    public sealed record Displacement(Seq<ObjRef> Rows, TextureDisplacement Settings) : ContentTarget {
        internal Fin<IO<Unit>> Assignment(RhinoDoc doc, RenderTexture texture)
            => from owners in Owners(doc, Rows)
               from whole in Fault.Unless(Rows.ForAll(static row => !row.GeometryComponentIndex.IsSet), RhinoReason.Unsupported, nameof(Displacement))
               select owners.IterM(id => Settings.Write(doc, id, texture.Id));
    }

    public sealed record Layers(Seq<ComponentRef<Layer>> Rows) : ContentTarget;
    public sealed record Ground : ContentTarget;
    public sealed record Surroundings(RenderSettings.EnvironmentUsage Usage, bool Overrides = true) : ContentTarget;

    private static Fin<Seq<Guid>> Owners(RhinoDoc doc, Seq<ObjRef> rows)
        => from selected in Fault.Unless(!rows.IsEmpty, RhinoReason.Missing, nameof(ObjRef))
           from owners in rows.Traverse(row => Fault.Unless(row.Document?.RuntimeSerialNumber == doc.RuntimeSerialNumber,
               RhinoReason.Mismatched, row.ObjectId).Map(_ => row.ObjectId)).As()
           select owners.Distinct().Strict();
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

    private static readonly ConditionalWeakTable<RenderContent, Action> s_pending = [];

    private static readonly Seq<string> s_gains = ["intensity", "multiplier", "rdk-texture-adjust-multiplier"];

    internal static bool Covers(RenderContentKind kinds, RenderContent content) => s_tables.Exists(table => kinds.HasFlag(table.Kind) && table.Holds(content));

    private static Fin<ContentTable> Table(RenderContent content) => s_tables.Find(table => table.Holds(content)).ToFin(Fault.Of(RhinoReason.Mismatched, (content.Id, content.GetType())));

    private static Seq<RenderContent> Listed(RhinoDoc doc, RenderContentKind kinds) => s_tables.Filter(table => kinds.HasFlag(table.Kind)).Bind(table => toSeq(table.Rows(doc)));

    public static Seq<RenderContent> Tree(RenderContent root)
        => toSeq(SuperEnumerable.TraverseDepthFirst(root, static item => LanguageExt.List.unfold(Optional(item.FirstChild),
            static child => child.Map(static held => (held, Optional(held.NextSibling)))))).Strict();

    internal static Seq<RenderMaterial> Materials(RhinoObject owner, Option<ComponentIndex> picked = default) {
        Seq<ComponentIndex> parts = picked.Match(Some: static part => Seq(part), None: () => ComponentIndex.Unset.Cons(Conversions.Rows(owner.SubobjectMaterialComponents)));
        Option<RenderMaterial> back = picked.Exists(static part => part.IsSet) ? None : Optional(owner.GetRenderMaterial(frontMaterial: false));
        return toSeq((parts.Choose(part => Optional(owner.GetRenderMaterial(part))) + back.ToSeq()).DistinctBy(static material => material.Id));
    }

    private static IO<T> Changing<T>(RhinoDoc doc, IO<T> body)
        => (Scopes.Acquired(IO.lift(() => doc.RenderMaterials.BeginChange(RenderContent.ChangeContexts.Program)), _ => IO.lift(doc.RenderMaterials.EndChange)) >> body).Bracket();

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "set_AutoDelete")]
    internal static extern void SetOwnership(RenderContent content, bool owned);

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
                    Pending(Create(doc, source)),
        }
            from covered in IO.lift(() => Fault.Unless(Covers(kinds, top), RhinoReason.Mismatched, (kinds, top.Id)))
            from found in IO.lift(() => slots.FoldM(top, static (content, slot) => Conversions.Required(content.FindChild(slot), subject: (content.Id, slot))).As())
            from attached in Attach(doc, top)
            select found).BracketFail().OnMainThread;

    public static IO<RenderContent> Create(RhinoDoc doc, ContentSource source, Option<string> name = default)
        => Scopes.Transfer(source switch {
            ContentSource.Existing or ContentSource.Named or ContentSource.Indexed => Resolve(doc, s_kinds, source).Bind(static found => Calls.Of(found.MakeCopy)),
            ContentSource.Type { TypeId: var id } => Calls.Of(() => RenderContentType.NewContentFromTypeId(id, doc)),
            ContentSource.Library { File: var file } => Calls.Of(() => RenderContent.LoadFromFile(file.To())),
            ContentSource.Xml { Text: var text } => Calls.Of(() => RenderContent.FromXml(text, doc)).Map(static content => {
                SetOwnership(content, owned: true);
                return content;
            }),
            ContentSource.Copy { Content: var content } => Calls.Of(content.MakeCopy),
            ContentSource.Instance { Content: var content } => Calls.Of(content.MakeGroupInstance),
            ContentSource.Basic { Material: var material } => Calls.Of<RenderContent>(() => RenderMaterial.FromMaterial(material, doc)),
            ContentSource.Physical { Material: MetalMaterial formed, Textures: RenderTexture.TextureGeneration.Allow } =>
                formed.Prepare().Bind(bake => IO.lift(formed.Binding.Read).Bind(finish =>
                    bake.Physical(doc, finish, Conversions.Present(formed.Name))).OnMainThread).Map<RenderContent>(identity),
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
            ContentSource.Sky => Calls.Of(() => RenderContentType.NewContentFromTypeId(ContentUuids.BasicEnvironmentType, doc)),
        }, created =>
            from associated in IO.lift(() => created.DocumentAssoc ??= doc)
            from original in source is ContentSource.Physical { Material: MetalMaterial formed, Textures: not RenderTexture.TextureGeneration.Allow }
                ? IO.lift(formed.Binding.Read).Bind(finish => Edit(created, MetalMaterial.Remember(finish))).Map(unit)
                : unitIO
            from named in name.Traverse(title => IO.lift(() => created.SetName(title, renameEvents: false, ensureNameUnique: false))).As()
            from configured in source is ContentSource.Sky { DocumentSun: var sun, Intensity: var intensity }
                ? from environment in IO.lift(() => Conversions.Cast<RenderEnvironment>(created, source))
                  let slot = environment.TextureChildSlotName
                  from childed in Edit(created, Child(new ContentSource.Type(ContentUuids.PhysicalSkyTextureType), slot))
                  from sky in IO.lift(Fin<RenderContent> () => Conversions.Required(created.FindChild(slot), subject: (created.Id, slot)))
                  from gain in Gain(sky)
                  from lit in Write(sky, ("use-document-sun", sun), (gain.Parameter, intensity))
                  select unit
                : unitIO
            select created).OnMainThread;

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
                None: () => Listed(doc, RenderContentKind.Material).Filter(static material => material.UseCount() > 0));
            return (materials + Listed(doc, RenderContentKind.Texture).Filter(static texture => texture.UseCount() > 0)
                + RenderEnvironments.ForRendering(doc, settings).Choose(static row => row.Environment.Map<RenderContent>(identity))
                + Conversions.Present(ground.Enabled, ground.MaterialInstanceId).Bind(id => Optional<RenderContent>(doc.RenderMaterials.Find(id))).ToSeq()).Strict();
        }).Bracket()).Bind(active => Prepare(doc, active));

    private static IO<Unit> Prepare(RhinoDoc doc, Seq<RenderContent> roots)
        => IO.lift(() => roots.Distinct().Bind(Tree).Choose(content =>
            Optional(doc.RuntimeData.TryGetValue<Func<RenderContent, CancellationToken, Task>>((typeof(RenderContent), content.TypeId)))
                .Map(prepare => IO.liftAsync(env => prepare(content, env.Token).ToUnit()))
                || Optional(content as MetalMaterial).Map(static material => material.Prepare().Map(unit))).Strict())
            .OnMainThread.Bind(static work => work.IterM(identity));

    public static unsafe IO<Unit> Attach(RhinoDoc doc, params Seq<RenderContent> contents) {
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
            IO<Unit> added = Changing(doc, floating.IterM(row =>
                when(IO.lift(() => doc.UndoRecordingIsActive && Native.Available), IO.lift(() => Native.Value<byte>(row.Content,
                    _ => HostNative.rhino_content_addition_record(doc.RuntimeSerialNumber, (void*)row.Content.CppPointer), row.Content)).Map(unit)).As()
                >> Calls.Accepted(() => Adopted(row.Content, row.Table.Add(doc, row.Content)))));
            return floating.Count switch {
                1 => added,
                _ => Batch(added, floating.Count),
            };
        }
    }

    public static IO<Unit> Assign(RhinoDoc doc, RenderContent content, ContentTarget target)
        => IO.lift(Fin<IO<Unit>> () => (content, target) switch {
            (RenderMaterial material, ContentTarget.Objects objects) => objects.Assignment(doc, material),
            (RenderTexture texture, ContentTarget.Displacement displacement) => displacement.Assignment(doc, texture),
            (RenderMaterial, ContentTarget.Layers { Rows.IsEmpty: true }) => Fault.Of(RhinoReason.Missing, nameof(Layer)),
            (RenderMaterial material, ContentTarget.Layers { Rows: var rows }) => rows.IterM(row => Layers.Table.Put(doc, Some(row), [
                Step.Set<Layer, RenderMaterial>(static layer => layer.RenderMaterial, static (layer, value) => layer.RenderMaterial = value, material)]).Map(unit)),
            (RenderMaterial material, ContentTarget.Ground) => RenderSettingsSource.Edit(doc, RenderSettingsSource.Part(static settings => settings.GroundPlane,
                Step.Set<GroundPlane, Guid>(static ground => ground.MaterialInstanceId, static (ground, id) => ground.MaterialInstanceId = id, material.Id))),
            (RenderEnvironment environment, ContentTarget.Surroundings { Usage: var usage, Overrides: var overrides }) =>
                IO.lift(() => new EnvironmentUse(usage, Some(environment.Id), overrides)).Bind(row => RenderEnvironments.Write(doc, row)),
            (_, ContentTarget.Objects or ContentTarget.Displacement or ContentTarget.Layers or ContentTarget.Ground or ContentTarget.Surroundings) =>
                Fault.Of(RhinoReason.Mismatched, (content.GetType(), target)),
        }).Bind(apply => Commits.Commit(doc, content.Name, Attach(doc, content) >> apply)).Map(static _ => unit).OnMainThread;

    public static IO<Seq<Guid>> Purge(RhinoDoc doc, RenderContentKind kinds)
        => (from before in Rows(doc, kinds).Map(static rows => rows.Map(static content => content.Id).Strict())
            from purged in Changing(doc, IO.lift(() => doc.Purge(
                s_tables.Filter(table => kinds.HasFlag(table.Kind)).Fold(PurgeFilter.None, static (filter, table) => filter | table.Purged), quiet: true)))
            from after in Rows(doc, kinds)
            let remaining = toHashSet(after.Map(static content => content.Id))
            select before.Filter(id => !remaining.Contains(id)).Strict()).OnMainThread;

    // --- [EDITS]

    public static IO<RenderContent> Edit(RenderContent content, params Seq<Step<RenderContent>> steps)
        => Recorded(content, undo => undo.ModifyContent(content), steps);

    public static IO<RenderContent> Write(RenderContent content, params Seq<(string Name, object Value)> parameters)
        => Recorded(content, undo => parameters.ForAll(row => undo.TweakContent(content, row.Name)),
            parameters.Map(row => Step.Write<RenderContent>(target => new ParameterOwner.Content(target).Write(row.Name, row.Value))));

    private static IO<RenderContent> Recorded(RenderContent content, Func<ContentUndoHelper, bool> record, Seq<Step<RenderContent>> steps)
        => steps.IsEmpty ? IO.pure(content) : IO.lift(() => Optional(content.DocumentOwner)).Bind(owner => owner.Match(
            Some: doc => Recorded(doc, content, record, Changed(content, RenderContent.ChangeContexts.Program, steps)),
            None: () => Changed(content, RenderContent.ChangeContexts.Ignore, steps))).OnMainThread;

    private static IO<RenderContent> Recorded(RhinoDoc doc, RenderContent content, Func<ContentUndoHelper, bool> record, IO<RenderContent> edit)
        => Commits.Commit(doc, content.Name, (from undo in use(() => new ContentUndoHelper(doc))
                                              from recorded in Calls.Accepted(() => !doc.UndoRecordingIsActive || record(undo))
                                              from edited in Changing(doc, edit)
                                              select edited).Bracket()).Map(static committed => committed.Value);

    internal static RenderContent.ChangeContexts Context(RenderContent content)
        => content.DocumentOwner is null ? RenderContent.ChangeContexts.Ignore : RenderContent.ChangeContexts.Program;

    internal static IO<RenderContent> Changed(RenderContent content, RenderContent.ChangeContexts context, Seq<Step<RenderContent>> steps)
        => (Scopes.Acquired(IO.lift(() => content.BeginChange(context)), _ => IO.lift(content.EndChange)) >> EditStage.InPlace<RenderContent>().Apply(content, steps)).Bracket();

    public static IO<RenderContent> Replace(RenderContent content, ContentReplacement by)
        => Calls.Of(() => content.DocumentOwner).Bind(doc => Recorded(doc, content, undo => undo.ModifyContent(content), by switch {
            ContentReplacement.With { Content: var replacement } => IO.lift(() => {
                Guid id = content.Id;
                return Fault.Unless(Adopted(replacement, content.Replace(replacement)), RhinoReason.Declined, id).Bind(_ => {
                    SetOwnership(replacement, owned: false);
                    return Conversions.Required(RenderContent.FromId(doc, id), subject: id);
                });
            }),
            ContentReplacement.OfType { TypeId: var type, KeepParameters: var keep } => Calls.Of(() => Utilities.ChangeContentType(content, type, keep)),
        })).OnMainThread;

    public static IO<Unit> Save(RenderContent content, FilePath file, RenderContent.EmbedFilesChoice embed = RenderContent.EmbedFilesChoice.AlwaysEmbed)
        => Calls.Accepted(() => content.SaveToFile(file.To(), embed)).OnMainThread;

    public static unsafe IO<Unit> Refresh(RenderContent content)
        => IO.lift(() => Native.Value<byte>(content, _ => HostNative.rhino_content_refresh((void*)content.CppPointer), content)).Map(static _ => unit).OnMainThread;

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

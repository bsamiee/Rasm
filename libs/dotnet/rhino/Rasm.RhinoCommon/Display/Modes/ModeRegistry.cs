using Rasm.Editing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.Viewport;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.PlugIns;
using UUIDNext;

namespace Rasm.RhinoCommon.Display.Modes;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ModeRule(Guid Mode, Func<RhinoObject, bool> Applies) {
    private static readonly DictionaryCodec<HashMap<Guid, Guid>> s_mark = DictionaryCodec.Json<HashMap<Guid, Guid>>(nameof(ModeRule), 1);

    public Option<ViewportTarget> Viewport { get; init; }

    // --- [OVERRIDES]

    private static IO<HashMap<Guid, HashMap<Guid, Guid>>> Overrides(RhinoDoc doc, Seq<Guid> objects)
        => Attributes.DisplayModeOverrides(doc, objects).Map(static rows => rows.Map(static modes =>
            toHashMap(toSeq<(Option<Guid> Viewport, Guid Mode)>(modes).Map(static row => (Conversions.Unset(row.Viewport), row.Mode)))));

    internal static IO<Unit> Reassigned(RhinoDoc doc, HashMap<Guid, Guid> moves)
        => from candidates in IO.lift(() => Conversions.Rows(doc.Objects.GetObjectList(
               new ObjectEnumeratorSettings { HiddenObjects = true, LockedObjects = true, IncludeLights = true })).Map(static found => found.Id).Strict())
           from current in Overrides(doc, candidates)
           let affected = toSeq(current.Keys).Filter(id => current[id].Values.Exists(moves.ContainsKey)).Strict()
           from written in when(!affected.IsEmpty, ObjectEdits.Attributes(doc, new ObjectTarget.Ids(affected), found => {
               HashMap<Guid, Guid> slots = current[found.Id];
               return toSeq<(Guid Slot, Guid Mode)>(slots).Choose(slot =>
                       moves.Find(slot.Mode).Map(target => AttributeSteps.DisplayMode(Some(target), Conversions.Present(slot.Slot))))
                   .Add(s_mark.Edit<ObjectAttributes>(mark => mark.Map(prior =>
                       prior.Map((slot, mode) => slots.Find(slot) == Some(mode) ? moves.Find(mode).IfNone(mode) : mode))));
           }, ObjectModes.Ignored).Map(unit)).As()
           select unit;

    // --- [RECONCILIATION]

    public static IO<Seq<Guid>> Reconcile(RhinoDoc doc, Seq<ModeRule> rules, Seq<RhinoObject> objects, Redraw redraw)
        => (Assigned(rules) >> Applied(doc, rules, objects, redraw)).OnMainThread;

    private static IO<Seq<Guid>> Applied(RhinoDoc doc, Seq<ModeRule> rules, Seq<RhinoObject> objects, Redraw redraw)
        => (from targets in rules.Choose(static rule => rule.Viewport).Distinct().MapM(target =>
                Viewports.With(doc, target, row => IO.pure((target, row.Viewport.Id))))
            let resolved = toHashMap(targets)
            let slots = rules.Map(rule => (Slot: rule.Viewport.Map(target => resolved[target]).IfNone(Guid.Empty), Rule: rule)).Strict()
            let unique = toSeq(objects.DistinctBy(static found => found.Id)).Strict()
            from sources in IO.lift(Calls.Each(unique, (found, index) =>
                Fault.Unless(found.Document?.RuntimeSerialNumber == doc.RuntimeSerialNumber, RhinoReason.Mismatched, found.Id, index).Map(_ => found.Id)))
            from current in Overrides(doc, sources)
            from planned in IO.lift(() => unique.Traverse(found => s_mark.Read(found).Map(mark => (
                found.Id,
                Steps: Edits(current.Find(found.Id).IfNone(HashMap<Guid, Guid>()), mark.IfNone(HashMap<Guid, Guid>()),
                    toHashMap(slots.Filter(row => row.Rule.Applies(found)).Map(static row => (row.Slot, row.Rule.Mode))))))).As())
            let writes = toHashMap(planned.Filter(static row => !row.Steps.IsEmpty))
            from written in writes.IsEmpty
                ? IO.pure(Seq<Guid>())
                : Commits.Commit(doc, "Apply display mode rules",
                    ObjectEdits.Attributes(doc, new ObjectTarget.Ids(toSeq(writes.Keys)), found => writes[found.Id]), Some(redraw))
            select written).OnMainThread;

    private static Seq<Step<ObjectAttributes>> Edits(HashMap<Guid, Guid> current, HashMap<Guid, Guid> marked, HashMap<Guid, Guid> desired) {
        Seq<Guid> ruled = toSeq(desired.Keys.Concat(marked.Keys).Distinct())
            .Filter(slot => current.Find(slot).ForAll(mode => marked.Find(slot) == Some(mode))).Strict();
        HashMap<Guid, Guid> next = toHashMap(ruled.Choose(slot => desired.Find(slot).Map(mode => (slot, mode))));
        Seq<Step<ObjectAttributes>> writes = ruled.Filter(slot => current.Find(slot) != next.Find(slot))
            .Map(slot => AttributeSteps.DisplayMode(next.Find(slot), Conversions.Present(slot))).Strict();
        return next == marked ? writes : writes.Add(s_mark.Edit<ObjectAttributes>(_ => Conversions.Present(!next.IsEmpty, next)));
    }

    // --- [REGISTRATION]

    public static IO<Unit> Declared(Seq<ModeRule> rules)
        => (from assignable in Assigned(rules)
            from touched in Touched.PerTurn().Within(pending => Drained(rules, pending))
            from arrived in DocumentEvents.Each(doc => Drained(rules, [(doc.RuntimeSerialNumber, Option<Guid>.None)]))
            select unit).Scoped();

    private static IO<Unit> Assigned(Seq<ModeRule> rules)
        => rules.Map(static rule => rule.Mode).Distinct().IterM(static mode => DisplayModes.With(mode, static description =>
            IO.lift(Fault.Unless(description.AllowObjectAssignment, RhinoReason.Unsupported, description.EnglishName))));

    private static HostEvent<(uint Document, Option<Guid> Object)> Touched
        => (DocumentEvents.ObjectAdded + DocumentEvents.ObjectUndeleted)
                .Choose(static args => Optional(args.TheObject).Bind(found => Conversions.Serial(found.Document)
                    .Map(serial => (Document: serial, Object: Some(found.Id)))))
            + DocumentEvents.ObjectReplaced.Choose(static args => Some((Document: args.DocumentSerial, Object: Some(args.Added.Id))))
            + DocumentEvents.AttributesChanged
                .Choose(static args => Optional(args.Document)
                    .Filter(static doc => doc is { UndoActive: false, RedoActive: false })
                    .Map(doc => (Document: doc.RuntimeSerialNumber, Object: Some(args.RhinoObject.Id))))
            + DocumentEvents.LayersChanged
                .Choose(static args => Conversions.Serial(args.Document).Map(static serial => (Document: serial, Object: Option<Guid>.None)));

    private static IO<Unit> Drained(Seq<ModeRule> rules, Seq<(uint Document, Option<Guid> Object)> pending)
        => toSeq(pending.GroupBy(static key => key.Document, static key => key.Object))
            .Choose(static touched => Optional(RhinoDoc.FromRuntimeSerialNumber(touched.Key)).Map(doc => (Document: doc, Objects: toSeq(touched))))
            .MapM(row => IO.lift(() => Candidates(row.Document, row.Objects)).Bind(objects => Applied(row.Document, rules, objects, new Redraw.AllViews(Deferred: true))))
            .Map(static _ => unit);

    private static Seq<RhinoObject> Candidates(RhinoDoc doc, Seq<Option<Guid>> touched)
        => (touched.Exists(static held => held.IsNone)
                ? Conversions.Rows(doc.Objects.GetObjectList(new ObjectEnumeratorSettings { HiddenObjects = true, LockedObjects = true, IncludeLights = true }))
                : touched.Somes().Distinct().Choose(id => Optional(doc.Objects.FindId(id))))
            .Filter(static found => !found.IsDeleted && !found.IsReference && !found.IsInstanceDefinitionGeometry)
            .Strict();
}

internal sealed class ModeRegistry(Guid owner, FolderPath package) {
    private sealed record Plan(Guid Id, DisplayModeDefinition Mode, Preference<Option<ModeProfile>> Entry,
        Option<ModeProfile> Prior, Option<ModeTable> Live, ModePatch Default, ViewportStyle Unstored) {
        internal ModeTable Desired => Live.Match(
            Some: held => Prior.Map(previous => held.Rebasing(previous.Table, Default.Table)).IfNone(held),
            None: () => Default.Table);

        internal IO<ViewportStyle> Kept()
            => ModeStore.IsPublished(Id)
                ? ModeStore.Unstored(Id).Map(live => live.Rebased(Prior.Bind(static profile => profile.Native).IfNone(Unstored), Unstored))
                : IO.pure(Unstored with { Lighting = new ViewportLighting() });

        internal IO<Option<Guid>> Commit()
            => from desired in IO.lift(() => Desired)
               from native in Kept()
               let patch = Live.Match(held => Default.Applying(held, desired), () => Default with { Table = desired })
               from changed in Native.Available || Live != Some(desired)
                   ? ModeStore.Apply(Id, Mode, Live, patch, native)
                   : IO.pure(Option<Guid>.None)
               let profile = new ModeProfile(toSeq(Default.Table.Ordered), Conversions.Present(!Unstored.IsEmpty, Unstored))
               from stored in when(Prior != Some(profile), Entry.Write(Some(profile))).As()
               select Live.IsNone ? Some(Id) : changed;
    }

    private SettingsNode Records => SettingsNode.Of(owner).Child(nameof(DisplayModes)) with { Hidden = true };

    internal static IO<ModeRegistry> Current
        => from id in IO.lift(static () => Session.Product)
           from folder in IO.lift(static () => Session.PackageFolder)
           select new ModeRegistry(id, folder);

    internal static IO<ModeRegistry> For(Guid owner)
        => Calls.Of(() => PlugIn.Find(owner)).Bind(plugIn => IO.lift(FilePath.From(plugIn.GetType().Assembly.Location)))
            .Map(file => new ModeRegistry(owner, file.Folder));

    // --- [REGISTRATION]

    internal IO<Unit> Declare(DisplayModeSpec spec)
        => (from scope in IO.env
            let registered = Ref(HashMap<Guid, Owned<PipelineDefinition>>())
            let successors = toHashMap(spec.Successors.AsIterable().Map(pair => (Uuid.NewNameBased(owner, pair.Key), DisplayModes.Id(owner, pair.Value))))
            let refresh = DisplayModes.Serialized(
                from modes in spec.Modes
                from pipelines in IO.lift(Conversions.Unique(modes.Choose(static mode => mode.Pipeline).Distinct(), static pipeline => pipeline.Id))
                from added in pipelines.IterM(pipeline => registered.Value.Find(pipeline.Id).Match(
                    Some: held => IO.lift(Fault.Unless(held.Value == pipeline, RhinoReason.Taken, pipeline.Id)),
                    None: () => Scopes.Replace(registered, pipeline.Id, pipeline.Register().Map(_ => pipeline)).Scoped(Some(scope)).Map(unit)))
                from reconciled in Reconcile(spec, modes)
                let active = toHashSet(pipelines.Map(static pipeline => pipeline.Id))
                let unused = toSeq(registered.Value.Keys).Filter(id => !active.Contains(id)).Strict()
                from released in when(!unused.IsEmpty, ModeStore.Pipelines.Bind(referenced =>
                    unused.Filter(id => !referenced.Contains(id)).IterM(id => Scopes.Clear(registered, id)))).As()
                select unit)
            from loaded in refresh
            from opened in when(!successors.IsEmpty, DocumentEvents.Opened.Within(args =>
                from doc in IO.lift(() => Conversions.Required(args.Document))
                from installed in DisplayModes.Catalog.Map(static modes => toHashSet(modes.Map(static mode => mode.Id)))
                let absent = successors.Filter((source, _) => !installed.Contains(source))
                let accepted = toHashMap(toSeq(absent.Keys).Choose(source => Destination(absent, [], source).Filter(installed.Contains).Map(target => (source, target))))
                from moved in Reassigned(doc, accepted)
                select unit)).As()
            from refreshed in Monoid.combine(spec.Refreshed).Within(_ => refresh)
            select unit).Scoped();

    // --- [PLANS]

    private Preference<Option<ModeProfile>> Stored(Guid id, bool standalone = false)
        => Preference.Stored<ModeProfile>(standalone ? Records.Child(nameof(DisplayModes.Ensure)) : Records, new Key.Named(id.ToString("D")));

    private static IO<Option<ModeProfile>> Readable(Preference<Option<ModeProfile>> entry)
        => entry.Read | @catch(static error => error.Only(RhinoReason.Unreadable), IO.pure(Option<ModeProfile>.None));

    private IO<Plan> Planned(Guid id, DisplayModeDefinition mode, IO<Option<ModeTable>> existing, bool standalone = false)
        => from valid in IO.lift(Fault.Unless(id != mode.Base, RhinoReason.Invalid, id))
           from preparatory in ModeStore.Prepared(mode, package)
           from piped in IO.lift(Fault.Unless(mode.Pipeline.IsNone || preparatory.Rows.Rows.ContainsKey(ModeKey.PipelineId), RhinoReason.Missing, (mode.Name, Key: ModeKey.PipelineId)))
           from origin in IO.lift(ModePatch.Of(mode.Registration.AddOrUpdate(ModeKey.Order, 0)
               .AddOrUpdate(ModeKey.DerivedFrom, mode.Base)))
           let combined = new ModePatch(preparatory.Rows.With(origin.Table), preparatory.Patch.Keys.AddOrUpdateRange(origin.Keys.AsIterable()))
           let entry = Stored(id, standalone)
           from prior in Readable(entry)
           from live in existing
           select new Plan(id, mode, entry, prior, live, combined, preparatory.Native);

    private IO<Plan> Planned(DisplayModeDefinition mode) {
        Guid id = DisplayModes.Id(owner, mode);
        return Planned(id, mode, ModeStore.Existing(id), standalone: true);
    }

    internal IO<Guid> Ensure(DisplayModeDefinition mode)
        => from plan in Planned(mode)
           from changed in plan.Commit()
           from saved in DisplayModes.Published(changed.ToSeq())
           select plan.Id;

    internal IO<Seq<DisplayModeInfo>> Ensured
        => from catalog in DisplayModes.Catalog
           from held in catalog.MapM(mode => Readable(Stored(mode.Id, standalone: true)).Map(profile => profile.Map(_ => mode)))
           select held.Somes().Strict();

    internal IO<Unit> Remove(Guid id) {
        Preference<Option<ModeProfile>> entry = Stored(id, standalone: true);
        return (from record in entry.Read
                from declared in Stored(id).Read
                from live in ModeStore.Existing(id)
                from removed in live.Match(
                    Some: _ => (from target in IO.lift(record.Filter(_ => declared.IsNone)
                            .Bind(static profile => profile.Table.Rows.Find(ModeKey.DerivedFrom)).Bind(parseGuid)
                            .Filter(target => target != Guid.Empty && target != id).ToFin(Fault.Of(RhinoReason.Unwritable, id)))
                                from retired in Retire(HashMap((id, target)), standalone: true)
                                from moved in IO.lift(Fault.Unless(!retired.IsEmpty, RhinoReason.Unsupported, id))
                                from published in DisplayModes.Published([], retired)
                                select published),
                    None: () => record.IsSome ? entry.Write(None) : unitIO)
                select removed).Uninterrupted;
    }

    internal IO<T> Preview<T>(DisplayModeDefinition mode, Func<DisplayModeDescription, IO<T>> body)
        => Native.Available
            ? Planned(mode).Bind(plan => plan.Kept().Bind(native => ModeStore.Detached(mode, plan.Desired, native, body)))
            : ModeStore.Preview(mode.Base, mode, body);

    // --- [RECONCILIATION]

    internal IO<Seq<Guid>> Reconcile(DisplayModeSpec spec, Seq<DisplayModeDefinition> definitions)
        => from declared in IO.lift(Conversions.Unique(definitions.Map(mode => (Id: DisplayModes.Id(owner, mode), Mode: mode)).Strict(), static row => row.Id))
           from catalog in DisplayModes.Catalog
           let installed = toHashMap(catalog.Map(static mode => (mode.Id, mode)))
           from plans in declared.MapM(row => Planned(row.Id, row.Mode,
               installed.ContainsKey(row.Id) ? DisplayModes.Keys(row.Id).Map(Some) : IO.pure(Option<ModeTable>.None)))
           let active = toHashSet(declared.Map(static row => row.Id))
           let candidates = catalog.Filter(mode => mode.Id == Uuid.NewNameBased(owner, mode.EnglishName) && !active.Contains(mode.Id))
           from imported in DisplayModes.Commit(plans.Map(static plan => plan.Commit()), Some(Retired(spec, candidates)))
           select imported;

    private IO<Seq<Guid>> Retired(DisplayModeSpec spec, Seq<DisplayModeInfo> candidates)
        => candidates.MapM(mode =>
               from live in DisplayModes.Keys(mode.Id)
               from recorded in Stored(mode.Id).Read
               from ensured in Stored(mode.Id, standalone: true).Read
               let next = spec.Successors.Find(mode.EnglishName).Map(successor => DisplayModes.Id(owner, successor)) || live.Rows.Find(ModeKey.DerivedFrom).Bind(parseGuid)
               select next.Filter(target => target != Guid.Empty && target != mode.Id && ensured.IsNone && recorded.Exists(prior => prior.Table.Owned == live.Owned))
                   .Map(target => (mode.Id, target)))
            .Bind(unedited => Retire(toHashMap(unedited.Somes()), standalone: false));

    private IO<Seq<Guid>> Retire(HashMap<Guid, Guid> moves, bool standalone)
        => from catalog in moves.IsEmpty ? IO.pure(Seq<DisplayModeInfo>()) : DisplayModes.Catalog
           let modes = toHashMap(catalog.Map(static mode => (mode.Id, mode)))
           let retired = toSeq(moves.Keys).Choose(source =>
               from target in Destination(moves, [], source)
               from old in modes.Find(source)
               from replacement in modes.Find(target)
               where !old.AllowObjectAssignment || (Native.Available && replacement.AllowObjectAssignment)
               select (Id: source, Target: target)).Strict()
           let replacements = toHashMap(retired)
           from moved in when(!retired.IsEmpty, IO.lift(static () => Conversions.Rows(RhinoDoc.OpenDocuments()))
               .Bind(documents => documents.IterM(doc => Reassigned(doc, replacements)))).As()
           from deleted in retired.IterM(mode =>
               ModeStore.Delete(mode.Id) >> SettingsNode.Options.Child("DisplayAttributesManager").Delete(mode.Id.ToString("D")) >> Stored(mode.Id, standalone).Write(None))
           select retired.Map(static mode => mode.Id).Strict();

    private static Option<Guid> Destination(HashMap<Guid, Guid> moves, HashSet<Guid> visited, Guid source)
        => visited.Contains(source) ? None : moves.Find(source).Match(
            Some: target => Destination(moves, visited.Add(source), target),
            None: () => Some(source));

    private static IO<Unit> Reassigned(RhinoDoc doc, HashMap<Guid, Guid> moves) {
        HashMap<Guid, Guid> moved = moves.Filter(static (source, target) => source != target);
        return moved.IsEmpty ? unitIO :
            (from viewports in Viewports.Edit(doc, new ViewportSet.Every(ViewTypeFilter.All, Details: true),
                 row => Viewports.Mode(row.Viewport).Bind(id => moved.Find(id)).Match(
                     Some: target => DisplayModes.Select(row.Viewport, target),
                     None: static () => unitIO),
                 new Redraw.AllViews(Deferred: true))
             from named in NamedViews.Reassigned(doc, moved)
             from objects in when(Native.Available, ModeRule.Reassigned(doc, moved)).As()
             from animation in use(Calls.Of(() => doc.AnimationProperties)).Bind(held => IO.lift(() => moved.Find(held.DisplayMode).Iter(target => {
                 held.DisplayMode = target;
                 doc.AnimationProperties = held;
             }))).Bracket()
             select unit).OnMainThread;
    }
}

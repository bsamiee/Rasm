using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.PlugIns;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Skia.Editing;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.PlugIns;
using UUIDNext;

namespace Rasm.RhinoCommon.Display.Modes;

internal sealed class ModeRegistry(Guid owner, FolderPath package) {
    private SettingsNode Records => new(new SettingsRoot.PlugInNode(owner), [nameof(DisplayModes)]);

    internal static IO<ModeRegistry> Current
        => from id in IO.lift(static () => Session.Product)
           from folder in IO.lift(HostLifecycle.PackageFolder)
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

    private sealed record Plan(Guid Id, DisplayModeDefinition Mode, Preference<Option<ModeProfile>> Entry, Option<ModeTable> Prior, Option<ModeTable> Live, ModePatch Patch) {
        internal ModeTable Desired => Live.Match(
            Some: held => Prior.Map(previous => held.Rebasing(previous, Patch.Table)).IfNone(held),
            None: () => Patch.Table);

        internal IO<Option<Guid>> Commit()
            => from desired in IO.lift(() => Desired)
               let changed = Live != Some(desired)
               from written in when(changed, ModeStore.Apply(Id, Mode, Live,
                   Live.Match(held => Patch.Applying(held, desired), () => Patch with { Table = desired })).Map(unit)).As()
               from stored in when((Prior.IsSome || desired == Patch.Table) && Prior != Some(Patch.Table), Entry.Write(Some(new ModeProfile(Patch.Table.Ordered)))).As()
               select Conversions.Present(changed, Id);
    }

    private Preference<Option<ModeProfile>> Stored(Guid id, bool standalone = false)
        => Preference.Stored<ModeProfile>(new PreferenceSource.Node(standalone ? Records.Child(nameof(DisplayModes.Ensure)) : Records, Hidden: true), new Key.Named(id.ToString("D")));

    private IO<Plan> Planned(Guid id, DisplayModeDefinition mode, ModeTable source, IO<Option<ModeTable>> existing, bool standalone = false)
        => from valid in IO.lift(Fault.Unless(id != mode.Base, RhinoReason.Invalid, id))
           from piped in IO.lift(Fault.Unless(mode.Pipeline.IsNone || source.Rows.ContainsKey(ModeKey.PipelineId), RhinoReason.Missing, (mode.Name, Key: ModeKey.PipelineId)))
           from patch in IO.lift(ModePatch.Of(mode.Overrides, package))
           from baseline in ModeStore.Prepared(mode, source, patch)
           from origin in IO.lift(ModePatch.Of(mode.Registration.AddOrUpdate(ModeKey.Order, new ModeValue.Whole(0))
               .AddOrUpdate(ModeKey.DerivedFrom, new ModeValue.Id(mode.Base))))
           let combined = new ModePatch(baseline.With(origin.Table), patch.Keys.AddOrUpdateRange(origin.Keys.AsIterable()))
           let entry = Stored(id, standalone)
           from prior in entry.Read
           from live in existing
           select new Plan(id, mode, entry, prior.Map(static profile => profile.Table), live, combined);

    private IO<Plan> Planned(DisplayModeDefinition mode) {
        Guid id = DisplayModes.Id(owner, mode);
        return DisplayModes.Keys(mode).Bind(source => Planned(id, mode, source, ModeStore.Existing(id), standalone: true));
    }

    internal IO<Guid> Ensure(DisplayModeDefinition mode)
        => from plan in Planned(mode)
           from changed in plan.Commit()
           from saved in DisplayModes.Published(changed.ToSeq())
           select plan.Id;

    internal IO<T> Preview<T>(DisplayModeDefinition mode, Func<DisplayModeDescription, IO<T>> body)
        => Planned(mode).Bind(plan => ModeStore.Detached(mode, plan.Desired, body));

    // --- [RECONCILIATION]

    internal IO<Seq<Guid>> Reconcile(DisplayModeSpec spec, Seq<DisplayModeDefinition> definitions)
        => from declared in IO.lift(Conversions.Unique(definitions.Map(mode => (Id: DisplayModes.Id(owner, mode), Mode: mode)).Strict(), static row => row.Id))
           from catalog in DisplayModes.Catalog
           let installed = toHashMap(catalog.Map(static mode => (mode.Id, mode)))
           from bases in declared.Map(static row => (row.Mode.Base, row.Mode.Basis)).Distinct()
               .MapM(static source => ModeStore.Basis(source.Base, source.Basis).Map(table => (source, table)))
           let sources = toHashMap(bases)
           from plans in declared.MapM(row => Planned(row.Id, row.Mode, sources[(row.Mode.Base, row.Mode.Basis)],
               installed.ContainsKey(row.Id) ? DisplayModes.Keys(row.Id).Map(Some) : IO.pure(Option<ModeTable>.None)))
           let active = toHashSet(declared.Map(static row => row.Id))
           let candidates = catalog.Filter(mode => mode.Id == Uuid.NewNameBased(owner, mode.EnglishName) && !active.Contains(mode.Id))
           from imported in DisplayModes.Commit(plans.Map(static plan => plan.Commit()), Some(Retired(spec, candidates)))
           select imported;

    private IO<Seq<Guid>> Retired(DisplayModeSpec spec, Seq<DisplayModeInfo> candidates)
        => from unedited in candidates.MapM(mode =>
               from live in DisplayModes.Keys(mode.Id)
               from recorded in Stored(mode.Id).Read
               from ensured in Stored(mode.Id, standalone: true).Read
               let next = spec.Successors.Find(mode.EnglishName).Map(successor => DisplayModes.Id(owner, successor)) || live.Rows.Find(ModeKey.DerivedFrom).Bind(parseGuid)
               select next.Filter(target => target != Guid.Empty && target != mode.Id && ensured.IsNone && recorded.Exists(prior => prior.Table.Owned == live.Owned))
                   .Map(target => (mode.Id, target)))
           let moves = toHashMap(unedited.Somes())
           from catalog in moves.IsEmpty ? IO.pure(Seq<DisplayModeInfo>()) : DisplayModes.Catalog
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
               ModeStore.Delete(mode.Id) >> SettingsNode.Options.Child("DisplayAttributesManager").Delete(mode.Id.ToString("D")) >> Stored(mode.Id).Write(None))
           select retired.Map(static mode => mode.Id).Strict();

    private static Option<Guid> Destination(HashMap<Guid, Guid> moves, HashSet<Guid> visited, Guid source)
        => visited.Contains(source) ? None : moves.Find(source).Match(
            Some: target => Destination(moves, visited.Add(source), target),
            None: () => Some(source));

    private static IO<Unit> Reassigned(RhinoDoc doc, HashMap<Guid, Guid> moves) {
        HashMap<Guid, Guid> moved = moves.Filter(static (source, target) => source != target);
        return moved.IsEmpty ? unitIO :
            (from viewports in Viewports.Edit(doc, new ViewportSet.Every(ViewTypeFilter.All, Details: true),
                 viewport => DisplayModes.Shown(viewport).Bind(id => moved.Find(id)).Match(
                     Some: target => DisplayModes.Select(viewport, target),
                     None: static () => unitIO),
                 new Redraw.AllViews(Deferred: true))
             from named in NamedViews.Reassigned(doc, moved)
             from objects in when(Native.Available, ModeRule.Reassigned(doc, moved)).As()
             from animation in AnimationSequence.Reassigned(doc, moved)
             select unit).OnMainThread;
    }
}

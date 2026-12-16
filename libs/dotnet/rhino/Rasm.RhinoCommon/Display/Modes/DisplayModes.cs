using Rasm.Data.Files;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Traversals;
using Rasm.UI.Editing;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using UUIDNext;

namespace Rasm.RhinoCommon.Display.Modes;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record DisplayModeDefinition(string Name, Guid Base) {
    public Seq<Step<DisplayModeDescription>> Steps { get; init; }
    public HashMap<ModeKey, ModeValue> Keys { get; init; }
    public Option<PipelineDefinition> Pipeline { get; init; }

    internal HashMap<ModeKey, ModeValue> Requested
        => Keys.AddOrUpdate(ModeKey.Name, new ModeValue.Text(Name))
            .AddOrUpdateRange(Pipeline.Map(static pipeline => (ModeKey.PipelineId, (ModeValue)new ModeValue.Id(pipeline.Id))).ToSeq());
}

public sealed record DisplayModeSpec(IO<Seq<DisplayModeDefinition>> Modes) {
    public HashMap<string, DisplayModeDefinition> Successors { get; init; }
    public Seq<HostEvent<Unit>> Refreshed { get; init; }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class DisplayModes {

    // --- [IDENTITY]

    public static Guid Id(Guid owner, DisplayModeDefinition mode) => Uuid.NewNameBased(owner, mode.Name);

    private static IO<Guid> Owner => IO.lift(static () => Session.PlugIn.Map(static plugIn => plugIn.Id));

    // --- [REGISTRATION]

    public static IO<Unit> Declared(DisplayModeSpec spec)
        => (from modes in spec.Modes
            from registered in modes.Choose(static mode => mode.Pipeline).MapM(static pipeline => pipeline.Register())
            from loaded in Reconcile(spec)
            from opened in when(!spec.Successors.IsEmpty, DocumentEvents.Opened.Within(args =>
                from doc in IO.lift(() => Conversions.Required(args.Document))
                from owner in Owner
                from moved in Reassigned(doc, toHashMap(spec.Successors.AsIterable().Map(pair => (Uuid.NewNameBased(owner, pair.Key), Id(owner, pair.Value)))))
                select moved)).As()
            from refreshed in spec.Refreshed.Fold(HostEvent.Empty<Unit>(), static (all, next) => all + next).Within(_ => Reconcile(spec).Map(static _ => unit))
            select unit).Scoped();

    // --- [RECONCILIATION]

    public static IO<Seq<Guid>> Reconcile(DisplayModeSpec spec)
        => from owner in Owner
           from package in IO.lift(static () => Session.Assembly.Bind(static assembly => FilePath.From(assembly.Location)).Map(static file => file.Folder))
           from modes in spec.Modes
           from present in Products.Acquired(Products.Many(static () => DisplayModeDescription.GetDisplayModes()).OnMainThread)
               .Map(static held => toHashMap(held.Map(static mode => (mode.Id, mode.EnglishName))))
               .Bracket()
           from bases in modes.Map(static mode => mode.Base).Distinct().MapM(static id => ModeStore.Current.BaseKeys(id).Map(table => (id, table)))
           let sources = toHashMap(bases)
           from plans in modes.MapM(mode => Planned(Id(owner, mode), mode, sources[mode.Base], package, present))
           let declared = toHashSet(plans.Map(static plan => plan.Id))
           let imported = plans.Filter(static plan => plan.Change.Imports).Strict()
           let candidates = toSeq<(Guid Id, string Name)>(present)
               .Filter(mode => mode.Id == Uuid.NewNameBased(owner, mode.Name) && !declared.Contains(mode.Id))
               .Map(mode => (mode.Id, Successor: spec.Successors.Find(mode.Name).Map(successor => Id(owner, successor))))
               .Strict()
           from retired in (from moved in imported.MapM(plan => ModeStore.Current.Apply(plan, package))
                            from recorded in plans.Filter(static plan => plan.Change.Records).MapM(static plan => Record(plan.Id, plan.Owned))
                            from gone in Retired(candidates)
                            select gone).Ensuring(IO.lift(DisplayModeDescription.SaveDisplayModes).OnMainThread)
           from redrawn in when(!imported.IsEmpty, Redrawn).As()
           from raised in IO.lift(() => (ModeStore.Current.Imported(imported.Map(static plan => plan.Id)), Raise(retired)))
           select imported.Map(static plan => plan.Id).Strict();

    private static IO<ModePlan> Planned(Guid id, DisplayModeDefinition mode, ModeTable source, FolderPath package, HashMap<Guid, string> present)
        => from piped in mode.Pipeline.Traverse(_ => IO.lift(Fault.Unless(source.Rows.ContainsKey(ModeKey.PipelineId), RhinoReason.Missing, (mode.Name, Key: ModeKey.PipelineId)))).As()
           let wanted = HashMap<ModeKey, ModeValue>((ModeKey.Order, new ModeValue.Whole(0)), (ModeKey.AddToMenu, new ModeValue.Flag(Value: true)))
               .AddOrUpdateRange(Conversions.Present(
                   source.Rows.Find(ModeKey.Order).Bind(ModeValue.Integral).Exists(static order => order < 0), (ModeKey.DerivedFrom, (ModeValue)new ModeValue.Id(mode.Base))).ToSeq())
               .AddOrUpdateRange(mode.Requested.AsIterable())
           from formatted in IO.lift(ModeTable.Of(wanted, package))
           from touched in mode.Steps.IsEmpty ? IO.pure(ModeTable.Unconfigured) : ModeStore.Current.Edited(mode.Base, source, mode.Steps).Map(edited => edited.Since(source))
           from live in present.ContainsKey(id) ? Keys(id).Map(static table => Some(table)) : IO.pure(Option<ModeTable>.None)
           from recorded in Recorded(id)
           let written = touched.With(formatted)
           select new ModePlan(id, mode.Base, source.With(written), written.Owned, wanted, live.Match(
               Some: held => held.Holds(written, wanted, package) ? ModeChange.Recorded : recorded.Exists(held.Covers) ? ModeChange.Imported : ModeChange.Kept,
               None: static () => ModeChange.Imported));

    private static IO<Seq<Guid>> Retired(Seq<(Guid Id, Option<Guid> Successor)> candidates)
        => from unedited in candidates.MapM(static mode =>
               from live in Keys(mode.Id)
               from recorded in Recorded(mode.Id)
               select Conversions.Present(recorded.Exists(live.Covers), (mode.Id, Successor: mode.Successor || live.Rows.Find(ModeKey.DerivedFrom).Bind(parseGuid))))
           let retired = unedited.Somes().Strict()
           from moves in IO.lift(retired.Traverse(static mode => Conversions.Required(mode.Successor).Map(target => (mode.Id, target))).As())
           from moved in Reassigned(toHashMap(moves))
           from deleted in retired.MapM(static mode =>
               from removed in Products.Accepted(() => DisplayModeDescription.DeleteDisplayMode(mode.Id)).OnMainThread
               from forgotten in SettingsNode.Options.Child("DisplayAttributesManager").Delete(mode.Id.ToString("D"))
               from stored in IO.lift(Stored(mode.Id))
               from unrecorded in stored.Write(None)
               select unit)
           select retired.Map(static mode => mode.Id).Strict();

    // --- [EDITS]

    public static IO<Unit> Edit(Seq<Guid> modes, Seq<Step<DisplayModeDescription>> steps, HashMap<ModeKey, ModeValue> keys = default)
        => (from formatted in IO.lift(() => ModeTable.Of(keys, None))
            from patched in modes.Distinct().MapM(id => ModeStore.Current.Update(id, steps, formatted, keys).Map(changed => Conversions.Present(changed, id)))
            let changed = patched.Somes().Strict()
            from saved in IO.lift(DisplayModeDescription.SaveDisplayModes)
            from redrawn in when(!changed.IsEmpty, Redrawn).As()
            from raised in when(!formatted.Rows.IsEmpty, IO.lift(() => ModeStore.Current.Imported(changed))).As()
            select unit).OnMainThread;

    public static IO<Unit> Restore(Guid mode)
        => from restored in ModeStore.Current.Restore(mode)
           from saved in IO.lift(DisplayModeDescription.SaveDisplayModes).OnMainThread
           from redrawn in Redrawn
           select unit;

    public static IO<T> With<T>(Guid mode, Func<DisplayModeDescription, IO<T>> body)
        => use(Products.Of(() => DisplayModeDescription.GetDisplayMode(mode)).OnMainThread).Bind(body).Bracket();

    public static IO<T> Temporary<T>(DisplayModeDefinition mode, Func<Guid, IO<T>> body)
        => (from registered in mode.Pipeline.Traverse(static pipeline => pipeline.Register()).As()
            from rows in IO.lift(() => ModeTable.Of(mode.Requested, None))
            from added in Products.Acquired(
                ModeStore.Current.Added(mode.Base, rows, mode.Requested, mode.Steps),
                static id => Products.Accepted(() => DisplayModeDescription.DeleteDisplayMode(id)).OnMainThread)
            from used in body(added)
            select used).Bracket();

    public static Step<DisplayModeDescription> Faces(Option<Material> front, Option<Material> back)
        => Step.Write<DisplayModeDescription>(mode => IO.lift(() => (
                front.Traverse(material => Copied(mode.DisplayAttributes.FrontMaterial, material)).As(),
                back.Traverse(material => Copied(mode.DisplayAttributes.BackMaterial, material)).As())
            .Apply(static (_, _) => unit)
            .As()));

    // --- [FILES]

    public static IO<Guid> Import(FilePath file)
        => from imported in IO.lift(() => Conversions.Present(DisplayModeDescription.ImportFromFile(file.To(), interactive: false)).ToFin(Fault.Of(RhinoReason.Declined, file))).OnMainThread
           from raised in IO.lift(() => Raise([imported]))
           select imported;

    public static IO<Unit> Export(Guid mode, FilePath file) => With(mode, description => Products.Accepted(() => DisplayModeDescription.ExportToFile(description, file.To())));

    public static IO<ModeTable> Keys(Guid mode) => ModeStore.Current.Keys(mode);

    // --- [RECORDS]

    private static Fin<Preference<Option<string>>> Stored(Guid id)
        => SettingsNode.Current.Map(node => Preference.Stored<string>(new PreferenceSource.Node(node.Child(nameof(DisplayModes)), Hidden: true), new Key.Named(id.ToString("D"))));

    internal static IO<Option<ModeTable>> Recorded(Guid id)
        => IO.lift(Stored(id)).Bind(static stored => stored.Read).Bind(static text => IO.lift(text.Traverse(ModeTable.Read).As()));

    internal static IO<Unit> Record(Guid id, ModeTable owned)
        => from live in Keys(id)
           from stored in IO.lift(Stored(id))
           from written in stored.Write(Some(live.Restricted(owned).Owned.Serialized))
           select written;

    // --- [HOLDERS]

    private static IO<Unit> Reassigned(HashMap<Guid, Guid> moves)
        => IO.lift(static () => Conversions.Rows(RhinoDoc.OpenDocuments())).Bind(documents => documents.MapM(doc => Reassigned(doc, moves))).Map(static _ => unit);

    private static IO<Unit> Reassigned(RhinoDoc doc, HashMap<Guid, Guid> moves) {
        HashMap<Guid, Guid> moved = moves.Filter(static (source, target) => source != target);
        return from overrides in moved.IsEmpty ? IO.pure(HashMap<Guid, Seq<(Guid Slot, Guid Target)>>()) : ModeStore.Current.Overrides(doc, moved)
               from viewports in Viewports.Edit(
                   doc,
                   new ViewportSet.Every(ViewTypeFilter.All, Details: true),
                   viewport => Shown(viewport).Bind(id => moves.Find(id)).Match(
                       Some: target => With(target, mode => IO.lift(() => viewport.DisplayMode = mode).Map(static _ => unit)),
                       None: static () => IO.pure(unit)),
                   new Redraw.AllViews(Deferred: true))
               from others in when(!moved.IsEmpty,
                   NamedViews.Reassigned(doc, moved)
                   >> ObjectEdits.Attributes(doc, new ObjectTarget.Ids(toSeq(overrides.Keys)), found => overrides.Find(found.Id)
                       .Map(static rows => rows.Map(static held => AttributeSteps.DisplayMode(Some(held.Target), Conversions.Present(held.Slot))))
                       .IfNone([])).Map(static _ => unit)
                   >> AnimationSequence.Reassigned(doc, moved)).As()
               select unit;
    }

    private static Option<Guid> Shown(RhinoViewport viewport) {
        using DisplayModeDescription? mode = viewport.DisplayMode;
        return Optional(mode).Map(static held => held.Id);
    }

    private static IO<Unit> Redrawn => IO.lift(static () => Conversions.Rows(RhinoDoc.OpenDocuments()).Iter(static doc => doc.Views.Redraw())).OnMainThread;

    // --- [SIGNALS]

    private static readonly Atom<Option<Guid>> s_raised = Atom(Option<Guid>.None);

    private static HostEvent<DisplayModeChangedEventArgs> ModeChanged
        => HostEvent.Of<DisplayModeChangedEventArgs>(static handler => DisplayPipeline.DisplayModeChanged += handler, static handler => DisplayPipeline.DisplayModeChanged -= handler);

    public static HostEvent<Guid> Changed { get; } = HostEvent.Of(s_raised).Choose(identity)
        + ModeChanged.Choose(static args => Conversions.Present(!Switched(args), args.ChangedDisplayModeId));

    public static DocumentEvent<DisplayModeChangedEventArgs> Switches { get; } =
        ModeChanged.Choose(static args => Conversions.Present(Switched(args), args)).Documented(static args => Conversions.Serial(args.RhinoDoc));

    private static bool Switched(DisplayModeChangedEventArgs args)
        => Optional(args.Viewport).Exists(viewport => args.OldDisplayModeId != args.ChangedDisplayModeId && Shown(viewport) == Some(args.ChangedDisplayModeId));

    internal static Unit Raise(Seq<Guid> ids) => ids.Iter(static id => ignore(s_raised.Swap(_ => Some(id))));

    // --- [MATERIALS]

    private static readonly Seq<TextureType> s_slotted = [TextureType.Bitmap, TextureType.Emap, TextureType.Transparency];

    private static Fin<Unit> Copied(DisplayAttributeMaterial slot, Material material) {
        Seq<Texture> textures = Conversions.Rows(material.GetTextures());
        return from slotted in Products.Each(textures, static (texture, index) =>
                   Fault.Unless(s_slotted.Exists(type => type == texture.TextureType), RhinoReason.Unsupported, texture.TextureType, index))
               from colored in Try.lift(() =>
                   (slot.Diffuse, slot.Emission, slot.Shine, slot.Transparency, slot.IndexOfRefraction, slot.Reflectivity, slot.DisableLighting) =
                   (material.DiffuseColor, material.EmissionColor, material.Shine, material.Transparency, material.IndexOfRefraction, material.Reflectivity, material.DisableLighting)).Run()
               from textured in Products.Each(s_slotted, (type, index) => textures.Find(texture => texture.TextureType == type).Match(
                   Some: texture => Fault.Unless(slot.SetTexture(texture, type), RhinoReason.Declined, type, index),
                   None: () => Try.lift(() => slot.RemoveTexture(type)).Run().Map(static _ => unit)))
               select unit;
    }
}

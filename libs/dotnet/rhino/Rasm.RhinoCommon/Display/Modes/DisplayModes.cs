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
using Rhino.Commands;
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
        => (from scope in IO.env
            from owner in Owner
            from registered in atomIO(HashMap<Guid, PipelineDefinition>())
            let successors = toHashMap(spec.Successors.AsIterable().Map(pair => (Uuid.NewNameBased(owner, pair.Key), Id(owner, pair.Value))))
            let refresh = (from modes in spec.Modes
                           from pipelines in IO.lift(Conversions.Unique(modes.Choose(static mode => mode.Pipeline).Distinct(), static pipeline => pipeline.Id))
                           from added in pipelines.MapM(pipeline => registered.Value.Find(pipeline.Id).Match(
                               Some: held => IO.lift(Fault.Unless(held == pipeline, RhinoReason.Taken, pipeline.Id)),
                               None: () => pipeline.Register().Scoped(Some(scope))
                                   >> registered.SwapIO(current => current.Add(pipeline.Id, pipeline)).Map(unit)))
                           from reconciled in Reconcile(owner, spec, modes)
                           select unit)
            from loaded in refresh
            from opened in when(!successors.IsEmpty, DocumentEvents.Opened.Within(args =>
                IO.lift(() => Conversions.Required(args.Document)).Bind(doc => Reassigned(doc, successors)))).As()
            from refreshed in spec.Refreshed.Fold(HostEvent.Empty<Unit>(), static (all, next) => all + next).Within(_ => refresh)
            select unit).Scoped();

    // --- [RECONCILIATION]

    public static IO<Seq<Guid>> Reconcile(DisplayModeSpec spec)
        => Owner.Bind(owner => spec.Modes.Bind(modes => Reconcile(owner, spec, modes)));

    private static IO<Seq<Guid>> Reconcile(Guid owner, DisplayModeSpec spec, Seq<DisplayModeDefinition> definitions)
        => from declared in IO.lift(Conversions.Unique(definitions.Map(mode => (Id: Id(owner, mode), Mode: mode)).Strict(), static row => row.Id))
           from package in IO.lift(static () => Session.Assembly.Bind(static assembly => FilePath.From(assembly.Location)).Map(static file => file.Folder))
           from present in Products.Acquired(Products.Many(static () => DisplayModeDescription.GetDisplayModes()))
               .Map(static held => toHashMap(held.Map(static mode => (mode.Id, mode.EnglishName))))
               .Bracket().OnMainThread
           from bases in declared.Map(static row => row.Mode.Base).Distinct().MapM(static id => ModeStore.Basis(id).Map(table => (id, table)))
           let sources = toHashMap(bases)
           from plans in declared.MapM(row => Planned(row.Id, row.Mode, sources[row.Mode.Base], package, present.Find(row.Id)))
           let active = toHashSet(declared.Map(static row => row.Id))
           let candidates = toSeq<(Guid Id, string Name)>(present)
               .Filter(mode => mode.Id == Uuid.NewNameBased(owner, mode.Name) && !active.Contains(mode.Id))
               .Map(mode => (mode.Id, Successor: spec.Successors.Find(mode.Name).Map(successor => Id(owner, successor))))
               .Strict()
           from changes in (from applied in plans.MapM(static commit => commit)
                            from retired in Retired(candidates)
                            select (Imported: applied.Somes().Strict(), Retired: retired))
               .Ensuring(IO.lift(DisplayModeDescription.SaveDisplayModes).OnMainThread)
           from redrawn in when(!changes.Imported.IsEmpty || !changes.Retired.IsEmpty, Redrawn).As()
           from raised in IO.lift(() => Raise(Native.Available ? changes.Retired : changes.Imported + changes.Retired))
           select changes.Imported;

    private static IO<IO<Option<Guid>>> Planned(Guid id, DisplayModeDefinition mode, ModeTable source, FolderPath package, Option<string> present)
        => from piped in IO.lift(Fault.Unless(mode.Pipeline.IsNone || source.Rows.ContainsKey(ModeKey.PipelineId), RhinoReason.Missing, (mode.Name, Key: ModeKey.PipelineId)))
           let wanted = HashMap<ModeKey, ModeValue>((ModeKey.Order, new ModeValue.Whole(0)), (ModeKey.AddToMenu, new ModeValue.Flag(Value: true)))
               .AddOrUpdateRange(Conversions.Present(source.Rows.Find(ModeKey.Order).Bind(ModeValue.Number<int>).Exists(static order => order < 0),
                   (ModeKey.DerivedFrom, (ModeValue)new ModeValue.Id(mode.Base))).ToSeq())
               .AddOrUpdateRange(mode.Requested.AsIterable())
           from patch in IO.lift(ModePatch.Of(wanted, package))
           from touched in mode.Steps.IsEmpty ? IO.pure(ModeTable.Unconfigured) : ModeStore.Edited(mode.Base, source, mode.Steps).Map(edited => edited.Since(source))
           from live in present.Traverse(_ => Keys(id)).As()
           from recorded in Recorded(id)
           let written = touched.With(patch.Table)
           let apply = ModeStore.Apply(id, mode.Base, live, patch with { Table = source.With(written) })
               .Bind(after => Record(id, after, written).Map(_ => Some(id)))
           select live.Match(
               Some: held => patch.Matches(held, written)
                   ? Record(id, held, written).Map(static _ => Option<Guid>.None)
                   : recorded.Exists(held.Covers) ? apply : IO.pure(Option<Guid>.None),
               None: () => apply);

    private static IO<Seq<Guid>> Retired(Seq<(Guid Id, Option<Guid> Successor)> candidates)
        => from unedited in candidates.MapM(static mode =>
               from live in Keys(mode.Id)
               from recorded in Recorded(mode.Id)
               select Conversions.Present(recorded.Exists(live.Covers), (mode.Id, Successor: mode.Successor || live.Rows.Find(ModeKey.DerivedFrom).Bind(parseGuid))))
           let retired = unedited.Somes().Strict()
           from moves in IO.lift(retired.Traverse(static mode => Conversions.Required(mode.Successor).Map(target => (mode.Id, target))).As())
           from moved in Reassigned(toHashMap(moves))
           from deleted in retired.MapM(static mode =>
               from removed in ModeStore.Delete(mode.Id)
               from forgotten in SettingsNode.Options.Child("DisplayAttributesManager").Delete(mode.Id.ToString("D"))
               from stored in IO.lift(Stored(mode.Id))
               from unrecorded in stored.Write(None)
               select unit)
           select retired.Map(static mode => mode.Id).Strict();

    // --- [EDITS]

    public static IO<Unit> Edit(Seq<Guid> modes, Seq<Step<DisplayModeDescription>> steps, HashMap<ModeKey, ModeValue> keys = default)
        => (from patch in IO.lift(() => ModePatch.Of(keys))
            from patched in modes.Distinct().MapM(id =>
                from before in Keys(id)
                from recorded in Recorded(id)
                from after in ModeStore.Edit(id, before, steps, patch)
                from stored in Record(id, after, recorded.IfNone(ModeTable.Unconfigured).With(after.Since(before)).With(patch.Table))
                select Conversions.Present(after != before, id)).Ensuring(IO.lift(DisplayModeDescription.SaveDisplayModes))
            let changed = patched.Somes().Strict()
            from redrawn in when(!changed.IsEmpty, Redrawn).As()
            from raised in when(!Native.Available && !keys.IsEmpty, IO.lift(() => Raise(changed))).As()
            select unit).OnMainThread;

    public static IO<Unit> Restore(Guid mode)
        => from restored in ModeStore.Restore(mode)
           from saved in IO.lift(DisplayModeDescription.SaveDisplayModes).OnMainThread
           from redrawn in Redrawn
           select unit;

    public static IO<T> With<T>(Guid mode, Func<DisplayModeDescription, IO<T>> body)
        => use(Products.Of(() => DisplayModeDescription.GetDisplayMode(mode))).Bind(body).Bracket().OnMainThread;

    public static IO<T> Temporary<T>(DisplayModeDefinition mode, Func<Guid, IO<T>> body)
        => (from patch in IO.lift(() => ModePatch.Of(mode.Requested))
            from registered in mode.Pipeline.Traverse(static pipeline => pipeline.Register()).As()
            from added in Products.Acquired(ModeStore.Temporary(mode, patch), ModeStore.Delete)
            from used in body(added)
            select used).Bracket();

    public static Step<DisplayModeDescription> Faces(Option<Material> front, Option<Material> back)
        => Step.Write<DisplayModeDescription>(mode => Products.Each(Seq(
            front.Traverse(material => Copied(mode.DisplayAttributes.FrontMaterial, material)).As().Map(unit),
            back.Traverse(material => Copied(mode.DisplayAttributes.BackMaterial, material)).As().Map(unit))).Map(unit));

    // --- [FILES]

    public static IO<Guid> Import(FilePath file, RunMode mode = RunMode.Scripted)
        => from imported in IO.lift(() => Conversions.Present(DisplayModeDescription.ImportFromFile(file.To(), mode is RunMode.Interactive))
               .ToFin(Fault.Of(RhinoReason.Declined, file))).OnMainThread
           from raised in IO.lift(() => Raise([imported]))
           select imported;

    public static IO<Unit> Export(Guid mode, FilePath file) => With(mode, description => Products.Accepted(() => DisplayModeDescription.ExportToFile(description, file.To())));

    public static IO<ModeTable> Keys(Guid mode) => ModeStore.Keys(mode);

    // --- [RECORDS]

    private static Fin<Preference<Option<string>>> Stored(Guid id)
        => SettingsNode.Current.Map(node => Preference.Stored<string>(new PreferenceSource.Node(node.Child(nameof(DisplayModes)), Hidden: true), new Key.Named(id.ToString("D"))));

    private static IO<Option<ModeTable>> Recorded(Guid id)
        => IO.lift(Stored(id)).Bind(static stored => stored.Read).Bind(static text => IO.lift(text.Traverse(ModeTable.Read).As()));

    private static IO<Unit> Record(Guid id, ModeTable live, ModeTable owned)
        => IO.lift(Stored(id)).Bind(stored => stored.Write(Some(live.Restricted(owned).Owned.Serialized)));

    // --- [HOLDERS]

    private static IO<Unit> Reassigned(HashMap<Guid, Guid> moves)
        => moves.IsEmpty ? unitIO : IO.lift(static () => Conversions.Rows(RhinoDoc.OpenDocuments()))
            .Bind(documents => documents.MapM(doc => Reassigned(doc, moves))).Map(unit).OnMainThread;

    private static IO<Unit> Reassigned(RhinoDoc doc, HashMap<Guid, Guid> moves) {
        HashMap<Guid, Guid> moved = moves.Filter(static (source, target) => source != target);
        return moved.IsEmpty ? unitIO :
            (from overrides in Native.Available ? ModeStore.Overrides(doc, moved) : IO.pure(HashMap<Guid, Seq<(Guid Slot, Guid Target)>>())
             from viewports in Viewports.Edit(doc, new ViewportSet.Every(ViewTypeFilter.All, Details: true),
                 viewport => Shown(viewport).Bind(id => moved.Find(id)).Match(
                     Some: target => With(target, mode => IO.lift(() => { viewport.DisplayMode = mode; })),
                     None: static () => unitIO),
                 new Redraw.AllViews(Deferred: true))
             from named in NamedViews.Reassigned(doc, moved)
             from objects in when(!overrides.IsEmpty, ObjectEdits.Attributes(doc, new ObjectTarget.Ids(toSeq(overrides.Keys)),
                 found => overrides[found.Id].Map(static held => AttributeSteps.DisplayMode(Some(held.Target), Conversions.Present(held.Slot)))).Map(unit)).As()
             from animation in AnimationSequence.Reassigned(doc, moved)
             select unit).OnMainThread;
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

    private static Unit Raise(Seq<Guid> ids) => ids.Iter(static id => ignore(s_raised.Swap(_ => Some(id))));

    // --- [MATERIALS]

    private static readonly Seq<TextureType> s_slotted = [TextureType.Bitmap, TextureType.Emap, TextureType.Transparency];

    private static IO<Unit> Copied(DisplayAttributeMaterial slot, Material material)
        => (from textures in Products.Acquired(IO.lift(() => Conversions.Rows(material.GetTextures())))
            from supported in IO.lift(Products.Each(textures, static (texture, index) =>
                Fault.Unless(s_slotted.Exists(slotted => slotted == texture.TextureType), RhinoReason.Unsupported, texture.TextureType, index)))
            from unique in IO.lift(Conversions.Unique(textures, static texture => texture.TextureType))
            let source = toHashMap(unique.Map(static texture => (texture.TextureType, texture)))
            from colored in IO.lift(() =>
                (slot.Diffuse, slot.Emission, slot.Shine, slot.Transparency, slot.IndexOfRefraction, slot.Reflectivity, slot.DisableLighting) =
                (material.DiffuseColor, material.EmissionColor, material.Shine, material.Transparency, material.IndexOfRefraction, material.Reflectivity, material.DisableLighting))
            from textured in IO.lift(() => Products.Each(s_slotted, (type, index) => source.Find(type).Match(
                Some: texture => Fault.Unless(slot.SetTexture(texture, type), RhinoReason.Declined, type, index),
                None: () => {
                    using Texture? prior = slot.GetTexture(type);
                    return Fault.Unless(prior is null || slot.RemoveTexture(type), RhinoReason.Declined, type, index);
                })))
            select unit).Bracket();
}

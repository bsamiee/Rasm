using System.Runtime.Versioning;
using Rasm.Rhino.Document;
using Rasm.Rhino.Document.Files;
using Rasm.Rhino.Document.Tables;
using Rasm.Rhino.Objects;
using Rasm.Rhino.Persistence;
using Rasm.Rhino.Viewport;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.DocObjects.Tables;

namespace Rasm.Rhino.Display;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record DisplayModeRule(Func<RhinoObject, bool> Applies, Option<ViewportTarget> Viewport, Guid Mode);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class DisplayModeRules {

    // --- [SLOTS]

    [SupportedOSPlatform("macos27.0")]
    internal static unsafe IO<Option<Guid>> FindDisplayMaterial(RhinoDoc doc, Guid id, Guid viewport) =>
        Native.Find<Guid>((id, viewport), (_, material) =>
            NativeMethods.rasm_rhino_document_display_material_read(new RasmRhinoObject { document = doc.RuntimeSerialNumber, id = id }, viewport, material));

    [SupportedOSPlatform("macos27.0")]
    private static unsafe IO<Unit> RemoveDisplayMaterial(RhinoDoc doc, Guid id) =>
        Native.Call<Unit>((id, Guid.Empty), (_, _) =>
            NativeMethods.rasm_rhino_document_display_material_remove(new RasmRhinoObject { document = doc.RuntimeSerialNumber, id = id }, Guid.Empty));

    internal static IO<Unit> SetDisplayModeOverride(ObjectAttributes staged, Guid slot, Guid mode) =>
        DisplayModes.With(mode, description =>
            from allowed in IO.lift(() => Assignable(description))
            from written in IO.lift(() => { staged.SetDisplayModeOverride(description, slot); })
            select written);

    internal static Fin<Unit> Assignable(DisplayModeDescription mode) => Fault.Unless(mode.AllowObjectAssignment, RhinoReason.Unsupported, mode.EnglishName);

    // --- [MARKS]

    private static readonly DictionaryCodec<ImmutableDictionary<Guid, Guid>> Mark = ArchivableDictionaries.Json<ImmutableDictionary<Guid, Guid>>(nameof(DisplayModeRules), 1);

    private static IO<HashMap<Guid, Guid>> Marked(ObjectAttributes attributes) =>
        IO.lift(() => attributes.HasUserData).Bind(held => held
            ? (from copy in use(() => attributes.Duplicate())
               from mark in ArchivableDictionaries.Read(DictionaryOwner.Of(IO.pure(copy)), Mark)
               select mark.Match(Some: static stored => toHashMap(stored.Select(static pair => (pair.Key, pair.Value))), None: static () => HashMap<Guid, Guid>())).Bracket()
            : IO.pure(HashMap<Guid, Guid>()));

    // --- [RECONCILIATION]

    [SupportedOSPlatform("macos27.0")]
    public static IO<Seq<Guid>> Reconcile(RhinoDoc doc, Seq<DisplayModeRule> rules, Seq<RhinoObject> objects, RedrawPolicy redraw) =>
        Commits.WithinRedraw(doc, redraw,
            from slots in Products.Each(rules.Map(rule => rule.Viewport
                .Match(Some: target => Viewports.With(doc, target, static row => IO.pure(row.Viewport.Id)), None: static () => IO.pure(Guid.Empty))
                .Map(slot => (Slot: slot, Rule: rule))))
            from planned in Products.Each(objects.Map(found => Planned(doc, found, slots)))
            from written in Products.Each(planned.Somes().Map(row =>
                from removed in when(row.Writes.Exists(static write => write.Slot == Guid.Empty && write.Mode.IsNone), RemoveDisplayMaterial(doc, row.Id)).As()
                from found in new ObjectTarget.Ids(Seq(row.Id)).Objects(doc)
                from modified in AttributeEdits.Modify(doc, found, _ => [Rows.Write<ObjectAttributes>(staged => Written(staged, row.Writes, row.Mark)).Write], quiet: true)
                select modified))
            select written.Flatten());

    [SupportedOSPlatform("macos27.0")]
    private static IO<Option<(Guid Id, Seq<(Guid Slot, Option<Guid> Mode)> Writes, HashMap<Guid, Guid> Mark)>> Planned(
        RhinoDoc doc, RhinoObject found, Seq<(Guid Slot, DisplayModeRule Rule)> slots) =>
        from marked in Marked(found.Attributes)
        from desired in IO.lift(() => slots.Fold(HashMap<Guid, Guid>(), (held, row) => held.ContainsKey(row.Slot) || !row.Rule.Applies(found) ? held : held.Add(row.Slot, row.Rule.Mode)))
        from current in toSeq(toHashSet(desired.Keys.Concat(marked.Keys))).TraverseM(slot => FindDisplayMaterial(doc, found.Id, slot).Map(held => (Slot: slot, Current: held))).As()
        let ruled = Ruled(desired, marked, current)
        select Conversions.Present(!ruled.Writes.IsEmpty || ruled.Mark != marked, (found.Id, ruled.Writes, ruled.Mark));

    private static (Seq<(Guid Slot, Option<Guid> Mode)> Writes, HashMap<Guid, Guid> Mark) Ruled(
        HashMap<Guid, Guid> desired, HashMap<Guid, Guid> marked, Seq<(Guid Slot, Option<Guid> Current)> current) =>
        current.Fold(
            (Writes: Seq<(Guid Slot, Option<Guid> Mode)>(), Mark: HashMap<Guid, Guid>()),
            (state, row) => desired.Find(row.Slot) switch {
                var wanted when row.Current.IsNone || row.Current == marked.Find(row.Slot) => (
                    row.Current == wanted ? state.Writes : state.Writes.Add((row.Slot, wanted)),
                    wanted.Match(Some: mode => state.Mark.Add(row.Slot, mode), None: () => state.Mark)),
                _ => state,
            });

    private static IO<Unit> Written(ObjectAttributes staged, Seq<(Guid Slot, Option<Guid> Mode)> writes, HashMap<Guid, Guid> mark) =>
        from overridden in Products.Each(writes.Map(write => write.Mode.Match(
            Some: mode => SetDisplayModeOverride(staged, write.Slot, mode),
            None: () => when(write.Slot != Guid.Empty, IO.lift(() => staged.RemoveDisplayModeOverride(write.Slot))).As())))
        let owner = DictionaryOwner.Of(IO.pure(staged))
        from marked in mark.IsEmpty
            ? ArchivableDictionaries.Remove(owner, Mark)
            : ArchivableDictionaries.Write(owner, Mark, mark.AsIterable().ToImmutableDictionary(static pair => pair.Key, static pair => pair.Value))
        select unit;

    // --- [REGISTRATION]

    [SupportedOSPlatform("macos27.0")]
    public static IO<Unit> Declared(Seq<DisplayModeRule> rules) =>
        from assignable in Products.Each(rules.Map(static rule => rule.Mode).Distinct().Map(static mode => DisplayModes.With(mode, static description => IO.lift(() => Assignable(description)))))
        from post in Mailboxes.Idle<(uint Document, Option<Guid> Object), Unit>(pending => Drained(rules, pending))
        from attached in Touched.Attach(key => post(key, unit))
        select unit;

    private static HostEvent<(uint Document, Option<Guid> Object)> Touched =>
        Subscriptions.Merged(
            Touches(Subscriptions.Watched<RhinoObjectEventArgs>(static (watcher, h) => {
                watcher.AddRhinoObject += h;
                watcher.UndeleteRhinoObject += h;
            }).Documents(static args => args.TheObject?.Document),
                static args => Optional(args.TheObject).Map(static found => Some(found.Id))),
            Touches(Subscriptions.On<RhinoModifyObjectAttributesEventArgs>(static h => RhinoDoc.ModifyObjectAttributes += h, static h => RhinoDoc.ModifyObjectAttributes -= h)
                    .Documents(static args => args.DocumentSerialNumber),
                static args => Optional(args.RhinoObject).Map(static found => Some(found.Id))),
            Touches(Subscriptions.On<LayerTableEventArgs>(static h => RhinoDoc.LayerTableEvent += h, static h => RhinoDoc.LayerTableEvent -= h).Documents(static args => args.Document),
                static _ => Some(Option<Guid>.None)),
            Documents.Arrived.Choose(static serial => Some((serial, Option<Guid>.None))));

    private static HostEvent<(uint Document, Option<Guid> Object)> Touches<TArgs>(DocumentEvent<TArgs> row, Func<TArgs, Option<Option<Guid>>> touched) =>
        row.Choose(args => from serial in row.Serial(args) from found in touched(args) select (serial, found));

    [SupportedOSPlatform("macos27.0")]
    private static IO<Unit> Drained(Seq<DisplayModeRule> rules, HashMap<(uint Document, Option<Guid> Object), Unit> pending) =>
        Products.Each(toSeq(pending.Keys).Map(static key => key.Document).Distinct()
            .Choose(static serial => Optional(RhinoDoc.FromRuntimeSerialNumber(serial)))
            .Map(doc => IO.lift(() => Candidates(doc, toSeq(pending.Keys).Filter(key => key.Document == doc.RuntimeSerialNumber).Map(static key => key.Object)))
                .Bind(objects => Reconcile(doc, rules, objects, new RedrawPolicy.AllViews(Deferred: true)))))
            .Map(unit);

    private static Seq<RhinoObject> Candidates(RhinoDoc doc, Seq<Option<Guid>> touched) =>
        (touched.Exists(static held => held.IsNone)
            ? Conversions.Rows(doc.Objects.GetObjectList(new ObjectEnumeratorSettings { HiddenObjects = true }))
            : touched.Somes().Choose(id => Optional(doc.Objects.FindId(id))))
        .Filter(static found => !found.IsDeleted && !found.IsReference && !found.IsInstanceDefinitionGeometry)
        .Strict();
}

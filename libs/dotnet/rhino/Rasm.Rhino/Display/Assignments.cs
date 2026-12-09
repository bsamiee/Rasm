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
using Rhino.Runtime.InteropWrappers;

namespace Rasm.Rhino.Display;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record DisplayModeRule(Func<RhinoObject, bool> Applies, Option<ViewportTarget> Viewport, Guid Mode);

internal sealed record RuledObject(Guid Id, HashMap<Guid, Option<Guid>> Writes, HashMap<Guid, Guid> Mark);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class DisplayModeRules {

    // --- [OVERRIDES]

    [SupportedOSPlatform("macos27.0")]
    internal static unsafe IO<HashMap<Guid, Guid>> DisplayMaterialRefs(RhinoDoc doc, Guid id) =>
        (from viewports in use(static () => new SimpleArrayGuid())
         from materials in use(static () => new SimpleArrayGuid())
         from read in Native.Call<Unit>(id, (_, _) => NativeMethods.rasm_rhino_document_display_material_refs_read(
             new rasm_rhino_object { document = doc.RuntimeSerialNumber, id = id }, (void*)viewports.NonConstPointer(), (void*)materials.NonConstPointer()))
         select toHashMap(viewports.ToArray().Zip(materials.ToArray()))).Bracket();

    [SupportedOSPlatform("macos27.0")]
    private static IO<Unit> RemoveDisplayMaterialRef(RhinoDoc doc, Guid id) =>
        Native.Call<Unit>(id, (_, _) => NativeMethods.rasm_rhino_document_display_material_ref_remove(new rasm_rhino_object { document = doc.RuntimeSerialNumber, id = id }));

    internal static IO<Unit> SetDisplayModeOverride(ObjectAttributes staged, Guid slot, Guid mode) =>
        DisplayModes.With(mode, description =>
            from allowed in IO.lift(() => Assignable(description))
            from written in IO.lift(() => { staged.SetDisplayModeOverride(description, slot); })
            select written);

    private static Fin<Unit> Assignable(DisplayModeDescription mode) => Fault.Unless(mode.AllowObjectAssignment, RhinoReason.Unsupported, mode.EnglishName);

    // --- [MARKS]

    private static readonly DictionaryCodec<HashMap<Guid, Guid>> s_mark = ArchivableDictionaries.Json<HashMap<Guid, Guid>>(nameof(DisplayModeRules), 1);

    private static IO<HashMap<Guid, Guid>> Marked(ObjectAttributes attributes) =>
        IO.lift(() => attributes.HasUserData).Bind(held => held
            ? (from copy in use(() => attributes.Duplicate())
               from mark in ArchivableDictionaries.Read(DictionaryOwner.Of(IO.pure(copy)), s_mark)
               select mark.IfNone(HashMap<Guid, Guid>())).Bracket()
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
                from removed in when(row.Writes.Find(Guid.Empty).Exists(static mode => mode.IsNone), RemoveDisplayMaterialRef(doc, row.Id)).As()
                from found in new ObjectTarget.Ids(Seq(row.Id)).Objects(doc)
                from modified in AttributeEdits.Modify(doc, found, _ => [Rows.Write<ObjectAttributes>(staged => Written(staged, row)).Write], quiet: true)
                select modified))
            select written.Flatten());

    [SupportedOSPlatform("macos27.0")]
    private static IO<Option<RuledObject>> Planned(RhinoDoc doc, RhinoObject found, Seq<(Guid Slot, DisplayModeRule Rule)> slots) =>
        from marked in Marked(found.Attributes)
        from current in DisplayMaterialRefs(doc, found.Id)
        from desired in IO.lift(() => toHashMap(slots.Filter(row => row.Rule.Applies(found)).Map(static row => (row.Slot, row.Rule.Mode))))
        let ruled = toHashSet(desired.Keys.Concat(marked.Keys).Filter(slot => current.Find(slot).ForAll(mode => marked.Find(slot) == Some(mode))))
        let planned = new RuledObject(
            found.Id,
            toHashMap(toSeq(ruled).Filter(slot => current.Find(slot) != desired.Find(slot)).Map(slot => (slot, desired.Find(slot)))),
            desired.Filter((slot, _) => ruled.Contains(slot)))
        select Conversions.Present(!planned.Writes.IsEmpty || planned.Mark != marked, planned);

    private static IO<Unit> Written(ObjectAttributes staged, RuledObject row) =>
        from overridden in Products.Each(toSeq<(Guid Slot, Option<Guid> Mode)>(row.Writes).Map(write => write.Mode.Match(
            Some: mode => SetDisplayModeOverride(staged, write.Slot, mode),
            None: () => when(write.Slot != Guid.Empty, IO.lift(() => staged.RemoveDisplayModeOverride(write.Slot))).As())))
        let owner = DictionaryOwner.Of(IO.pure(staged))
        from marked in row.Mark.IsEmpty ? ArchivableDictionaries.Remove(owner, s_mark) : ArchivableDictionaries.Write(owner, s_mark, row.Mark)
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
            }).Documents(static args => args.TheObject?.Document), static args => Optional(args.TheObject)),
            Touches(Subscriptions.On<RhinoModifyObjectAttributesEventArgs>(static h => RhinoDoc.ModifyObjectAttributes += h, static h => RhinoDoc.ModifyObjectAttributes -= h)
                .Documents(static args => args.DocumentSerialNumber), static args => Optional(args.RhinoObject)),
            Touches(Subscriptions.On<LayerTableEventArgs>(static h => RhinoDoc.LayerTableEvent += h, static h => RhinoDoc.LayerTableEvent -= h)
                .Documents(static args => args.Document), static _ => Option<RhinoObject>.None),
            Documents.Arrived.Choose(static serial => Some((serial, Option<Guid>.None))));

    private static HostEvent<(uint Document, Option<Guid> Object)> Touches<TArgs>(DocumentEvent<TArgs> row, Func<TArgs, Option<RhinoObject>> touched) =>
        row.Choose(args => row.Serial(args).Map(serial => (serial, touched(args).Map(static found => found.Id))));

    [SupportedOSPlatform("macos27.0")]
    private static IO<Unit> Drained(Seq<DisplayModeRule> rules, HashMap<(uint Document, Option<Guid> Object), Unit> pending) =>
        Products.Each(toSeq(toSeq(pending.Keys).GroupBy(static key => key.Document, static key => key.Object))
            .Choose(static touched => Optional(RhinoDoc.FromRuntimeSerialNumber(touched.Key)).Map(doc => (Document: doc, Objects: toSeq(touched))))
            .Map(row => IO.lift(() => Candidates(row.Document, row.Objects)).Bind(objects => Reconcile(row.Document, rules, objects, new RedrawPolicy.AllViews(Deferred: true)))))
            .Map(unit);

    private static Seq<RhinoObject> Candidates(RhinoDoc doc, Seq<Option<Guid>> touched) =>
        (touched.Exists(static held => held.IsNone)
            ? Conversions.Rows(doc.Objects.GetObjectList(new ObjectEnumeratorSettings { HiddenObjects = true }))
            : touched.Somes().Choose(id => Optional(doc.Objects.FindId(id))))
        .Filter(static found => !found.IsDeleted && !found.IsReference && !found.IsInstanceDefinitionGeometry)
        .Strict();
}

using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Rasm.RhinoCommon.Document;
using Rasm.RhinoCommon.Document.Files;
using Rasm.RhinoCommon.Document.Tables;
using Rasm.RhinoCommon.Objects;
using Rasm.RhinoCommon.Persistence;
using Rasm.RhinoCommon.Viewport;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.DocObjects.Tables;

namespace Rasm.RhinoCommon.Display;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record RuledObject(Guid Id, HashMap<Guid, Option<Guid>> Writes, HashMap<Guid, Guid> Mark);

public sealed record DisplayModeRule(Func<RhinoObject, bool> Applies, Option<ViewportTarget> Viewport, Guid Mode) {

    // --- [OVERRIDES]

    [SupportedOSPlatform("macos")]
    internal static IO<HashMap<Guid, HashMap<Guid, Guid>>> DisplayMaterialRefs(RhinoDoc doc, Seq<Guid> ids)
        => IO.lift(() => DocumentRows.Read<HashMap<Guid, HashMap<Guid, Guid>>>(ids, context => ReadOverrides(doc, ids, context))).OnUiThread();

    [SupportedOSPlatform("macos")]
    private static unsafe rasm_rhino_status ReadOverrides(RhinoDoc doc, Seq<Guid> ids, nint context) {
        fixed (Guid* held = ids.AsSpan())
            return NativeMethods.rasm_rhino_document_overrides_read(doc.RuntimeSerialNumber, held, (nuint)ids.Count, (void*)context, &ReceiveOverrides);
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static unsafe void ReceiveOverrides(void* context, rasm_rhino_override* rows, nuint count)
        => DocumentRows.Receive(context, () => toSeq(new ReadOnlySpan<rasm_rhino_override>(rows, checked((int)count)).ToArray())
            .Fold(HashMap<Guid, HashMap<Guid, Guid>>(), static (held, row) =>
                held.AddOrUpdate(row.object_id, held.Find(row.object_id).IfNone(HashMap<Guid, Guid>()).AddOrUpdate(row.viewport, row.material))));

    internal static IO<Unit> SetDisplayModeOverride(ObjectAttributes staged, Guid slot, Guid mode)
        => DisplayModes.With(mode, description =>
            IO.lift(() => Assignable(description)) >> (OperatingSystem.IsMacOSVersionAtLeast(27)
                ? AttributeEdits.WriteOverride(staged, slot, Some(mode))
                : Products.Accepted(() => {
                    _ = staged.SetDisplayModeOverride(description, slot);
                    return staged.GetDisplayModeOverride(slot) == mode;
                })));

    private static Fin<Unit> Assignable(DisplayModeDescription mode) => Fault.Unless(mode.AllowObjectAssignment, RhinoReason.Unsupported, mode.EnglishName);

    // --- [MARKS]

    private static readonly DictionaryCodec<HashMap<Guid, Guid>> s_mark = ArchivableDictionaries.Json<HashMap<Guid, Guid>>(nameof(DisplayModeRule), 1);

    private static readonly Lazy<Type> s_dictionary = new(static () => {
        using ObjectAttributes fresh = new();
        return fresh.UserDictionary.ParentUserData.GetType();
    });

    private static IO<HashMap<Guid, Guid>> Marked(ObjectAttributes attributes)
        => IO.lift(() => attributes.HasUserData && attributes.UserData.Find(s_dictionary.Value) is not null).Bind(held => held
            ? ArchivableDictionaries.Read(DictionaryOwner.Of(IO.pure(attributes)), s_mark).Map(static mark => mark.IfNone(HashMap<Guid, Guid>()))
            : IO.pure(HashMap<Guid, Guid>()));

    // --- [RECONCILIATION]

    [SupportedOSPlatform("macos")]
    public static IO<Seq<Guid>> Reconcile(RhinoDoc doc, Seq<DisplayModeRule> rules, Seq<RhinoObject> objects, RedrawPolicy redraw)
        => (from assignable in Assigned(rules)
            from slots in Products.Each(rules.Map(rule => rule.Viewport
             .Match(Some: target => Viewports.With(doc, target, static row => IO.pure(row.Viewport.Id)), None: static () => IO.pure(Guid.Empty))
             .Map(slot => (Slot: slot, Rule: rule))))
            from current in DisplayMaterialRefs(doc, objects.Map(static found => found.Id))
            from planned in Products.Each(objects.Map(found => Planned(found, slots, current.Find(found.Id).IfNone(HashMap<Guid, Guid>()))))
            let writes = toHashMap(planned.Somes().Map(static row => (row.Id, row)))
            let apply = AttributeEdits.Modify(doc, objects, found =>
                writes.Find(found.Id).Map(static row => Rows.Write<ObjectAttributes>(staged => Written(staged, row)).Write).ToSeq(), quiet: true)
            from written in writes.IsEmpty ? IO.pure(Seq<Guid>())
                : doc.UndoRecordingIsActive ? Commits.WithinRedraw(doc, redraw, apply)
                : Commits.Commit(doc, "Apply display mode rules", redraw, apply).Map(static result => result.Value)
            select written).OnUiThread();

    private static IO<Option<RuledObject>> Planned(RhinoObject found, Seq<(Guid Slot, DisplayModeRule Rule)> slots, HashMap<Guid, Guid> current)
        => from marked in Marked(found.Attributes)
           from desired in IO.lift(() => toHashMap(slots.Filter(row => row.Rule.Applies(found)).Map(static row => (row.Slot, row.Rule.Mode))))
           let ruled = toHashSet(desired.Keys.Concat(marked.Keys).Filter(slot => current.Find(slot).ForAll(mode => marked.Find(slot) == Some(mode))))
           let planned = new RuledObject(
               found.Id,
               toHashMap(toSeq(ruled).Filter(slot => current.Find(slot) != desired.Find(slot)).Map(slot => (slot, desired.Find(slot)))),
               desired.Filter((slot, _) => ruled.Contains(slot)))
           select Conversions.Present(!planned.Writes.IsEmpty || planned.Mark != marked, planned);

    [SupportedOSPlatform("macos")]
    private static IO<Unit> Written(ObjectAttributes staged, RuledObject row)
        => from overridden in Products.Each(toSeq<(Guid Slot, Option<Guid> Mode)>(row.Writes).Map(write => AttributeEdits.WriteOverride(staged, write.Slot, write.Mode)))
           let owner = DictionaryOwner.Of(IO.pure(staged))
           from marked in row.Mark.IsEmpty ? ArchivableDictionaries.Remove(owner, s_mark) : ArchivableDictionaries.Write(owner, s_mark, row.Mark)
           select unit;

    // --- [REGISTRATION]

    [SupportedOSPlatform("macos")]
    public static IO<Unit> Declared(Seq<DisplayModeRule> rules)
        => from assignable in Assigned(rules)
           from attached in Touched.Coalesced(static key => key, static _ => unit).Attach(pending => Drained(rules, pending))
           select unit;

    private static IO<Unit> Assigned(Seq<DisplayModeRule> rules)
        => Products.Each(rules.Map(static rule => rule.Mode).Distinct().Map(static mode => DisplayModes.With(mode, static description => IO.lift(() => Assignable(description))))).Map(unit);

    private static HostEvent<(uint Document, Option<Guid> Object)> Touched
        => Subscriptions.Merged(
            Touches(Subscriptions.Watched<RhinoObjectEventArgs>(static (watcher, h) => {
                watcher.AddRhinoObject += h;
                watcher.UndeleteRhinoObject += h;
            }).Documents(static args => args.TheObject?.Document), static args => Optional(args.TheObject)),
            Touches(Subscriptions.Inline<RhinoModifyObjectAttributesEventArgs>(static h => RhinoDoc.ModifyObjectAttributes += h, static h => RhinoDoc.ModifyObjectAttributes -= h)
                .Documents(static args => args.Document is { UndoActive: false, RedoActive: false } doc ? doc : null), static args => Optional(args.RhinoObject)),
            Touches(Subscriptions.On<LayerTableEventArgs>(static h => RhinoDoc.LayerTableEvent += h, static h => RhinoDoc.LayerTableEvent -= h)
                .Documents(static args => args.Document), static _ => Option<RhinoObject>.None),
            Documents.Arrived.Choose(static serial => Some((serial, Option<Guid>.None))));

    private static HostEvent<(uint Document, Option<Guid> Object)> Touches<TArgs>(DocumentEvent<TArgs> row, Func<TArgs, Option<RhinoObject>> touched)
        => row.Choose(args => row.Serial(args).Map(serial => (serial, touched(args).Map(static found => found.Id))));

    [SupportedOSPlatform("macos")]
    private static IO<Unit> Drained(Seq<DisplayModeRule> rules, HashMap<(uint Document, Option<Guid> Object), Unit> pending)
        => Products.Each(toSeq(toSeq(pending.Keys).GroupBy(static key => key.Document, static key => key.Object))
            .Choose(static touched => Optional(RhinoDoc.FromRuntimeSerialNumber(touched.Key)).Map(doc => (Document: doc, Objects: toSeq(touched))))
            .Map(row => IO.lift(() => Candidates(row.Document, row.Objects)).Bind(objects => Reconcile(row.Document, rules, objects, new RedrawPolicy.AllViews(Deferred: true)))))
            .Map(unit);

    private static Seq<RhinoObject> Candidates(RhinoDoc doc, Seq<Option<Guid>> touched)
        => (touched.Exists(static held => held.IsNone)
            ? Conversions.Rows(doc.Objects.GetObjectList(new ObjectEnumeratorSettings { HiddenObjects = true }))
            : touched.Somes().Choose(id => Optional(doc.Objects.FindId(id))))
        .Filter(static found => !found.IsDeleted && !found.IsReference && !found.IsInstanceDefinitionGeometry)
        .Strict();
}

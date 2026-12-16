using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Viewport;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Display.Modes;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ModeRule(Func<RhinoObject, bool> Applies, Option<ViewportTarget> Viewport, Guid Mode) {

    // --- [OVERRIDES]

    private static readonly DictionaryCodec<HashMap<Guid, Guid>> s_mark = DictionaryCodec.Json<HashMap<Guid, Guid>>(nameof(ModeRule), 1);

    internal static unsafe IO<HashMap<Guid, HashMap<Guid, Guid>>> Overrides(RhinoDoc doc, Seq<Guid> objects)
        => IO.lift(() => Native.Rows<rasm_rhino_override, rasm_rhino_override>((Document: doc.RuntimeSerialNumber, Objects: objects.Count), static row => row, rows => {
            fixed (Guid* ids = objects.AsSpan())
                return DocumentNative.rasm_rhino_overrides_read(doc.RuntimeSerialNumber, ids, (nuint)objects.Count, *rows);
        }, doc))
            .Map(static rows => toHashMap(rows
                .GroupBy(static row => row.object_id)
                .Select(static held => (held.Key, toHashMap(held.Select(static row => (row.viewport, row.material)))))))
            .OnMainThread;

    // --- [RECONCILIATION]

    public static IO<Seq<Guid>> Reconcile(RhinoDoc doc, Seq<ModeRule> rules, Seq<RhinoObject> objects, Redraw redraw)
        => (from assignable in Assigned(rules)
            from slots in rules.MapM(rule => rule.Viewport
                .Match(Some: target => Viewports.With(doc, target, static row => IO.pure(row.Viewport.Id)), None: static () => IO.pure(Guid.Empty))
                .Map(slot => (Slot: slot, Rule: rule)))
            from current in Overrides(doc, objects.Map(static found => found.Id))
            from planned in objects.MapM(found => Planned(found, slots, current.Find(found.Id).IfNone(HashMap<Guid, Guid>())))
            let writes = toHashMap(planned.Somes().Map(static row => (row.Id, row)))
            from written in writes.IsEmpty
                ? IO.pure(Seq<Guid>())
                : Commits.Commit(doc, "Apply display mode rules", ObjectEdits.Attributes(doc, new ObjectTarget.Ids(toSeq(writes.Keys)), found => writes.Find(found.Id).Map(Steps).IfNone([])), Some(redraw))
                    .Map(static committed => committed.Value)
            select written).OnMainThread;

    private static IO<Option<(Guid Id, HashMap<Guid, Option<Guid>> Writes, HashMap<Guid, Guid> Mark)>> Planned(RhinoObject found, Seq<(Guid Slot, ModeRule Rule)> slots, HashMap<Guid, Guid> current)
        => from marked in DictionaryOwner.Of(IO.pure(found.Attributes)).Load(s_mark).Map(static mark => mark.IfNone(HashMap<Guid, Guid>()))
           from desired in IO.lift(() => toHashMap(slots.Filter(row => row.Rule.Applies(found)).Map(static row => (row.Slot, row.Rule.Mode))))
           let ruled = toHashSet(desired.Keys.Concat(marked.Keys).Filter(slot => current.Find(slot).ForAll(mode => marked.Find(slot) == Some(mode))))
           let planned = (
               found.Id,
               Writes: toHashMap(toSeq(ruled).Filter(slot => current.Find(slot) != desired.Find(slot)).Map(slot => (slot, desired.Find(slot)))),
               Mark: desired.Filter((slot, _) => ruled.Contains(slot)))
           select Conversions.Present(!planned.Writes.IsEmpty || planned.Mark != marked, planned);

    private static Seq<Step<ObjectAttributes>> Steps((Guid Id, HashMap<Guid, Option<Guid>> Writes, HashMap<Guid, Guid> Mark) row)
        => toSeq<(Guid Slot, Option<Guid> Mode)>(row.Writes)
            .Map(static write => AttributeSteps.DisplayMode(write.Mode, Conversions.Present(write.Slot)))
            .Add(Step.Write<ObjectAttributes>(staged => Marked(DictionaryOwner.Of(IO.pure(staged)), row.Mark)));

    private static IO<Unit> Marked(DictionaryOwner owner, HashMap<Guid, Guid> mark) => mark.IsEmpty ? owner.Remove(s_mark) : owner.Save(s_mark, mark);

    // --- [REGISTRATION]

    public static IO<Unit> Declared(Seq<ModeRule> rules)
        => (from assignable in Assigned(rules)
            from touched in Touched.PerTurn.Within(pending => Drained(rules, pending))
            from arrived in DocumentEvents.Each(doc => Drained(rules, [(doc.RuntimeSerialNumber, Option<Guid>.None)]))
            select unit).Scoped();

    private static IO<Unit> Assigned(Seq<ModeRule> rules)
        => rules.Map(static rule => rule.Mode).Distinct()
            .MapM(static mode => DisplayModes.With(mode, static description =>
                IO.lift(Fault.Unless(description.AllowObjectAssignment, RhinoReason.Unsupported, description.EnglishName))))
            .Map(static _ => unit);

    private static HostEvent<(uint Document, Option<Guid> Object)> Touched
        => (DocumentEvents.ObjectAdded + DocumentEvents.ObjectUndeleted)
                .Choose(static args => Conversions.Serial(args.TheObject?.Document).Map(serial => (Document: serial, Object: Optional(args.TheObject).Map(static found => found.Id))))
            + DocumentEvents.AttributesChanged
                .Choose(static args => args.Document is { UndoActive: false, RedoActive: false } doc ? Some((Document: doc.RuntimeSerialNumber, Object: Some(args.RhinoObject.Id))) : None)
            + DocumentEvents.LayersChanged
                .Choose(static args => Conversions.Serial(args.Document).Map(static serial => (Document: serial, Object: Option<Guid>.None)));

    private static IO<Unit> Drained(Seq<ModeRule> rules, Seq<(uint Document, Option<Guid> Object)> pending)
        => toSeq(pending.GroupBy(static key => key.Document, static key => key.Object))
            .Choose(static touched => Optional(RhinoDoc.FromRuntimeSerialNumber(touched.Key)).Map(doc => (Document: doc, Objects: toSeq(touched))))
            .MapM(row => IO.lift(() => Candidates(row.Document, row.Objects)).Bind(objects => Reconcile(row.Document, rules, objects, new Redraw.AllViews(Deferred: true))))
            .Map(static _ => unit);

    private static Seq<RhinoObject> Candidates(RhinoDoc doc, Seq<Option<Guid>> touched)
        => (touched.Exists(static held => held.IsNone)
                ? Conversions.Rows(doc.Objects.GetObjectList(new ObjectEnumeratorSettings { HiddenObjects = true }))
                : touched.Somes().Choose(id => Optional(doc.Objects.FindId(id))))
            .Filter(static found => !found.IsDeleted && !found.IsReference && !found.IsInstanceDefinitionGeometry)
            .Strict();
}

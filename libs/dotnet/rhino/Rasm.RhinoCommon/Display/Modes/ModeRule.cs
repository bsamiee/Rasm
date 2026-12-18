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
        => IO.lift(() => Native.Rows<rhino_override, rhino_override>((Document: doc.RuntimeSerialNumber, Objects: objects.Count), static row => row, rows => {
            fixed (Guid* ids = objects.AsSpan())
                return DocumentNative.rhino_overrides_read(doc.RuntimeSerialNumber, ids, (nuint)objects.Count, *rows);
        }, doc))
            .Map(static rows => toHashMap(rows
                .GroupBy(static row => row.object_id)
                .Select(static held => (held.Key, toHashMap(held.Select(static row => (row.viewport, row.material)))))))
            .OnMainThread;

    // --- [RECONCILIATION]

    public static IO<Seq<Guid>> Reconcile(RhinoDoc doc, Seq<ModeRule> rules, Seq<RhinoObject> objects, Redraw redraw)
        => (from assignable in Assigned(rules)
            from targets in rules.Choose(static rule => rule.Viewport).Distinct().MapM(target =>
                Viewports.With(doc, target, row => IO.pure((target, row.Viewport.Id))))
            let resolved = toHashMap(targets)
            let slots = rules.Map(rule => (Slot: rule.Viewport.Map(target => resolved[target]).IfNone(Guid.Empty), Rule: rule)).Strict()
            let unique = toSeq(objects.DistinctBy(static found => found.Id)).Strict()
            from sources in IO.lift(Calls.Each(unique, (found, index) =>
                Fault.Unless(found.Document?.RuntimeSerialNumber == doc.RuntimeSerialNumber, RhinoReason.Mismatched, found.Id, index).Map(_ => found.Id)))
            from current in Overrides(doc, sources)
            from planned in unique.MapM(found => DictionaryOwner.Of(IO.pure(found.Attributes)).Load(s_mark).Map(mark => (
                found.Id,
                Steps: Edits(current.Find(found.Id).IfNone(HashMap<Guid, Guid>()), mark.IfNone(HashMap<Guid, Guid>()),
                    toHashMap(slots.Filter(row => row.Rule.Applies(found)).Map(static row => (row.Slot, row.Rule.Mode)))))))
            let writes = toHashMap(planned.Filter(static row => !row.Steps.IsEmpty))
            from written in writes.IsEmpty
                ? IO.pure(Seq<Guid>())
                : Commits.Commit(doc, "Apply display mode rules",
                    ObjectEdits.Attributes(doc, new ObjectTarget.Ids(toSeq(writes.Keys)), found => writes[found.Id]), Some(redraw))
                    .Map(static committed => committed.Value)
            select written).OnMainThread;

    private static Seq<Step<ObjectAttributes>> Edits(HashMap<Guid, Guid> current, HashMap<Guid, Guid> marked, HashMap<Guid, Guid> desired) {
        Seq<Guid> ruled = toSeq(desired.Keys.Concat(marked.Keys).Distinct())
            .Filter(slot => current.Find(slot).ForAll(mode => marked.Find(slot) == Some(mode))).Strict();
        HashMap<Guid, Guid> next = toHashMap(ruled.Choose(slot => desired.Find(slot).Map(mode => (slot, mode))));
        Seq<Step<ObjectAttributes>> writes = ruled.Filter(slot => current.Find(slot) != next.Find(slot))
            .Map(slot => AttributeSteps.DisplayMode(next.Find(slot), Conversions.Present(slot))).Strict();
        return next == marked ? writes : writes.Add(Step.Write<ObjectAttributes>(staged => {
            DictionaryOwner owner = DictionaryOwner.Of(IO.pure(staged));
            return next.IsEmpty ? owner.Remove(s_mark) : owner.Save(s_mark, next);
        }));
    }

    // --- [REGISTRATION]

    public static IO<Unit> Declared(Seq<ModeRule> rules)
        => (from assignable in Assigned(rules)
            from touched in Touched.PerTurn().Within(pending => Drained(rules, pending))
            from arrived in DocumentEvents.Each(doc => Drained(rules, [(doc.RuntimeSerialNumber, Option<Guid>.None)]))
            select unit).Scoped();

    private static IO<Unit> Assigned(Seq<ModeRule> rules)
        => rules.Map(static rule => rule.Mode).Distinct()
            .MapM(static mode => DisplayModes.With(mode, static description =>
                IO.lift(Fault.Unless(description.AllowObjectAssignment, RhinoReason.Unsupported, description.EnglishName))))
            .Map(static _ => unit);

    private static HostEvent<(uint Document, Option<Guid> Object)> Touched
        => (DocumentEvents.ObjectAdded + DocumentEvents.ObjectUndeleted)
                .Choose(static args => Optional(args.TheObject).Bind(found => Conversions.Serial(found.Document)
                    .Map(serial => (Document: serial, Object: Some(found.Id)))))
            + DocumentEvents.AttributesChanged
                .Choose(static args => Optional(args.Document)
                    .Filter(static doc => doc is { UndoActive: false, RedoActive: false })
                    .Map(doc => (Document: doc.RuntimeSerialNumber, Object: Some(args.RhinoObject.Id))))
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
                : touched.Somes().Distinct().Choose(id => Optional(doc.Objects.FindId(id))))
            .Filter(static found => !found.IsDeleted && !found.IsReference && !found.IsInstanceDefinitionGeometry)
            .Strict();
}

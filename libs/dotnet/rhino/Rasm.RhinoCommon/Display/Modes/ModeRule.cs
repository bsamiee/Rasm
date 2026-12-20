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

    private static unsafe IO<HashMap<Guid, HashMap<Guid, Guid>>> Overrides(RhinoDoc doc, Seq<Guid> objects)
        => IO.lift(() => Native.Rows<rhino_override, rhino_override>((Document: doc.RuntimeSerialNumber, Objects: objects.Count), static row => row, rows => {
            fixed (Guid* ids = objects.AsSpan())
                return DocumentNative.rhino_overrides_read(doc.RuntimeSerialNumber, ids, (nuint)objects.Count, *rows);
        }, doc))
            .Map(static rows => toHashMap(rows
                .GroupBy(static row => row.object_id)
                .Select(static held => (held.Key, toHashMap(held.Select(static row => (row.viewport, row.material)))))))
            .OnMainThread;

    internal static IO<Unit> Reassigned(RhinoDoc doc, HashMap<Guid, Guid> moves)
        => from candidates in IO.lift(() => Conversions.Rows(doc.Objects.GetObjectList(
               new ObjectEnumeratorSettings { HiddenObjects = true, LockedObjects = true, IncludeLights = true })).Map(static found => found.Id).Strict())
           from current in Overrides(doc, candidates)
           let affected = toSeq(current.Keys).Filter(id => current[id].Values.Exists(moves.ContainsKey)).Strict()
           from written in when(!affected.IsEmpty, ObjectEdits.Attributes(doc, new ObjectTarget.Ids(affected), found => {
               HashMap<Guid, Guid> slots = current[found.Id];
               return toSeq<(Guid Slot, Guid Mode)>(slots).Choose(slot =>
                       moves.Find(slot.Mode).Map(target => AttributeSteps.DisplayMode(Some(target), Conversions.Present(slot.Slot))))
                   .Add(Step.Write<ObjectAttributes>(staged => {
                       DictionaryOwner owner = DictionaryOwner.Of(IO.pure(staged));
                       return owner.Load(s_mark).Bind(mark => mark.Traverse(prior => {
                           HashMap<Guid, Guid> updated = prior.Map((slot, mode) => slots.Find(slot) == Some(mode) ? moves.Find(mode).IfNone(mode) : mode);
                           return prior == updated ? unitIO : owner.Save(s_mark, updated);
                       }).As().Map(unit));
                   }));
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

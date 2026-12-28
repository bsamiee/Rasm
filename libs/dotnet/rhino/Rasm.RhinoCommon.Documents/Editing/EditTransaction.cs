using System.Collections.Generic;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Documents.Editing;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class EditTransaction {
    private readonly record struct Restoration(Option<Guid> Object, bool Recorded, bool Created, IO<Unit> Run);

    private readonly record struct Prior(uint Serial, Option<ObjectAttributes> Attributes, Option<(GeometryBase Geometry, ObjectAttributes Attributes)> Copy);

    private static readonly System.Threading.AsyncLocal<EditTransaction?> s_running = new();

    private readonly Stack<Restoration> _restorations = new();
    private readonly System.Collections.Generic.HashSet<Guid> _objects = [];
    private readonly Option<EditTransaction> _outer;
    private readonly Option<uint> _document;
    private readonly bool _restoresRecorded;
    private readonly EnvIO _scope;
    private bool _closed;

    private EditTransaction(EnvIO scope, Option<(uint Document, bool RestoresRecorded)> edited) {
        _outer = Optional(s_running.Value);
        _document = edited.Map(static row => row.Document) || _outer.Bind(static outer => outer._document);
        _restoresRecorded = edited.Map(static row => row.RestoresRecorded).IfNone(() => _outer.Exists(static outer => outer._restoresRecorded));
        _scope = _outer.Map(static outer => outer._scope).IfNone(scope);
    }

    // --- [RUNS]

    public static IO<T> Run<T>(Func<EditTransaction, IO<T>> body)
        => IO.env.Bind(scope => IO.lift(() => new EditTransaction(scope, None)).Bind(edit => edit.Executed(IO.lift(() => body(edit)).Flatten())))
            .Bracket().OnMainThread;

    internal static IO<T> Run<T>(RhinoDoc doc, bool restoresRecorded, IO<T> body)
        => IO.env.Bind(caller => IO.env.Bind(scope =>
            from edit in IO.lift(() => new EditTransaction(scope, Some((doc.RuntimeSerialNumber, restoresRecorded))))
            from watched in unless(edit._outer.Exists(outer => outer._document == edit._document), Watch(doc)).As()
            from value in edit.Executed(body.Scoped(Some(caller)))
            select value).Bracket()).OnMainThread;

    private IO<T> Executed<T>(IO<T> body)
        => Entered(this, body).Ensuring(outcome => IO.lift(() => Closed(outcome.IsFail))
            .Bind(static rest => Entered(running: null, Calls.Each(rest).Map(unit))).OnMainThread);

    private static IO<T> Entered<T>(EditTransaction? running, IO<T> body)
        => IO.liftVAsync(async environment => {
            EditTransaction? previous = s_running.Value;
            s_running.Value = running;
            try {
                return await body.RunAsync(environment).ConfigureAwait(true);
            } finally {
                s_running.Value = previous;
            }
        });

    private Seq<IO<Unit>> Closed(bool failed) {
        _closed = true;
        Seq<Restoration> held = toSeq(_restorations).Strict();
        _restorations.Clear();
        _ = _outer.Filter(_ => !failed).Iter(outer => outer.Adopt(held));
        return failed ? toSeq(held.OrderBy(static row => row.Created)).Map(static row => row.Run).Strict() : [];
    }

    private void Adopt(Seq<Restoration> later) {
        foreach (Restoration row in later.Rev())
            if ((!row.Recorded || _restoresRecorded) && row.Object.ForAll(_objects.Add))
                _restorations.Push(row);
    }

    // --- [WRITES]

    public IO<T> Apply<T>(IO<T> write, Func<T, IO<Unit>> restore) => Applied(write, restore, recorded: false, created: false);

    public static IO<T> Recorded<T>(IO<T> write, Func<T, IO<Unit>> restore) => Registered(write, restore, created: false);

    public static IO<T> Created<T>(IO<T> create, Func<T, IO<Unit>> remove) => Registered(create, remove, created: true);

    internal static IO<T> Recorded<TPrior, T>(IO<TPrior> prior, IO<T> write, Func<TPrior, T, IO<Unit>> restore)
        => IO.lift(Restoring).Bind(running => running.Match(
            Some: edit => prior.Scoped(Some(edit._scope)).Bind(held => edit.Applied(write, written => restore(held, written), recorded: true, created: false)),
            None: () => write));

    private static IO<T> Registered<T>(IO<T> write, Func<T, IO<Unit>> restore, bool created)
        => IO.lift(Restoring).Bind(running => running.Match(Some: edit => edit.Applied(write, restore, recorded: true, created), None: () => write));

    private IO<T> Applied<T>(IO<T> write, Func<T, IO<Unit>> restore, bool recorded, bool created)
        => (from open in IO.lift(() => Fault.Unless(!_closed, RhinoReason.Unavailable, nameof(EditTransaction)))
            from written in write
            from registered in IO.lift(() => _restorations.Push(new(None, recorded, created, IO.lift(() => restore(written)).Flatten())))
            select written).Uninterrupted.OnMainThread;

    internal IO<T> Hold<T>(IO<T> acquire) where T : IDisposable => Scopes.Acquired(acquire).Scoped(Some(_scope));

    private static Option<EditTransaction> Restoring() => Optional(s_running.Value).Filter(static edit => edit._restoresRecorded && !edit._closed);

    // --- [OBJECTS]

    internal static IO<Unit> Keep(RhinoDoc doc, Seq<Guid> ids)
        => IO.lift(() => Restoring().Iter(edit => ids.Choose(id => Optional(doc.Objects.FindId(id)))
            .Iter(found => ignore(edit.Touch(doc, found.Id, Some(found), Optional(found.Attributes))))));

    private static IO<Unit> Watch(RhinoDoc doc)
        => (DocumentEvents.ObjectReplacing.WithHeadless().In(doc).Choose(static args => Some((args.ObjectId, Prior: Optional(args.OldRhinoObject), Attributes: Option<ObjectAttributes>.None)))
            + DocumentEvents.ObjectDeleted.WithHeadless().In(doc).Choose(static args => Some((args.ObjectId, Prior: Optional(args.TheObject), Attributes: Option<ObjectAttributes>.None)))
            + DocumentEvents.ObjectAdded.WithHeadless().In(doc).Choose(Appeared) + DocumentEvents.ObjectUndeleted.WithHeadless().In(doc).Choose(Appeared)
            + DocumentEvents.AttributesChanged.In(doc).Choose(static args => Some((ObjectId: args.RhinoObject.Id, Prior: Optional(args.RhinoObject), Attributes: Optional(args.OldAttributes)))))
            .Subscribe(row => Restoring().Iter(edit => edit.Touch(doc, row.ObjectId, row.Prior, row.Attributes)));

    private static Option<(Guid ObjectId, Option<RhinoObject> Prior, Option<ObjectAttributes> Attributes)> Appeared(RhinoObjectEventArgs args)
        => Conversions.Present(args.TheObject is not { IsInstanceDefinitionGeometry: true }, (args.ObjectId, Option<RhinoObject>.None, Option<ObjectAttributes>.None));

    private Unit Touch(RhinoDoc doc, Guid id, Option<RhinoObject> found, Option<ObjectAttributes> attributes) {
        if (_document != Some(doc.RuntimeSerialNumber) || found.Exists(static held => held.IsInstanceDefinitionGeometry) || !_objects.Add(id)) return unit;
        uint document = doc.RuntimeSerialNumber;
        bool recording = doc.UndoRecordingIsActive;
        Option<Prior> prior = found.Map(held => new Prior(
            held.RuntimeSerialNumber,
            attributes.Map(static row => row.Duplicate()),
            Conversions.Present(!recording, held).Map(static row => (row.Geometry.Duplicate(), row.Attributes.Duplicate()))));
        _ = prior.Bind(static row => row.Attributes).Iter(row => _scope.Resources.Acquire(row));
        _ = prior.Bind(static row => row.Copy).Iter(row => {
            _scope.Resources.Acquire(row.Geometry);
            _scope.Resources.Acquire(row.Attributes);
        });
        _restorations.Push(new(Some(id), Recorded: true, Created: false, IO.lift(() => RhinoDoc.FromRuntimeSerialNumber(document) is { IsClosing: false } open ? Restored(open, id, prior) : unit)));
        return unit;
    }

    private static Fin<Unit> Restored(RhinoDoc doc, Guid id, Option<Prior> prior) {
        Option<RhinoObject> live = Optional(doc.Objects.FindId(id));
        return from cleared in live.Filter(held => !prior.Exists(row => row.Serial == held.RuntimeSerialNumber))
                   .Traverse(held => Fault.Unless(doc.Objects.Delete(held, quiet: true, ignoreModes: true), RhinoReason.Declined, id)).As()
               from restored in prior.Traverse(row =>
                   from present in Fault.Unless(
                       live.Exists(held => held.RuntimeSerialNumber == row.Serial) || doc.Objects.Undelete(row.Serial)
                           || row.Copy.Exists(copy => doc.Objects.Add(copy.Geometry, copy.Attributes) == id),
                       RhinoReason.Declined, id)
                   from dressed in row.Attributes.Filter(held => !Optional(doc.Objects.FindId(id)).Exists(found => ComponentContent.Same(found.Attributes, held)))
                       .Traverse(held => Fault.Unless(doc.Objects.ModifyAttributes(id, held, quiet: true), RhinoReason.Declined, id)).As()
                   select unit).As()
               select unit;
    }
}

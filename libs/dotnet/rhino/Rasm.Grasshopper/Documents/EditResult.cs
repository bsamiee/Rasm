using Grasshopper2.Doc;
using Grasshopper2.UI;
using Grasshopper2.Undo;
using Grasshopper2.Undo.Actions;
using Rasm.Grasshopper.Components;
using Rasm.Grasshopper.Solutions;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using static Rasm.Traversals.Effects;

namespace Rasm.Grasshopper.Documents;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record EditResult(Seq<IDocumentObject> Placed, Option<Node> Node) {
    public int ActionCount { get; internal init; }
    public Seq<HashMap<Guid, Guid>> Merges { get; internal init; }
    internal IO<bool> Rewind { get; init; } = IO.pure(value: false);
    public IO<bool> Withdraw { get; internal init; } = IO.pure(value: false);
    public Option<Error> AutoSaveFailure { get; internal init; }
    public Option<Error> NotificationFailure { get; internal init; }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class EditTransaction {
    private static readonly Seq<(Effects Object, Effects Record, Action<IDocumentObject> Expire, Action<Document> Respond)> s_responses = [
        (Effects.ExpireLayout, Effects.ExpireLayout | Effects.InvalidateLayout, static target => {
            target.OnLayoutChanged();
            target.Attributes?.InvalidateLayout();
        }, static document => Optional(Editor.Instance?.Canvas).Filter(canvas => ReferenceEquals(canvas.Document, document)).Iter(static canvas => canvas.Invalidate())),
        (Effects.ExpireSolution, Effects.ExpireSolution | Effects.InvalidateSolution, static target => target.Expire(), DocumentSolutions.Schedule),
        (Effects.ExpireDisplay, Effects.ExpireDisplay | Effects.InvalidateDisplay, static target => target.OnDisplayChanged(), static document => document.Display.UpdateDisplay()),
    ];

    internal static IO<EditResult> Performed(Document document, VerbNoun name, Seq<DocumentEdit> edits, EnvIO environment, bool apart = false) {
        Fin<EditResult> Recorded(ActionList actions, Seq<HashMap<Guid, Guid>> merges)
            => from active in environment.Token.IsCancellationRequested ? Fin.Fail<Unit>(Errors.Cancelled) : unit
               from record in Try.lift(() => Optional(actions.ToRecord(name)).Map(entry => apart && document.Undo.FirstUndo is { } last && entry.Extends(last.Record)
                   ? new Record(name, [.. actions.Actions.Select(static action => action is ObjectAction target ? new GestureAction(target, Guid.NewGuid()) : action)])
                   : entry)).Run()
               from published in record.Match(
                   Some: entry => Published(document, entry, actions),
                   None: static () => new EditResult([], None))
               select published with { Merges = merges, ActionCount = actions.Count };

        IO<Unit> Reverted(ActionList actions)
            => IO.lift(() => toSeq(actions.Actions.Reverse()).Map(action => Try.lift(() =>
                    Fault.Unless(action.PrepareUndo(document) & action.PerformUndo(document), RhinoReason.Unfinished, action))
                    .Run()).Strict().Traverse(identity).As().Map(static _ => unit))
                .Ensuring(IO.lift(() => Responded(document, actions, modified: false)))
                .OnMainThread;

        return IO.lift(static () => ActionList.Empty).Transferring(actions =>
            edits.ChooseM(edit => IO.lift(() => edit.Perform(document, actions)).Flatten().OnMainThread).Scoped(Some(environment))
                .Bind(merges => IO.lift(() => Recorded(actions, merges)).OnMainThread), Reverted);
    }

    private static Fin<EditResult> Published(Document document, Record record, ActionList actions) {
        History history = document.Undo;
        Node? before = history.FirstUndo;
        Fin<Unit> added = Try.lift(() => {
            history.Do(record);
            return unit;
        }).Run();
        Node? node = history.FirstUndo;
        return added.IsFail && ReferenceEquals(before, node)
            ? added.Map(static _ => new EditResult([], None))
            : Finished(document, history, record, actions, added, node);
    }

    private static EditResult Finished(Document document, History history, Record record, ActionList actions, Fin<Unit> added, Node? node) {
        (AutoSaveReason reason, Seq<Guid> placed) = toSeq(actions.Actions).Fold(
            (Reason: AutoSaveReason.Unspecified, Placed: Seq<Guid>()),
            static (held, action) => (
                held.Reason | action switch {
                    CreateObjectAction => AutoSaveReason.ObjectAdded,
                    DeleteObjectAction => AutoSaveReason.ObjectRemoved,
                    ReplaceObjectAction => AutoSaveReason.ObjectAdded | AutoSaveReason.ObjectRemoved,
                    ConnectAction => AutoSaveReason.WireAdded,
                    DisconnectAction => AutoSaveReason.WireRemoved,
                    PinAttachAction or PinDetachAction => AutoSaveReason.PinChanged,
                    ObjectActivityAction { Activity: ObjectActivity.Enabled } => AutoSaveReason.ObjectDisabled,
                    ObjectActivityAction => AutoSaveReason.ObjectEnabled,
                    ParameterModifierAction => AutoSaveReason.ModifiersChanged,
                    ExpressionEnabledAction or ExpressionTextAction => AutoSaveReason.ExpressionChanged,
                    _ => AutoSaveReason.ObjectChanged,
                },
                action is CreateObjectAction created ? held.Placed.Add(created.InstanceId) : held.Placed));
        Option<Error> notifications = (added, Try.lift(() => Responded(document, actions, modified: true)).Run())
            .Apply(static (_, _) => unit).As().Match(Succ: static _ => Option<Error>.None, Fail: static error => Some(error));
        Option<Error> autoSaveFailure = document.State is DocumentState.Active or DocumentState.Inactive
            ? Try.lift(() => document.File.AutoSave(reason)).Run().Match(
                Succ: result => result is AutoSaveResult.Failure ? Some<Error>(Fault.Of(RhinoReason.Unwritable, (document.Identity, reason))) : None,
                Fail: static error => Some(error))
            : None;
        int change = document.Modifications;
        IO<bool> rewind = IO.lift(() => node is { } committed && history.FirstUndo == committed
            && ReferenceEquals(committed.Record, record) && document.Modifications == change && fun(history.Undo)().Return(anything: true)).OnMainThread;
        return new EditResult(Conversions.Rows(placed.Distinct().Map(document.Objects.Find)), Optional(node)) {
            AutoSaveFailure = autoSaveFailure,
            NotificationFailure = notifications,
            Rewind = rewind,
            Withdraw = document.Exclusively(rewind.Map(undone => undone && node is { } held && fun(() => history.Remove(held))().Return(anything: true)).OnMainThread),
        };
    }

    private static Unit Responded(Document document, ActionList actions, bool modified) {
        (Effects response, HashMap<Guid, Effects> responses) = toSeq(actions.Actions).Fold((Combined: Effects.None, Members: HashMap<Guid, Effects>()),
            static (held, action) => (held.Combined | action.Response,
                action is ObjectAction target ? held.Members.AddOrUpdate(target.Id, held.Members.Find(target.Id).IfNone(Effects.None) | target.Response) : held.Members));
        Seq<(IDocumentObject Member, Effects Effects)> touched = toSeq(responses.AsIterable())
            .Choose(row => Optional(document.Objects.Find(row.Key)).Map(member => (member, row.Value))).Strict();
        _ = modified ? unit : touched.Choose(static row => Optional(row.Member.ParentObject as IDeclaredHost))
            .Distinct().Iter(static host => host.Host.Restored());
        return touched.Iter(static row => s_responses.Filter(response => row.Effects.HasFlag(response.Object)).Iter(response => response.Expire(row.Member)))
            .Return(modified ? touched.Filter(static row => (row.Effects & ~Effects.ExpireLayout) is not Effects.None) : [])
            .Iter(static row => row.Member.SetModificationInfo())
            .Return(s_responses.Filter(row => (response & row.Record) is not Effects.None))
            .Iter(row => row.Respond(document));
    }
}

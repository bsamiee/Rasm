using Grasshopper2.Doc;
using Grasshopper2.UI;
using Grasshopper2.Undo;
using Grasshopper2.Undo.Actions;
using Rasm.Grasshopper.Components;
using Rasm.Grasshopper.Solutions;
using Rasm.RhinoCommon;
using static Rasm.Traversals.Effects;
using static Rasm.Traversals.IOResources;

namespace Rasm.Grasshopper.Documents;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record EditResult(Seq<IDocumentObject> Placed, Option<Node> Node) {
    public int ActionCount { get; internal init; }
    public Seq<HashMap<Guid, Guid>> Merges { get; internal init; }
    internal Func<IO<EditResult>, IO<EditResult>> Replace { get; private init; } = static _ => IO.fail<EditResult>(Fault.Of(RhinoReason.Missing, nameof(Node)));
    public IO<bool> Withdraw { get; internal init; } = IO.pure(value: false);
    public Seq<Error> Failures { get; internal init; }

    // --- [TRANSACTIONS]

    private static readonly Seq<(Effects Object, Effects Record, Action<IDocumentObject> Expire, Action<Document> Respond)> s_responses = [
        (Effects.ExpireLayout, Effects.ExpireLayout | Effects.InvalidateLayout, static target => {
            target.OnLayoutChanged();
            target.Attributes?.InvalidateLayout();
        }, static document => Optional(Editor.Instance?.Canvas).Filter(canvas => ReferenceEquals(canvas.Document, document)).Iter(static canvas => canvas.Invalidate())),
        (Effects.ExpireSolution, Effects.ExpireSolution | Effects.InvalidateSolution, static target => target.Expire(), DocumentSolutions.Schedule),
        (Effects.ExpireDisplay, Effects.ExpireDisplay | Effects.InvalidateDisplay, static target => target.OnDisplayChanged(), static document => document.Display.UpdateDisplay()),
    ];

    internal static IO<EditResult> Performed(Document document, VerbNoun name, Seq<DocumentEdit> edits, EnvIO environment, bool apart = false, Option<Node> replaced = default) {
        Fin<EditResult> Recorded(ActionList actions, Seq<HashMap<Guid, Guid>> merges)
            => from active in environment.Token.IsCancellationRequested ? Fin.Fail<Unit>(Errors.Cancelled) : unit
               from record in Try.lift(() => Optional(actions.ToRecord(name)).Map(entry => (apart || document.Undo.FirstRedo is not null)
                   && document.Undo.FirstUndo is { } last && entry.Extends(last.Record) && entry[0] is ObjectAction target
                   ? new Record(name, new GestureAction(target, Guid.NewGuid()))
                   : entry)).Run()
               from published in record.Match(
                   Some: entry => Published(document, entry, actions, replaced),
                   None: () => new EditResult([], None) { Failures = [.. Try.lift(() => replaced.Iter(document.Undo.Remove)).Run().FailSpan()] })
               select published with { Merges = merges, ActionCount = actions.Count };

        IO<Unit> Reverted(ActionList actions)
            => actions.Actions.Reverse().Select(action => IO.lift(() =>
                    Fault.Unless(action.PrepareUndo(document) & action.PerformUndo(document), RhinoReason.Unfinished, action))).RunEvery()
                .Ensuring(IO.lift(() => Responded(document, actions, modified: false)))
                .OnMainThread;

        return IO.lift(static () => ActionList.Empty).Transferring(actions =>
            edits.ChooseM(edit => IO.lift(() => edit.Perform(document, actions)).Flatten().OnMainThread).Scoped(Some(environment))
                .Bind(merges => IO.lift(() => Recorded(actions, merges)).OnMainThread), Reverted);
    }

    private static Fin<EditResult> Published(Document document, Record record, ActionList actions, Option<Node> replaced) {
        History history = document.Undo;
        Node? before = history.FirstUndo;
        Fin<Unit> added = Try.lift(() => history.Do(record)).Run();
        Node? node = history.FirstUndo;
        return added is Fin<Unit>.Fail(var error) && ReferenceEquals(before, node) ? error : Finished();

        EditResult Finished() {
            (AutoSaveReason reason, Seq<Guid> placed) = toSeq(actions.Actions).Fold(
                (Reason: AutoSaveReason.Unspecified, Placed: Seq<Guid>()),
                static (held, action) => (
                    held.Reason | GestureAction.Original(action) switch {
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
            (Seq<Error> failures, _) = Seq(added, Try.lift(() => replaced.Iter(history.Remove)).Run(), Try.lift(() => Responded(document, actions, modified: true)).Run(),
                document.State is DocumentState.Active or DocumentState.Inactive ? Try.lift(() => Fault.Unless(
                    document.File.AutoSave(reason) is not AutoSaveResult.Failure, RhinoReason.Unwritable, (document.Identity, reason))).Run() : unit).Partition();
            int change = document.Modifications;
            IO<Unit> resume = IO.lift(() => Fault.Unless(node is not null && history.FirstRedo == node, RhinoReason.Mismatched, document.Identity)
                .Map(_ => {
                    history.Redo();
                    change = document.Modifications;
                    return unit;
                })).OnMainThread;
            IO<bool> rewind = IO.lift(() => node is { } committed && history.FirstUndo == committed && ReferenceEquals(committed.Record, record)
                && document.Modifications == change).Bind(current => current
                    ? Scopes.Restoring(IO.lift(history.Undo), resume).Map(_ => history.FirstRedo == node)
                    : IO.pure(value: false)).OnMainThread;
            return new EditResult(Conversions.Rows(placed.Distinct().Map(document.Objects.Find)), Optional(node)) {
                Failures = failures,
                Replace = next => rewind.Bind(undone => undone
                    ? Scopes.Restoring(next, resume)
                    : IO.fail<EditResult>(Fault.Of(RhinoReason.Mismatched, document.Identity))),
                Withdraw = document.Exclusively(rewind.Map(undone => undone && node is { } held && fun(() => history.Remove(held))().Return(anything: true)).OnMainThread),
            };
        }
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

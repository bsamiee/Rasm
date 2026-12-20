using Grasshopper2.Components;
using Grasshopper2.Doc;
using Rasm.Grasshopper.Documents;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;

namespace Rasm.Grasshopper.Components;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record SolveRemedy(string Name, string Info, Func<IDocumentObject, IO<Seq<DocumentEdit>>> Edits) {
    internal MessageAction Action(SolutionId solution)
        => new((owner, _) => ignore(Session.Run((
                from current in IO.lift(() => Fault.Unless(owner.State is { Phase: Grasshopper2.Doc.Phase.Completed, CurrentId: var id } && id == solution,
                    RhinoReason.Unavailable, (owner.InstanceId, solution)))
                from document in IO.lift(() => Conversions.Required(owner.Document, subject: owner.InstanceId))
                from edits in IO.lift(() => Edits(owner)).Flatten()
                from applied in DocumentEdit.Apply(document, (Name, owner.Nomen.Name), () => Fault.Unless(ReferenceEquals(owner.Document, document)
                    && owner.State is { Phase: Grasshopper2.Doc.Phase.Completed, CurrentId: var id } && id == solution,
                    RhinoReason.Unavailable, (owner.InstanceId, solution)).Map(_ => edits))
                select unit).OnMainThread)),
            Name,
            Info);
}

public sealed record SolveNotice(MessageLevel Level, string Text) {
    public Option<string> Details { get; init; }
    public Seq<SolveRemedy> Remedies { get; init; }

    public static SolveNotice Remark(string text, Option<string> details = default) => new(MessageLevel.Remark, text) { Details = details };

    public static SolveNotice Warning(string text, Option<string> details = default) => new(MessageLevel.Warning, text) { Details = details };

    public static Seq<SolveNotice> Of(Error error, MessageLevel absent = MessageLevel.Error) => error.FoldM(leaf => Notice(leaf, absent).ToSeq()).As();

    internal static bool Cancels(Error error) => error.IsCancellation || error.Is(Errors.Cancelled);

    private static Option<SolveNotice> Notice(Error leaf, MessageLevel absent)
        => Cancels(leaf) ? None : Some(new SolveNotice(
            leaf.Only(RhinoReason.Missing) ? absent : MessageLevel.Error,
            leaf.Message) { Details = leaf.Inner.Map(static cause => cause.Message) });

    internal static Unit Reported(IDataAccess access, Error error, MessageLevel absent = MessageLevel.Error)
        => (when(Cancels(error), IO.lift(() => { access.Solution.Cancel(); })).As()
            >> error.FoldM(leaf => Notice(leaf, absent).Map(notice => (Leaf: leaf, Notice: notice)).ToSeq()).As()
                .Iter(row => when(row.Leaf.IsExceptional, IO.lift(() => Session.Failed(row.Leaf))).As() >> IO.lift(() => row.Notice.Sent(access)))
                .As())
            .Run();

    internal Unit Sent(IDataAccess access) => Native(access.Solution.Id).Iter(access.AddMessage);

    internal Option<Message> Native(SolutionId solution)
        => Level switch {
            MessageLevel.None => None,
            MessageLevel.Error => Create(Message.Error, solution),
            MessageLevel.Warning => Create(Message.Warning, solution),
            MessageLevel.Remark => Create(Message.Remark, solution),
        };

    private Message Create(Func<string, string, MessageAction[], Message> create, SolutionId solution)
        => create(Text, Details.IfNone(string.Empty), Remedies.IsEmpty ? [] : [.. Remedies.Map(remedy => remedy.Action(solution))]);
}

public sealed record Reported<T>(T Value, params Seq<SolveNotice> Notices) where T : notnull;

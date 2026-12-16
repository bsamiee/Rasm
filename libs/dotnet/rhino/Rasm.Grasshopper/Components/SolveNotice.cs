using Grasshopper2.Components;
using Grasshopper2.Doc;
using Rasm.Grasshopper.Documents;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;

namespace Rasm.Grasshopper.Components;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record SolveRemedy(string Name, string Info, Func<IDocumentObject, IO<Seq<DocumentEdit>>> Edits) {
    internal MessageAction Action
        => new((owner, _) => ignore(Session.Run(
                from document in IO.lift(Conversions.Required(owner.Document, subject: owner.InstanceId))
                from edits in Edits(owner)
                from applied in DocumentEdit.Apply(document, (Name, owner.Nomen.Name), edits)
                select unit)),
            Name,
            Info);
}

public sealed record SolveNotice(MessageLevel Level, string Text) {
    public Option<string> Details { get; init; }
    public Seq<SolveRemedy> Remedies { get; init; }

    public static SolveNotice Remark(string text, Option<string> details = default) => new(MessageLevel.Remark, text) { Details = details };

    public static SolveNotice Warning(string text, Option<string> details = default) => new(MessageLevel.Warning, text) { Details = details };

    public static Seq<SolveNotice> Of(Error error, MessageLevel absent = MessageLevel.Error)
        => toSeq(error.AsIterable())
            .Filter(static leaf => !leaf.Is(Errors.Cancelled))
            .Map(leaf => new SolveNotice(leaf.Filter<Fault<RhinoReason>>().Head is Fault<RhinoReason> { Reason: var reason } && reason.Exists(static held => held == RhinoReason.Missing) ? absent : MessageLevel.Error, leaf.Message) {
                Details = leaf.Inner.Map(static cause => cause.Message),
            })
            .Strict();

    internal static Unit Reported(IDataAccess access, Error error, MessageLevel absent = MessageLevel.Error) {
        _ = toSeq(error.AsIterable()).Filter(static leaf => leaf.IsExceptional).Iter(static leaf => Session.Failed(leaf));
        return Of(error, absent).Iter(notice => notice.Sent(access));
    }

    internal Unit Sent(IDataAccess access) {
        MessageAction[] actions = [.. Remedies.Map(static remedy => remedy.Action)];
        return fun<Message>(access.AddMessage)(Level switch {
            MessageLevel.Error => Message.Error(Text, Details.ValueUnsafe(), actions),
            MessageLevel.Warning => Message.Warning(Text, Details.ValueUnsafe(), actions),
            MessageLevel.Remark or MessageLevel.None => Message.Remark(Text, Details.ValueUnsafe(), actions),
        });
    }
}

public sealed record Reported<T>(T Value, params Seq<SolveNotice> Notices) where T : notnull;

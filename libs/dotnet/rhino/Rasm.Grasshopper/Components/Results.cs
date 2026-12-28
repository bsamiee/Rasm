using Grasshopper2.Components;
using Grasshopper2.Data.Meta;
using Grasshopper2.Display;
using Grasshopper2.Doc;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Solutions;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Widgets;
using Rasm.Traversals;
using Rhino;

namespace Rasm.Grasshopper.Components;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly union Preview(Widget, Seq<ModelPart>, Func<RhinoDoc, IO<Unit>>, Action<DisplayBag, CancellationToken>);

public sealed record Previewed<T>(T Value, Preview Preview) where T : notnull;

internal sealed record IterationPreview(int Index, Preview Preview, MetaData Meta, Option<Guid> Output, Option<NodaTime.Duration> Playback);

public sealed record Refined<T>(IO<T> Coarse, params Seq<Func<T, IO<T>>> Finer) where T : notnull;

internal sealed record IterationResult(Func<Solving, Fin<Unit>> Write) {
    private Option<Seq<Fin<IterationResult>>> Rows { get; init; }
    internal Option<IO<IterationResult>> Finer { get; init; }

    internal IO<IterationResult> Finest => Finer.Match(Some: static next => next.Bind(static finer => finer.Finest), None: () => IO.pure(this));

    // --- [ROWS]

    internal static IterationResult Over(Seq<Fin<IterationResult>> rows)
        => new(static _ => unit) {
            Rows = Some(rows),
            Finer = rows.Exists(static row => row.Exists(static held => held.Finer.IsSome))
                ? Some(rows.MapM(static row => row.Traverse(static held => held.Finer.IfNone(() => IO.pure(held))).As()).Map(Over))
                : None,
        };

    internal Fin<IterationResult> Row(int place)
        => Rows.Match<Fin<IterationResult>>(
            Some: rows => place is not 0 ? rows[place] : rows[0].Match<Fin<IterationResult>>(
                Succ: row => row.With(Write),
                Fail: error => new IterationResult(at => Write(at).Bind(_ => Fin.Fail<Unit>(error)))),
            None: () => place is 0 ? this : Fin.Fail<IterationResult>(Errors.None));

    internal Fin<IterationResult> Matching(int count)
        => Rows.ForAll(rows => rows.Count == count) ? this : Fault.Of(RhinoReason.Mismatched, (count, Rows.Map(static rows => rows.Count)));

    private Fin<IterationResult> After(IterationResult coarser)
        => coarser.Rows.Match<Fin<IterationResult>>(
            Some: held => Matching(held.Count).Map(finer => finer with {
                Rows = finer.Rows.Map(rows => rows.Zip(held, static (next, prior) => next.BindFail(error => prior.Map(row => row.Stopped(error)))).Strict()),
            }),
            None: () => this);

    // --- [COMPOSITION]

    internal static IterationResult Of(Seq<IterationResult> parts)
        => new(at => parts.Traverse(part => part.Write(at)).As().Map(static _ => unit)) {
            Finer = parts.Exists(static part => part.Finer.IsSome)
                ? Some(parts.MapM(static part => part.Finer.IfNone(() => IO.pure(part))).Map(Of))
                : None,
        };

    internal IterationResult With(Func<Solving, Fin<Unit>> first)
        => this with { Write = at => first(at).Bind(_ => Write(at)), Finer = Finer.Map(next => next.Map(finer => finer.With(first))) };

    internal static Fin<IterationResult> Reported(Fin<IterationResult> solved, Seq<SolveNotice> notices)
        => solved.BindFail(static error => new IterationResult(_ => error)).Map(result => result.Noticed(notices));

    private IterationResult Noticed(Seq<SolveNotice> notices) => With(at => at.Notify(notices).RunSafe(at.Environment));

    // --- [REFINEMENT]

    internal static IO<IterationResult> Refining<T>(IO<T> made, Seq<Func<T, IO<T>>> steps, Func<EnvIO, object?, Fin<IterationResult>> solved) where T : notnull
        => from value in made
           from result in IO.lift(environment => solved(environment, value))
           select result with { Finer = steps.Head.Map(step => result.Next(IO.lift(() => step(value)).Flatten(), steps.Tail, solved)) || result.Finer };

    private IO<IterationResult> Next<T>(IO<T> made, Seq<Func<T, IO<T>>> steps, Func<EnvIO, object?, Fin<IterationResult>> solved) where T : notnull
        => Refining(made, steps, solved).Bind(finer => IO.lift(finer.After(this)))
            | @catch(static _ => true, error => IO.lift(environment => environment.Token.IsCancellationRequested ? Fin.Fail<IterationResult>(error) : Stopped(error)));

    private IterationResult Stopped(Error error) {
        _ = error.IsExceptional ? Session.Failed(error) : unit;
        return Noticed(SolveNotice.Of(error).Map(static notice => notice with { Level = MessageLevel.Warning }).Strict()) with { Finer = None };
    }
}

public sealed record SolveRemedy(string Name, string Info, Func<IDocumentObject, IO<Seq<DocumentEdit>>> Edits) {
    internal MessageAction Action(SolutionId solution)
        => new((owner, _) => ignore(Session.Run((
                from current in IO.lift(() => Fault.Unless(owner.State is { Phase: Grasshopper2.Doc.Phase.Completed, CurrentId: var id } && id == solution,
                    RhinoReason.Unavailable, (owner.InstanceId, solution)))
                from document in IO.lift(() => Conversions.Required(owner.Document, subject: owner.InstanceId))
                from edits in IO.lift(() => Edits(owner)).Flatten()
                from edited in document.Edit((Name, owner.Nomen.Name), IO.lift(() => Fault.Unless(ReferenceEquals(owner.Document, document)
                    && owner.State is { Phase: Grasshopper2.Doc.Phase.Completed, CurrentId: var id } && id == solution,
                    RhinoReason.Unavailable, (owner.InstanceId, solution)).Map(_ => edits)))
                select unit).OnMainThread)),
            Name,
            Info);
}

public sealed record SolveNotice(MessageLevel Level, string Text) {
    public Option<string> Details { get; init; }
    public Seq<SolveRemedy> Remedies { get; init; }

    public static SolveNotice Remark(string text, Option<string> details = default) => new(MessageLevel.Remark, text) { Details = details };

    public static SolveNotice Warning(string text, Option<string> details = default) => new(MessageLevel.Warning, text) { Details = details };

    public static Seq<SolveNotice> Of(Error error, MessageLevel absent = MessageLevel.Error) => error.FoldM(leaf => Seq(Notice(leaf, absent))).As();

    internal static bool Cancels(Error error) => error.IsCancellation || error.Is(Errors.Cancelled);

    private static SolveNotice Notice(Error leaf, MessageLevel absent)
        => new(leaf.Only(RhinoReason.Missing) ? absent : MessageLevel.Error, leaf.Message) { Details = leaf.Inner.Map(static cause => cause.Message) };

    [System.ComponentModel.Description("Says what failed at its object. A function that gave up by itself, as after a time of its own, failed too, and the solution goes on. One that ends with its solution has nothing to say")]
    internal static Unit Reported(IDataAccess access, Error error, MessageLevel absent = MessageLevel.Error)
        => when(!access.Solution.Token.IsCancellationRequested, error.FoldM(leaf => Seq((Leaf: leaf, Notice: Notice(leaf, absent)))).As()
            .Iter(row => when(row.Leaf.IsExceptional, IO.lift(() => Session.Failed(row.Leaf))).As() >> IO.lift(() => row.Notice.Sent(access)))
            .As()).As().Run();

    internal Unit Sent(IDataAccess access) => Native(access.Solution.Id).Iter(access.AddMessage);

    internal Option<Message> Native(SolutionId solution)
        => Level switch {
            MessageLevel.None => None,
            MessageLevel.Error => Create(Message.Error, solution),
            MessageLevel.Warning => Create(Message.Warning, solution),
            MessageLevel.Remark => Create(Message.Remark, solution),
        };

    private Message Create(Func<string, string?, MessageAction[], Message> create, SolutionId solution)
        => create(Text, Details.ValueUnsafe(), [.. Remedies.Map(remedy => remedy.Action(solution))]);
}

public sealed record Reported<T>(T Value, params Seq<SolveNotice> Notices) where T : notnull;

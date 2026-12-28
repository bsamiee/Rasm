using Grasshopper2.Doc;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;

namespace Rasm.Grasshopper.Components;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Refined<T>(IO<T> Coarse, params Seq<Func<T, IO<T>>> Finer) where T : notnull;

internal sealed record IterationResult(Func<Solving, Fin<Unit>> Write) {
    internal Option<IO<IterationResult>> Finer { get; init; }

    internal IO<IterationResult> Finest => Finer.Match(Some: static next => next.Bind(static finer => finer.Finest), None: () => IO.pure(this));

    // --- [COMPOSITION]

    internal static IterationResult Of(Seq<IterationResult> parts)
        => new(at => parts.Traverse(part => part.Write(at)).As().Map(static _ => unit)) {
            Finer = parts.Exists(static part => part.Finer.IsSome)
                ? Some(parts.MapM(static part => part.Finer.IfNone(() => IO.pure(part))).Map(Of))
                : None,
        };

    internal IterationResult With(Func<Solving, Fin<Unit>> first)
        => new(at => first(at).Bind(_ => Write(at))) { Finer = Finer.Map(next => next.Map(finer => finer.With(first))) };

    internal static Fin<IterationResult> Reported(Fin<IterationResult> solved, Seq<SolveNotice> notices)
        => solved.BindFail(static error => SolveNotice.Cancels(error) ? error : new IterationResult(_ => error)).Map(result => result.Noticed(notices));

    private IterationResult Noticed(Seq<SolveNotice> notices) => With(at => at.Notify(notices).RunSafe(at.Environment));

    // --- [REFINEMENT]

    internal static IO<IterationResult> Refining<T>(IO<T> made, Seq<Func<T, IO<T>>> steps, Func<EnvIO, object?, Fin<IterationResult>> solved) where T : notnull
        => from value in made
           from result in IO.lift(environment => solved(environment, value))
           select result with { Finer = steps.Head.Map(step => result.Next(IO.lift(() => step(value)).Flatten(), steps.Tail, solved)) || result.Finer };

    private IO<IterationResult> Next<T>(IO<T> made, Seq<Func<T, IO<T>>> steps, Func<EnvIO, object?, Fin<IterationResult>> solved) where T : notnull
        => Refining(made, steps, solved) | @catch(static error => !SolveNotice.Cancels(error), error => IO.lift(() => Stopped(error)));

    private IterationResult Stopped(Error error) {
        _ = error.IsExceptional ? Session.Failed(error) : unit;
        return Noticed(SolveNotice.Of(error).Map(static notice => notice with { Level = MessageLevel.Warning }).Strict()) with { Finer = None };
    }
}

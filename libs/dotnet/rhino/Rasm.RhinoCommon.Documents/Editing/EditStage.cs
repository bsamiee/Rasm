using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;

namespace Rasm.RhinoCommon.Documents.Editing;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record EditStage<T>(Func<T, IO<T>> Copy, Func<T, T, bool> Unchanged, Func<T, T, IO<T>> Commit) where T : class {

    // --- [APPLICATION]

    public IO<T> Apply(T live, Seq<Step<T>> steps)
        => OnTarget([live], IO.lift(() => steps.AsEnumerable().TakeWhile(step => step.Holds.Exists(holds => holds(live))).Count())
            .Bind(prefix => prefix == steps.Count
                ? IO.pure(live)
                : Staged(live, steps, prefix, static _ => unitIO).Map(static edited => edited.Value)));

    public IO<(T Value, TResult Result)> Apply<TResult>(T live, Func<T, IO<TResult>> edit) => OnTarget([live], Staged(live, [], 0, edit));

    private IO<(T Value, TResult Result)> Staged<TResult>(T live, Seq<Step<T>> steps, int prefix, Func<T, IO<TResult>> edit)
        => IO.env.Bind(IO<(T Value, TResult Result)> (EnvIO scope) => (
            from staged in Copy(live).Scoped(Some(scope))
            from versions in steps.Map(static (step, index) => (Step: step, Index: index)).Skip(prefix).FoldM(Seq(staged), (held, row) => {
                T current = held[^1];
                return OnTarget([current], IO.lift(() => row.Index > prefix && row.Step.Holds.Exists(holds => holds(current))
                        ? IO.pure(current)
                        : row.Step.Run(current)).Flatten().Scoped(Some(scope)))
                    .Map(next => ReferenceEquals(current, next) ? held : held.Add(next))
                    | @catch(error => Dropped(live, held) >> IO.fail<Seq<T>>(
                        Error.Many(error.FoldM(leaf => Seq(leaf is Fault<RhinoReason> { Index.IsNone: true } fault ? fault with { Index = row.Index } : leaf)).As())));
            })
            let current = versions[^1]
            from result in OnTarget([live, current],
                    (from value in IO.pure(current).Bind(edit)
                     from written in !Unchanged(live, current) ? Commit(live, current) : IO.pure(live)
                     select (Value: written, Result: value)).Scoped(Some(scope)))
                | @catch(error => Dropped(live, versions) >> IO.fail<(T Value, TResult Result)>(error))
            from dropped in Dropped(live, versions.Filter(version => !ReferenceEquals(version, result.Value)))
            select result).Uninterrupted);

    private static IO<TOut> OnTarget<TOut>(Seq<T> targets, IO<TOut> work)
        => targets.Choose(static target => Optional(target as GeometryBase)).Strict() switch {
            { IsEmpty: true } => work,
            var geometry => Calls.OnGeometry(geometry, work),
        };

    private static IO<Unit> Dropped(T live, Seq<T> versions) => IO.lift(() => Calls.Disposed(versions.Filter(version => !ReferenceEquals(version, live))));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class EditStage {

    // --- [STAGES]

    public static EditStage<T> InPlace<T>() where T : class => new(Copy: IO.pure, Unchanged: ReferenceEquals, Commit: static (_, staged) => IO.pure(staged));

    public static EditStage<T> Geometry<T>() where T : GeometryBase
        => new(
            Copy: static live => live is SubD original
                ? Calls.Copied(live, copy => Optional(copy as SubD).Iter(edited => edited.CopyEvaluationCache(in original)))
                : Calls.Copied(live),
            Unchanged: ComponentContent.Same,
            Commit: static (_, staged) =>
                IO.lift(() => Optional(staged as SubD).Iter(static subd => {
                    subd.UpdateAllTagsAndSectorCoefficients();
                    subd.ClearEvaluationCache();
                })) >> IO.lift(() => staged.IsValidWithLog(out string log) ? Fin.Succ(staged) : Fault.Of(RhinoReason.Invalid, staged.ObjectType, inner: Error.New(log))));

    public static bool Held<T>(T live, Seq<Step<T>> steps) where T : class => steps.ForAll(step => step.Holds.Exists(holds => holds(live)));
}

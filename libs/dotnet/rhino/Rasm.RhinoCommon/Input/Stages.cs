using Rasm.RhinoCommon.Documents.Host;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Editing.Properties;
using Rasm.Presentation.Interfaces;
using Rhino;

namespace Rasm.RhinoCommon.Input;

// --- [MODELS] --------------------------------------------------------------------------

public closed record StageStep<TState, T> {
    public sealed record Next(TState State) : StageStep<TState, T> {
        public bool Undoable { get; init; } = true;
    }

    public sealed record Retry(Error Reason) : StageStep<TState, T>;

    public sealed record Done(T Value) : StageStep<TState, T>;
}

public static class Stages {
    public static Stages<TState, T> Edit<TState, T>(TState start, string prompt, Func<TState, T> accepted) where TState : notnull
        => new(start, state => {
            IO<StageStep<TState, T>> done = IO.pure<StageStep<TState, T>>(new StageStep<TState, T>.Done(accepted(state)));
            return Prompt.Of(prompt, new ValueRequest<Unit>(new Domain<Unit>.Any()), _ => done) with {
                Accepts = new() { Nothing = new NothingEntry<StageStep<TState, T>>(None, done) },
            };
        });
}

public sealed record Stages<TState, T>(TState Start, Func<TState, Prompt<StageStep<TState, T>>> Prompt) where TState : notnull {
    public Seq<Property<TState>> Properties { get; init; }
    public Option<Func<TState, Seq<Property<TState>>>> PropertiesAt { get; init; }
    public Seq<Command<TState>> Commands { get; init; }
    public Func<TState, TState, TState> Rewind { get; init; } = static (_, earlier) => earlier;
    public Func<TState, Commit<TState>, IO<StageStep<TState, T>>> Changed { get; init; } =
        static (state, commit) => IO.lift(commit.Change(state)).Map(static StageStep<TState, T> (next) => new StageStep<TState, T>.Next(next) { Undoable = false });
    public Func<TState, IO<StageStep<TState, T>>> Executed { get; init; } =
        static state => IO.pure<StageStep<TState, T>>(new StageStep<TState, T>.Next(state) { Undoable = false });

    public IO<T> Ask(RhinoDoc doc) => Monad.recur<IO, (TState Current, Seq<TState> Earlier), T>((Start, []), trail => Staged(doc, trail)).As().OnMainThread;

    private IO<Next<(TState Current, Seq<TState> Earlier), T>> Staged(RhinoDoc doc, (TState Current, Seq<TState> Earlier) trail) {
        Prompt<StageStep<TState, T>> asked = Prompt(trail.Current);
        Option<StageStep<TState, T>.Next> back = trail.Earlier.Head.Map(earlier =>
            new StageStep<TState, T>.Next(Rewind(trail.Current, earlier)) { Undoable = false });
        Seq<Property<TState>> properties = PropertiesAt.Map(read => read(trail.Current)).IfNone(Properties);
        PromptOptions<StageStep<TState, T>> options = PromptOptions.Of(properties, trail.Current, commit => Changed(trail.Current, commit),
            Commands, afterOperation: Some(() => Executed(trail.Current)));
        return (asked with {
            Options = options.Rows.IsEmpty ? asked.Options : Some(options with { Rows = asked.Options.ToSeq().Bind(static held => held.Rows) + options.Rows }),
            Accepts = asked.Accepts with {
                Undo = asked.Accepts.Undo || back.Map(static held => IO.pure<StageStep<TState, T>>(held)),
                Refused = asked.Accepts.Refused
                    || Some<Func<Error, IO<StageStep<TState, T>>>>(static reason => IO.pure<StageStep<TState, T>>(new StageStep<TState, T>.Retry(reason))),
            },
        }).Ask(doc).Bind(step => step switch {
            StageStep<TState, T>.Next undone when back.Exists(held => ReferenceEquals(held, undone))
                => IO.pure(Next.Loop<(TState Current, Seq<TState> Earlier), T>((undone.State, trail.Earlier.Tail))),
            StageStep<TState, T>.Next next
                => IO.pure(Next.Loop<(TState Current, Seq<TState> Earlier), T>((next.State, next.Undoable ? trail.Current.Cons(trail.Earlier) : trail.Earlier))),
            StageStep<TState, T>.Retry { Reason: var reason } when RhinoApp.IsRunningUnattended
                => IO.fail<Next<(TState Current, Seq<TState> Earlier), T>>(reason),
            StageStep<TState, T>.Retry { Reason: var reason }
                => IO.lift(() => RhinoApp.WriteLine(reason.Message)).Map(_ => Next.Loop<(TState Current, Seq<TState> Earlier), T>(trail)),
            StageStep<TState, T>.Done { Value: var value } => IO.pure(Next.Done<(TState Current, Seq<TState> Earlier), T>(value)),
        });
    }
}

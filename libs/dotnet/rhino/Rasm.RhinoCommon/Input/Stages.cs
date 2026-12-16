using Rasm.RhinoCommon.Documents.Host;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Interfaces;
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

public readonly union StageProperties<TState>(Seq<Property<TState>>, Func<TState, Seq<Property<TState>>>) where TState : notnull {
    public Seq<Property<TState>> Read(TState state)
        => this switch {
            Seq<Property<TState>> held => held,
            Func<TState, Seq<Property<TState>>> read => read(state),
        };
}

public sealed record Stages<TState, T>(TState Start, Func<TState, Prompt<StageStep<TState, T>>> Prompt) where TState : notnull {
    public StageProperties<TState> Properties { get; init; } = Seq<Property<TState>>.Empty;
    public Seq<Command<TState>> Commands { get; init; }
    public Func<TState, Commit<TState>, IO<StageStep<TState, T>>> Changed { get; init; } =
        static (state, commit) => IO.lift(commit.Change(state)).Map(StageStep<TState, T> (next) => new StageStep<TState, T>.Next(next) { Undoable = false });

    public IO<T> Ask(RhinoDoc doc) => Monad.recur<IO, (TState Current, Seq<TState> Earlier), T>((Start, []), trail => Staged(doc, trail)).As();

    private IO<Next<(TState Current, Seq<TState> Earlier), T>> Staged(RhinoDoc doc, (TState Current, Seq<TState> Earlier) trail) {
        Option<StageStep<TState, T>.Next> back = trail.Earlier.Head.Map(static earlier => new StageStep<TState, T>.Next(earlier) { Undoable = false });
        return Prompted(Prompt(trail.Current), trail.Current, back).Ask(doc).Bind(step => step switch {
            StageStep<TState, T>.Next undone when back.Exists(held => ReferenceEquals(held, undone))
                => IO.pure(Next.Loop<(TState Current, Seq<TState> Earlier), T>((undone.State, trail.Earlier.Tail))),
            StageStep<TState, T>.Next { Undoable: true } next => IO.pure(Next.Loop<(TState Current, Seq<TState> Earlier), T>((next.State, trail.Current.Cons(trail.Earlier)))),
            StageStep<TState, T>.Next next => IO.pure(Next.Loop<(TState Current, Seq<TState> Earlier), T>((next.State, trail.Earlier))),
            StageStep<TState, T>.Retry { Reason: var reason } => IO.lift(() => RhinoApp.WriteLine(reason.Message)).Map(_ => Next.Loop<(TState Current, Seq<TState> Earlier), T>(trail)),
            StageStep<TState, T>.Done { Value: var value } => IO.pure(Next.Done<(TState Current, Seq<TState> Earlier), T>(value)),
        });
    }

    private Prompt<StageStep<TState, T>> Prompted(Prompt<StageStep<TState, T>> asked, TState current, Option<StageStep<TState, T>.Next> back)
        => asked with {
            Options = (Properties.Read(current), Commands) switch {
                ([], []) => asked.Options,
                (var properties, var commands) => Some(new PromptOptions<StageStep<TState, T>> {
                    Rows = asked.Options.ToSeq().Bind(static held => held.Rows)
                        + PromptOptions.Of<TState, StageStep<TState, T>>(properties, current, commit => Changed(current, commit), commands).Rows,
                }),
            },
            Accepts = asked.Accepts with {
                Undo = asked.Accepts.Undo || back.Map(static held => IO.pure<StageStep<TState, T>>(held)),
                Refused = asked.Accepts.Refused || Some<Func<Error, IO<StageStep<TState, T>>>>(static reason => IO.pure<StageStep<TState, T>>(new StageStep<TState, T>.Retry(reason))),
            },
        };
}

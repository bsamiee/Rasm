using System.Collections.Generic;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Events;
using Rasm.RhinoCommon.PlugIns.Commands;
using Rasm.RhinoCommon.PlugIns.Notices;
using Rasm.Traversals;
using Rhino;
using Rhino.Input;
using Rhino.Input.Custom;

namespace Rasm.RhinoCommon.PlugIns.Input;

// --- [TYPES] ---------------------------------------------------------------------------

public abstract record Prompt<T>(string Text) {
    public bool TransparentCommands { get; init; } = true;
    internal PromptRoutes<T> Routes { get; init; } = new();
    internal Option<Rhino.Commands.RunMode> Mode { get; init; }
    internal bool Scripted => Mode == Some(Rhino.Commands.RunMode.Scripted) || RhinoApp.IsRunningUnattended || Rhino.Commands.Command.InScriptRunnerCommand();
    internal bool Reopened { get; init; }

    public bool Bare => TransparentCommands && Routes == new PromptRoutes<T>();
    internal string Shown => LocalText.Of(Text).Local;
    private IO<T> Unanswered => Routes.Enter.Map(static enter => enter.Then).IfNone(() => IO.fail<T>(Fault.Of(RhinoReason.Nothing, Text)));

    public abstract IO<T> Ask(RhinoDoc doc);

    public abstract Prompt<TOut> Bind<TOut>(Func<T, IO<TOut>> next);

    public Prompt<T> Through<TAnswer>(Request<TAnswer> request, Func<TAnswer, IO<T>> answered)
        => new Prompt<TAnswer, T>(Text, request, answered) { Routes = Routes, TransparentCommands = TransparentCommands, Reopened = Reopened, Mode = Mode };

    internal abstract Prompt<T> In(CommandRun run);

    // --- [ANSWERS]

    public bool Accepts(GetResult result) => result switch {
        GetResult.Nothing => Routes.Enter.IsSome,
        GetResult.CustomMessage => Routes.Message.IsSome,
        _ => Routes.Rows.Exists(row => row.Result == result),
    };
    public Prompt<T> OnEnter(IO<T> then, Option<string> shown = default) => this with { Routes = Routes with { Enter = Some((Shown: shown, Then: then)) } };
    public Prompt<T> OnUndo(IO<T> then) => this with { Routes = Routes.With(PromptRoute<T>.Undo(then)) };

    public Prompt<T> OnTyped<TValue>(Domain<TValue> domain, Func<TValue, IO<T>> then, Option<TValue> @default = default) where TValue : notnull
        => this with { Routes = Routes.With(TypedInput.Of(domain, then, @default)) };

    public Prompt<T> OnTimeout(NodaTime.Duration wait, IO<T> then)
        => this with {
            Routes = Routes.With(new PromptRoute<T>(GetResult.Timeout, (getter, _) => IO.lift(Conversions.Whole(wait, NodaTime.Duration.FromMilliseconds(1))).Bind(milliseconds => IO.lift(() => {
                getter.SetWaitDuration(milliseconds);
                return (Option: 0, Then: then);
            })))),
        };

    public Prompt<T> OnChange(HostEvent<Unit> signal, IO<T> then) => this with { Routes = Routes with { Change = Some((Signal: signal, Then: then)) } };

    public Prompt<T> OnMessage(Func<object, IO<T>> then) => this with { Routes = Routes with { Message = Some(then) } };

    public Prompt<T> OnRefusal(Func<Error, IO<T>> then) => this with { Routes = Routes with { Refusal = Some(then) } };
    public Prompt<T> Offering(params Seq<(string Name, Func<RhinoDoc, IO<T>> Chosen)> choices) => this with { Routes = Routes.With(PromptOptions.Choose(choices)) };

    public Prompt<T> Offering<TState>(Seq<Property<TState>> properties, TState state, Func<Commit<TState>, IO<T>> changed,
        Seq<Row<TState>> rows = default, Option<Func<IO<T>>> afterOperation = default, Seq<TState> targets = default) where TState : notnull
        => this with { Routes = Routes.With(PromptOptions.Of(properties, state, changed, rows, afterOperation, targets)) };

    // --- [GETTERS]

    public IO<T> Answer(IO<T> work)
        => Routes.Refusal.Match(
            Some: refusal => work | @catch(static error => RhinoResults.Refused(error) && !error.EndsCommand, refusal),
            None: () => work);

    internal IO<T> Options(RhinoDoc doc) => Run(doc, static () => new GetOption(), static (getter, _) => IO.lift(getter.Get), static _ => []);

    public IO<T> Run<TGetter>(RhinoDoc doc, Func<TGetter> create, Func<TGetter, Func<Error, IO<Unit>>, IO<GetResult>> get,
        Func<TGetter, Seq<(GetResult Result, IO<T> Then)>> answers) where TGetter : GetBaseClass {
        return IO.env.Bind(parent => (
            from getter in use(create)
            from prompted in IO.lift(() => {
                getter.SetCommandPrompt(Shown);
                getter.EnableTransparentCommands(TransparentCommands);
                getter.AcceptCustomMessage(enable: true);
                Routes.Enter.Iter(enter => {
                    getter.AcceptNothing(enable: true);
                    enter.Shown.Iter(shown => getter.SetCommandPromptDefault(LocalText.Of(shown).Local));
                });
            })
            let options = new PromptOptions(doc, Mode)
            from answer in Asked(getter, options, parent).Ensuring(IO.lift(getter.ClearCommandOptions))
            select answer).Bracket()).OnMainThread;

        IO<T> Asked(TGetter getter, PromptOptions options, EnvIO parent)
            => from opened in Routes.Rows.MapM(route => route.Open(getter, options).Map(held => (route.Result, held.Option, held.Then)))
               from result in PromptWake.Wait(doc, wake => Wait(getter, wake))
               from routed in Routes.Change.Filter(_ => result is (GetResult.Timeout, true)).Match(
                   Some: static change => change.Then,
                   None: () => Routed(getter, result.Got, answers, opened)).Scoped(Some(parent))
               select routed;

        IO<(GetResult Got, bool Signalled)> Wait(TGetter getter, PromptWake wake)
            => Routes.Change.Traverse(change => change.Signal.Within(_ => wake.Changed, Delivery.Posted)).As()
                .Bind(_ => get(getter, wake.Fail)).Map(got => (got, wake.Signalled));
    }

    public IO<T> Run<TValue>(RhinoDoc doc, Func<string, IO<(Rhino.Commands.Result Result, TValue Value)>> get, Func<TValue, IO<T>> answered)
        => Answer(PromptWake.Wait(doc, _ => get(Shown)).Bind(got => got.Result switch {
            Rhino.Commands.Result.Nothing => Unanswered,
            var ended => IO.lift(ended.ToFin(Text)).Bind(_ => answered(got.Value)),
        })).OnMainThread;

    private IO<T> Routed<TGetter>(TGetter getter, GetResult result, Func<TGetter, Seq<(GetResult Result, IO<T> Then)>> answers,
        Seq<(GetResult Result, int Option, IO<T> Then)> opened) where TGetter : GetBaseClass {
        return result switch {
            GetResult.Cancel => IO.fail<T>(Errors.Cancelled),
            GetResult.ExitRhino => IO.fail<T>(Fault.Of(RhinoReason.Exited, Text)),
            GetResult.CustomMessage => Calls.Of(getter.CustomMessage).Bind(message => message is Error error ? IO.fail<T>(error)
                : Routes.Message.Match(Some: then => Answer(IO.lift(() => then(message)).Flatten()), None: () => IO.fail<T>(Fault.Of(RhinoReason.Mismatched, message.GetType())))),
            _ => (answers(getter).Find(answer => answer.Result == result).Map(static answer => answer.Then) || Taken()).Match(
                Some: then => result is GetResult.Timeout ? then : Answer(then),
                None: () => result is GetResult.Nothing ? Answer(Unanswered) : IO.fail<T>(Fault.Of(RhinoReason.Declined, (Text, result)))),
        };

        Option<IO<T>> Taken() {
            int index = result is GetResult.Option ? getter.OptionIndex() : 0;
            return opened.Find(row => row.Result == result && row.Option == index).Map(static row => row.Then);
        }
    }
}

internal sealed record Prompt<TAnswer, T>(string Text, Request<TAnswer> Request, Func<TAnswer, IO<T>> Answered) : Prompt<T>(Text) {
    public override IO<T> Ask(RhinoDoc doc) => Request.Ask(doc, this, Answered);

    public override Prompt<TOut> Bind<TOut>(Func<T, IO<TOut>> next)
        => new Prompt<TAnswer, TOut>(Text, Request, answer => Answered(answer).Bind(next)) {
            Routes = Routes.Bind(next), TransparentCommands = TransparentCommands, Reopened = Reopened, Mode = Mode,
        };

    internal override Prompt<T> In(CommandRun run)
        => run.Options.Offers ? new Stages<Unit, T>(unit, _ => Bind(static answer => IO.pure(Next.Done<Unit, T>(answer)))).In(run) : this with { Mode = run.Mode };
}

public sealed record Stages<TState, T>(TState Start, Func<TState, Prompt<Next<TState, T>>> Prompt) : Prompt<T>(typeof(TState).Name) where TState : notnull {
    private sealed record Step(Next<TState, T> To) {
        internal bool Answered { get; init; }
        internal bool Back { get; init; }
    }

    public Func<TState, Seq<Property<TState>>> Properties { get; init; } = static _ => [];
    public Seq<Row<TState>> Rows { get; init; }
    public Func<TState, TState, TState> Rewind { get; init; } = static (_, earlier) => earlier;
    public Option<Func<TState, TState, bool>> Undoable { get; init; }
    public Func<TState, Commit<TState>, IO<Next<TState, T>>> Changed { get; init; } = static (state, commit) => IO.lift(commit.Change(state)).Map(Next.Loop<TState, T>);
    public Func<TState, IO<Next<TState, T>>> Executed { get; init; } = static state => IO.pure(Next.Loop<TState, T>(state));
    private CommandOptions Settings { get; init; } = CommandOptions.Empty;

    public override IO<T> Ask(RhinoDoc doc)
        => Monad.recur<IO, (TState Current, Seq<TState> Earlier, bool Reopened), T>((Start, [], Reopened), trail => Staged(doc, trail.Current, trail.Earlier, trail.Reopened))
            .As().OnMainThread;

    public override Prompt<TOut> Bind<TOut>(Func<T, IO<TOut>> next) {
        IO<Next<TState, TOut>> Carried(Next<TState, T> step) => step.IsDone ? next(step.Done).Map(Next.Done<TState, TOut>) : IO.pure(Next.Loop<TState, TOut>(step.Loop));
        return new Stages<TState, TOut>(Start, state => Prompt(state).Bind(Carried)) {
            Properties = Properties, Rows = Rows, Rewind = Rewind, Undoable = Undoable, Settings = Settings,
            Changed = (state, commit) => Changed(state, commit).Bind(Carried), Executed = state => Executed(state).Bind(Carried),
            Routes = Routes.Bind(next), TransparentCommands = TransparentCommands, Reopened = Reopened, Mode = Mode,
        };
    }

    internal override Prompt<T> In(CommandRun run) => this with { Settings = run.Options, Mode = run.Mode };

    private IO<Next<(TState Current, Seq<TState> Earlier, bool Reopened), T>> Staged(RhinoDoc doc, TState current, Seq<TState> earlier, bool reopened) {
        Prompt<Step> first = Prompt(current).Bind(static to => IO.pure(new Step(to) { Answered = true }));
        Prompt<Step> asked = first with { Mode = Mode || first.Mode };
        return from settings in Settings.Offered(IO.pure(new Step(Next.Loop<TState, T>(current))))
               from step in (asked with {
                   Routes = asked.Routes.Under(Routes.Bind(static value => IO.pure(new Step(Next.Done<TState, T>(value))))).Under(new() {
                       Rows = PromptOptions.Of(Properties(current), current, commit => Changed(current, commit).Map(static to => new Step(to)), Rows,
                               Some(() => Executed(current).Map(static to => new Step(to))))
                           + settings + earlier.Head.Map(prior => PromptRoute<Step>.Undo(IO.lift(() => new Step(Next.Loop<TState, T>(Rewind(current, prior))) { Back = true }))).ToSeq(),
                       Refusal = Some<Func<Error, IO<Step>>>(reason => asked.Scripted
                           ? IO.fail<Step>(reason) : Notice.Tell(reason.Message).Map(_ => new Step(Next.Loop<TState, T>(current)))),
                   }),
                   TransparentCommands = asked.TransparentCommands && TransparentCommands,
                   Reopened = reopened || asked.Reopened,
               }).Ask(doc)
               select step.To.IsDone ? Next.Done<(TState Current, Seq<TState> Earlier, bool Reopened), T>(step.To.Done)
                   : Next.Loop<(TState Current, Seq<TState> Earlier, bool Reopened), T>((step.To.Loop,
                       step.Back ? earlier.Tail : Returns(current, step.To.Loop, step.Answered) ? current.Cons(earlier) : earlier, step.Back || (reopened && !step.Answered)));
    }

    private bool Returns(TState from, TState to, bool answered)
        => Undoable.Map(rule => rule(from, to)).IfNone(() => answered && !EqualityComparer<TState>.Default.Equals(from, to));
}

public abstract record Request<TAnswer> {
    public abstract IO<T> Ask<T>(RhinoDoc doc, Prompt<T> prompt, Func<TAnswer, IO<T>> answered);
}

internal sealed record OptionRequest : Request<Unit> {
    public override IO<T> Ask<T>(RhinoDoc doc, Prompt<T> prompt, Func<Unit, IO<T>> answered) => prompt.Options(doc);
}

internal sealed record OpenedRequest<TAnswer>(Func<RhinoDoc, IO<Request<TAnswer>>> Open) : Request<TAnswer> {
    public override IO<T> Ask<T>(RhinoDoc doc, Prompt<T> prompt, Func<TAnswer, IO<T>> answered)
        => Open(doc).Asking(request => request.Ask(doc, prompt, answered));
}

internal sealed record PromptRoutes<T> {
    internal Option<(Option<string> Shown, IO<T> Then)> Enter { get; init; }
    internal Option<(HostEvent<Unit> Signal, IO<T> Then)> Change { get; init; }
    internal Option<Func<object, IO<T>>> Message { get; init; }
    internal Option<Func<Error, IO<T>>> Refusal { get; init; }
    internal Seq<PromptRoute<T>> Rows { get; init; }

    internal PromptRoutes<T> With(params Seq<PromptRoute<T>> routes)
        => this with { Rows = (Rows.Filter(held => held.Result is GetResult.Option || !routes.Exists(route => route.Result == held.Result)) + routes).Strict() };

    internal PromptRoutes<T> Under(PromptRoutes<T> others)
        => new() {
            Enter = Enter || others.Enter, Change = Change || others.Change, Message = Message || others.Message, Refusal = Refusal || others.Refusal,
            Rows = (Rows + others.Rows.Filter(row => row.Result is GetResult.Option || !Rows.Exists(held => held.Result == row.Result))).Strict(),
        };

    internal PromptRoutes<TOut> Bind<TOut>(Func<T, IO<TOut>> next)
        => new() {
            Enter = Enter.Map(enter => (enter.Shown, enter.Then.Bind(next))),
            Change = Change.Map(change => (change.Signal, change.Then.Bind(next))),
            Message = Message.Map<Func<object, IO<TOut>>>(then => message => then(message).Bind(next)),
            Refusal = Refusal.Map<Func<Error, IO<TOut>>>(then => error => then(error).Bind(next)),
            Rows = Rows.Map(row => new PromptRoute<TOut>(row.Result, (getter, options) => row.Open(getter, options).Map(held => (held.Option, held.Then.Bind(next))))),
        };
}

internal sealed record PromptRoute<T>(GetResult Result, Func<GetBaseClass, PromptOptions, IO<(int Option, IO<T> Then)>> Open) {
    internal static PromptRoute<T> Of(GetResult result, Action<GetBaseClass> enable, Func<GetBaseClass, RhinoDoc, IO<T>> read)
        => new(result, (getter, options) => IO.lift(() => {
            enable(getter);
            return (Option: 0, Then: read(getter, options.Document));
        }));

    internal static PromptRoute<T> Undo(IO<T> then) => Of(GetResult.Undo, static getter => getter.AcceptUndo(enable: true), (_, _) => then);
}

internal sealed class PromptWake(RhinoDoc doc) {
    private Action? _interrupt = doc.TimeoutActiveGet;
    private Option<Error> _failure;

    internal bool Signalled => _interrupt is null;
    internal IO<Unit> Changed => IO.lift(() => Interrupt(None));

    internal IO<Unit> Fail(Error error) => IO.lift(() => Interrupt(Some(error)));

    internal static IO<T> Wait<T>(RhinoDoc doc, Func<PromptWake, IO<T>> wait)
        => IO.env.Bind(scope => {
            PromptWake wake = new(OperatingSystem.IsMacOS() ? doc : RhinoDoc.ActiveDoc ?? doc);
            return IO.lift(() => scope.Token.Register(wake.Cancel)).Using(_ => IO.lift(() => wait(wake)).Flatten()
                .Bind(value => wake._failure.Match(Some: IO.fail<T>, None: () => IO.pure(value)))
                .Ensuring(IO.lift(() => ignore(Interlocked.Exchange(ref wake._interrupt, value: null)))));
        });

    private void Cancel() => ignore(MainLoop.Post(Fail(Errors.Cancelled)).RunSafe().IfFail(static error => Session.Failed(error)));

    private void Interrupt(Option<Error> reason)
        => Optional(Interlocked.Exchange(ref _interrupt, value: null)).Iter(end => {
            _failure = reason;
            end();
        });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Prompt {
    extension<T>(IO<T> opened) {
        internal IO<TOut> Asking<TOut>(Func<T, IO<TOut>> ask)
            => IO.env.Bind(parent => opened.Bind(ready => ask(ready).Scoped(Some(parent))).Bracket());
    }

    extension(PointRequest request) {
        public Request<(System.Drawing.Point At, Option<ViewFrame> View)> InWindow => new WindowPointRequest(request);
    }

    public static Prompt<TAnswer> Of<TAnswer>(string text, Request<TAnswer> request) => Of(text, request, static answer => IO.pure(answer));
    public static Prompt<T> Of<TAnswer, T>(string text, Request<TAnswer> request, Func<TAnswer, IO<T>> answered) => new Prompt<TAnswer, T>(text, request, answered);
    public static Prompt<T> Choose<T>(string text, IO<T> entered) => Of(text, new OptionRequest(), _ => entered).OnEnter(entered);

    public static Prompt<T> Choose<T>(string text, Seq<T> items, Func<T, string> named)
        => Choose(text, IO.fail<T>(Errors.Cancelled)).Offering(items.Map(item => (named(item), new Func<RhinoDoc, IO<T>>(_ => IO.pure(item)))));

    public static Stages<TState, T> Edit<TState, T>(string text, TState start, Func<TState, T> accepted) where TState : notnull
        => new(start, state => Choose(text, IO.pure(Next.Done<TState, T>(accepted(state)))));

    public static Request<TAnswer> Opened<TAnswer>(Func<RhinoDoc, IO<Request<TAnswer>>> open) => new OpenedRequest<TAnswer>(open);
}

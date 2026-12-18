using Microsoft.VisualStudio.Threading;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.Commands;

namespace Rasm.RhinoCommon.Commands;

// --- [TYPES] ---------------------------------------------------------------------------

public enum InvocationMode {
    Admit,
    Correlate,
}

public enum AdmissionLimit {
    AdmissionOnly,
    QueuedOutsideScriptRunner,
    MenuScriptQueued,
    ChainedMacro,
    InteractivePause,
    UnresolvedCommand,
    NoBeginObserved,
    RemainedActive,
}

// --- [MODELS] --------------------------------------------------------------------------

public closed record InvocationOutcome {
    public Fin<Result> RequireCompleted(object subject)
        => this switch {
            Completed { Result: var result } => result,
            Admitted { Limit: var limit } => Fault.Of(RhinoReason.Unfinished, (subject, limit)),
        };

    public sealed record Completed(Guid CommandId, uint DocumentSerial, Result Result) : InvocationOutcome;

    public sealed record Admitted(Option<Guid> CommandId, uint DocumentSerial, AdmissionLimit Limit) : InvocationOutcome;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class CommandInvocation {
    private static readonly AsyncSemaphore s_gate = new(1);
    private static readonly AsyncLocal<int> s_depth = new();

    public static IO<Unit> Admit(RhinoDoc doc, Macro macro, Option<string> display = default, bool echo = false)
        => IO.lift(() => macro.Admit()).Bind(text => IO.lift(() =>
            OpenDocument(doc).Bind(open => Submit(open, macro, text, display, echo))).OnMainThread);

    public static IO<Result> Execute(RhinoDoc doc, string commandName, bool scripted = false)
        => IO.lift(() => ScriptValue.Token(commandName)).Bind(name => Serialized((
            from open in IO.lift(() => OpenDocument(doc))
            let resolved = Conversions.Present(Command.LookupCommandId(name, searchForEnglishName: true))
            from runnable in IO.lift(() => Fault.Unless(
                !Command.InCommand() || resolved.Exists(static id => Command.GetCommandStyle(id).HasFlag(Style.Transparent)),
                RhinoReason.Unavailable, name))
            from result in RunDirect(open, open.RuntimeSerialNumber, name, scripted)
            select result).OnMainThread));

    public static IO<InvocationOutcome> Invoke(
        RhinoDoc doc, Macro macro, Option<string> display = default, bool echo = false, InvocationMode mode = InvocationMode.Correlate)
        => IO.lift(() => (Conversions.Known(mode), macro.Admit()).Apply(static (validMode, text) => (Mode: validMode, Text: text)).As())
            .Bind(checkedCall => checkedCall.Mode switch {
                InvocationMode.Admit => (
                    from open in IO.lift(() => OpenDocument(doc))
                    let serial = open.RuntimeSerialNumber
                    let resolved = Conversions.Present(Command.LookupCommandId(macro.Command, searchForEnglishName: true))
                    from accepted in IO.lift(() => Submit(open, macro, checkedCall.Text, display, echo))
                    let limit = LimitOf(macro, resolved, Command.InScriptRunnerCommand()).IfNone(AdmissionLimit.AdmissionOnly)
                    select (InvocationOutcome)new InvocationOutcome.Admitted(resolved, serial, limit)).OnMainThread,
                InvocationMode.Correlate => Serialized((
                    from open in IO.lift(() => OpenDocument(doc))
                    let serial = open.RuntimeSerialNumber
                    let resolved = Conversions.Present(Command.LookupCommandId(macro.Command, searchForEnglishName: true))
                    let route = RouteFor(macro, resolved)
                    from outcome in route switch {
                        Route.Direct { TargetId: var targetId } => RunDirect(open, serial, macro.Command, macro.Scripted)
                            .Map<InvocationOutcome>(result => new InvocationOutcome.Completed(targetId, serial, result)),
                        Route.Admitted { TargetId: var targetId, Limit: var limit } => IO.lift(() => Submit(open, macro, checkedCall.Text, display, echo))
                            .Map(_ => (InvocationOutcome)new InvocationOutcome.Admitted(targetId, serial, limit)),
                        Route.Observed { TargetId: var targetId } => (
                            from state in atomIO<Correlation>(new Correlation.Waiting())
                            from closing in DocumentEvents.Closing.In(open).Subscribe(_ => ignore(state.Swap(static held => held switch {
                                Correlation.Finished => held,
                                Correlation.Waiting or Correlation.Active or Correlation.Closed => new Correlation.Closed(),
                            })))
                            from events in ActiveCommands.Events.Subscribe(notice => {
                                if (notice.DocumentSerial != serial || notice.Id != targetId) return;
                                ignore(state.Swap(held => (held, notice.Phase) switch {
                                    (Correlation.Waiting, CommandPhase.Begun) => new Correlation.Active(1),
                                    (Correlation.Active { Depth: var depth }, CommandPhase.Begun) => new Correlation.Active(depth + 1),
                                    (Correlation.Active { Depth: 1 }, CommandPhase.Ended) => new Correlation.Finished(notice.Result.IfNone(Result.Failure)),
                                    (Correlation.Active { Depth: > 1 and var depth }, CommandPhase.Ended) => new Correlation.Active(depth - 1),
                                    (Correlation.Waiting, CommandPhase.Ended)
                                        or (Correlation.Active, CommandPhase.Ended)
                                        or (Correlation.Finished or Correlation.Closed, CommandPhase.Begun or CommandPhase.Ended) => held,
                                }));
                            })
                            from submitted in IO.lift(() => SubmitRaw(open, macro, checkedCall.Text, display, echo))
                            from result in IO.lift(Fin<InvocationOutcome> () => (submitted, state.Value) switch {
                                (true or false, Correlation.Closed) => Fault.Of(RhinoReason.Unavailable, serial),
                                (false, Correlation.Waiting or Correlation.Active or Correlation.Finished) => Fault.Of(RhinoReason.Declined, macro.Command),
                                (true, Correlation.Finished { Result: var ended }) => new InvocationOutcome.Completed(targetId, serial, ended),
                                (true, Correlation.Active) => new InvocationOutcome.Admitted(Some(targetId), serial, AdmissionLimit.RemainedActive),
                                (true, Correlation.Waiting) => new InvocationOutcome.Admitted(Some(targetId), serial, AdmissionLimit.NoBeginObserved),
                            })
                            select result).Bracket(),
                    }
                    select outcome).OnMainThread),
            });

    private static Route RouteFor(Macro macro, Option<Guid> resolved) {
        Option<Guid> direct = macro.Steps.IsEmpty && macro.Then.IsNone && !macro.FromMenu && macro.Entry != MacroEntry.Nested
            ? resolved.Filter(id => !Command.InCommand() || (macro.Entry != MacroEntry.Cancelling && Command.GetCommandStyle(id).HasFlag(Style.Transparent)))
            : None;
        return direct.Match(
            Some: static targetId => (Route)new Route.Direct(targetId),
            None: () => LimitOf(macro, resolved, Command.InScriptRunnerCommand()).Match<Route>(
                Some: limit => new Route.Admitted(resolved, limit),
                None: () => resolved.Match<Route>(
                    Some: static targetId => new Route.Observed(targetId),
                    None: static () => new Route.Admitted(None, AdmissionLimit.UnresolvedCommand))));
    }

    private static IO<Result> RunDirect(RhinoDoc open, uint serial, string name, bool scripted)
        => (from closed in atomIO(value: false)
            from watching in DocumentEvents.Closing.In(open).Subscribe(_ => ignore(closed.Swap(static _ => true)))
            from result in IO.lift(() => Guarded(() => RhinoApp.ExecuteCommand(open, (scripted ? "_-" : "_") + name), name))
            from alive in IO.lift(() => Fault.Unless(!closed.Value, RhinoReason.Unavailable, serial))
            select result).Bracket();

    private static Option<AdmissionLimit> LimitOf(Macro macro, Option<Guid> resolved, bool inScriptRunner)
        => macro.FromMenu ? Some(AdmissionLimit.MenuScriptQueued)
            : macro.Then.IsSome ? Some(AdmissionLimit.ChainedMacro)
            : macro.Steps.Exists(static step => step is MacroStep.Pause) ? Some(AdmissionLimit.InteractivePause)
            : resolved.IsNone ? Some(AdmissionLimit.UnresolvedCommand)
            : !inScriptRunner ? Some(AdmissionLimit.QueuedOutsideScriptRunner)
            : None;

    private static Fin<RhinoDoc> OpenDocument(RhinoDoc doc) {
        uint serial = doc.RuntimeSerialNumber;
        return from open in Conversions.Required(RhinoDoc.FromRuntimeSerialNumber(serial), subject: serial)
               from live in Fault.Unless(!open.IsClosing, RhinoReason.Unavailable, serial)
               from interactive in Fault.Unless(!open.IsHeadless, RhinoReason.Unsupported, serial)
               select open;
    }

    private static Fin<Unit> Submit(RhinoDoc open, Macro macro, string text, Option<string> display, bool echo)
        => SubmitRaw(open, macro, text, display, echo).Bind(accepted => Fault.Unless(accepted, RhinoReason.Declined, macro.Command));

    private static Fin<bool> SubmitRaw(RhinoDoc open, Macro macro, string text, Option<string> display, bool echo) {
        uint serial = open.RuntimeSerialNumber;
        return macro.FromMenu
            ? Fault.Unless(serial == RhinoDoc.ActiveDoc?.RuntimeSerialNumber, RhinoReason.Mismatched, serial)
                .Bind(_ => Guarded(() => RhinoApp.RunMenuScript(text), macro.Command))
            : Fault.Unless(!Command.InCommand() || Command.InScriptRunnerCommand(), RhinoReason.Unavailable, macro.Command)
                .Bind(_ => Guarded(() => RhinoApp.RunScript(serial, text, Conversions.Unset(display), echo), macro.Command));
    }

    private static Fin<T> Guarded<T>(Func<T> call, string subject) {
        try {
            return call();
        } catch (ApplicationException raised) {
            return Fault.Of(RhinoReason.Unavailable, subject, inner: Error.New(raised));
        }
    }

    private static IO<T> Serialized<T>(IO<T> work)
        => IO.lift(static () => s_depth.Value > 0).Bind(nested => nested
            ? Nested(work)
            : use(IO.liftAsync(static environment => s_gate.EnterAsync(environment.Token))).Bind(_ => Nested(work)).Bracket());

    private static IO<T> Nested<T>(IO<T> work)
        => IO.liftVAsync(environment => {
            int prior = s_depth.Value;
            s_depth.Value = prior + 1;
            try {
                return work.RunAsync(environment);
            } finally {
                s_depth.Value = prior;
            }
        });

    private closed record Route {
        public sealed record Direct(Guid TargetId) : Route;

        public sealed record Observed(Guid TargetId) : Route;

        public sealed record Admitted(Option<Guid> TargetId, AdmissionLimit Limit) : Route;
    }

    private closed record Correlation {
        public sealed record Waiting : Correlation;

        public sealed record Active(int Depth) : Correlation;

        public sealed record Finished(Result Result) : Correlation;

        public sealed record Closed : Correlation;
    }
}

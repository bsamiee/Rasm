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
            from open in OpenDocument(doc)
            from accepted in Submit(open, macro, text, display, echo)
            select unit).OnMainThread);

    public static IO<Result> Execute(RhinoDoc doc, string commandName, bool scripted = false)
        => IO.lift(() => ScriptValue.Token(commandName)).Bind(name => Serialized((
            from open in IO.lift(() => OpenDocument(doc))
            let serial = open.RuntimeSerialNumber
            let resolved = Conversions.Present(Command.LookupCommandId(name, searchForEnglishName: true))
            from runnable in IO.lift(() => Fault.Unless(
                !Command.InCommand() || resolved.Exists(static id => Command.GetCommandStyle(id).HasFlag(Style.Transparent)),
                RhinoReason.Unavailable, name))
            from closed in atomIO(value: false)
            from watching in DocumentEvents.Closing.In(open).Subscribe(_ => ignore(closed.Swap(static _ => true)))
            from result in IO.lift(() => ExecuteCommand(open, (scripted ? "_-" : "_") + name, name))
            from alive in IO.lift(() => Fault.Unless(!closed.Value, RhinoReason.Unavailable, serial))
            select result).Bracket().OnMainThread));

    public static IO<InvocationOutcome> Invoke(
        RhinoDoc doc, Macro macro, Option<string> display = default, bool echo = false, InvocationMode mode = InvocationMode.Correlate)
        => (from validMode in IO.lift(() => Conversions.Known(mode))
            from text in IO.lift(() => macro.Admit())
            from outcome in validMode switch {
                InvocationMode.Admit => (
                    from open in IO.lift(() => OpenDocument(doc))
                    let serial = open.RuntimeSerialNumber
                    let resolved = Conversions.Present(Command.LookupCommandId(macro.Command, searchForEnglishName: true))
                    from accepted in IO.lift(() => Submit(open, macro, text, display, echo))
                    let limit = LimitOf(macro, resolved, inScriptRunner: Command.InScriptRunnerCommand())
                        .IfNone(AdmissionLimit.QueuedOutsideScriptRunner)
                    select (InvocationOutcome)new InvocationOutcome.Admitted(resolved, serial, limit)).OnMainThread,
                InvocationMode.Correlate => Serialized(Correlated(doc, macro, text, display, echo)),
            }
            select outcome);

    private static IO<InvocationOutcome> Correlated(RhinoDoc doc, Macro macro, string text, Option<string> display, bool echo)
        => (from open in IO.lift(() => OpenDocument(doc))
            let serial = open.RuntimeSerialNumber
            let resolved = Conversions.Present(Command.LookupCommandId(macro.Command, searchForEnglishName: true))
            let direct = macro.Steps.IsEmpty && macro.Then.IsNone && !macro.FromMenu && macro.Entry != MacroEntry.Nested
                && resolved.Exists(id => !Command.InCommand() || (macro.Entry != MacroEntry.Cancelling && Command.GetCommandStyle(id).HasFlag(Style.Transparent)))
            from outcome in (direct, resolved) switch {
                (true, var target) when target.Match(Some: static _ => true, None: static () => false) =>
                    target.Match(
                        Some: targetId => Direct(open, serial, targetId, macro),
                        None: () => IO.fail<InvocationOutcome>(Fault.Of(RhinoReason.Missing, macro.Command))),
                _ => LimitOf(macro, resolved, Command.InScriptRunnerCommand()).Match(
                    Some: limit => IO.lift(() => Submit(open, macro, text, display, echo))
                        .Map(_ => (InvocationOutcome)new InvocationOutcome.Admitted(resolved, serial, limit)),
                    None: () => resolved.Match(
                        Some: targetId => Observed(open, serial, targetId, macro, text, display, echo),
                        None: () => IO.lift(() => Submit(open, macro, text, display, echo))
                            .Map(_ => (InvocationOutcome)new InvocationOutcome.Admitted(None, serial, AdmissionLimit.UnresolvedCommand)))),
            }
            select outcome).OnMainThread;

    private static IO<InvocationOutcome> Direct(RhinoDoc open, uint serial, Guid targetId, Macro macro)
        => (from closed in atomIO(value: false)
            from watching in DocumentEvents.Closing.In(open).Subscribe(_ => ignore(closed.Swap(static _ => true)))
            from result in IO.lift(() => ExecuteCommand(open, (macro.Scripted ? "_-" : "_") + macro.Command, macro.Command))
            from alive in IO.lift(() => Fault.Unless(!closed.Value, RhinoReason.Unavailable, serial))
            select (InvocationOutcome)new InvocationOutcome.Completed(targetId, serial, result)).Bracket();

    private static IO<InvocationOutcome> Observed(
        RhinoDoc open, uint serial, Guid targetId, Macro macro, string text, Option<string> display, bool echo)
        => (from state in atomIO<Correlation>(new Correlation.Waiting())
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
                    _ => held,
                }));
            })
            from submitted in IO.lift(() => SubmitRaw(open, macro, text, display, echo))
            from result in IO.lift(() => (submitted, state.Value) switch {
                (_, Correlation.Closed) => Fault.Of(RhinoReason.Unavailable, serial),
                (false, _) => Fault.Of(RhinoReason.Declined, macro.Command),
                (true, Correlation.Finished { Result: var ended }) => Fin.Succ<InvocationOutcome>(new InvocationOutcome.Completed(targetId, serial, ended)),
                (true, Correlation.Active) => Fin.Succ<InvocationOutcome>(new InvocationOutcome.Admitted(Some(targetId), serial, AdmissionLimit.RemainedActive)),
                (true, Correlation.Waiting) => Fin.Succ<InvocationOutcome>(new InvocationOutcome.Admitted(Some(targetId), serial, AdmissionLimit.NoBeginObserved)),
            })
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
                .Bind(_ => RunGuarded(() => RhinoApp.RunMenuScript(text), macro.Command))
            : Fault.Unless(!Command.InCommand() || Command.InScriptRunnerCommand(), RhinoReason.Unavailable, macro.Command)
                .Bind(_ => RunGuarded(() => RhinoApp.RunScript(serial, text, Conversions.Unset(display), echo), macro.Command));
    }

    private static Fin<Result> ExecuteCommand(RhinoDoc open, string commandName, string subject) {
        try {
            return RhinoApp.ExecuteCommand(open, commandName);
        } catch (ApplicationException raised) {
            return Fault.Of(RhinoReason.Unavailable, subject, inner: Error.New(raised));
        }
    }

    private static Fin<bool> RunGuarded(Func<bool> call, string subject) {
        try {
            return call();
        } catch (ApplicationException raised) {
            return Fault.Of(RhinoReason.Unavailable, subject, inner: Error.New(raised));
        }
    }

    private static IO<T> Serialized<T>(IO<T> work)
        => IO.lift(static () => s_depth.Value > 0).Bind(nested => nested
            ? Nested(work)
            : (from entered in use(IO.liftAsync(static environment => s_gate.EnterAsync(environment.Token)))
               from result in Nested(work)
               select result).Bracket());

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

    private closed record Correlation {
        public sealed record Waiting : Correlation;

        public sealed record Active(int Depth) : Correlation;

        public sealed record Finished(Result Result) : Correlation;

        public sealed record Closed : Correlation;
    }
}

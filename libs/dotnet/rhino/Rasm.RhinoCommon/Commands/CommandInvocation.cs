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
    private static readonly System.Threading.AsyncLocal<int> s_depth = new();

    public static IO<Unit> Admit(RhinoDoc doc, Macro macro, Option<string> display = default, bool echo = false)
        => Invoke(doc, macro, display, echo, InvocationMode.Admit).Map(unit);

    public static IO<Result> Execute(RhinoDoc doc, string commandName, bool scripted = false)
        => IO.lift(() => ScriptValue.Token(commandName)).Bind(name => Serialized(
            from open in OpenDocument(doc)
            let resolved = Conversions.Present(Command.LookupCommandId(name, searchForEnglishName: true))
            from runnable in IO.lift(() => Fault.Unless(
                !Command.InCommand() || resolved.Exists(static id => Command.GetCommandStyle(id).HasFlag(Style.Transparent)),
                RhinoReason.Unavailable, name))
            from result in RunDirect(open, name, scripted)
            select result));

    public static IO<InvocationOutcome> Invoke(
        RhinoDoc doc, Macro macro, Option<string> display = default, bool echo = false, InvocationMode mode = InvocationMode.Correlate)
        => IO.lift(() => (Conversions.Known(mode), macro.Admit()).Apply(static (validMode, text) => (Mode: validMode, Text: text)).As())
            .Bind(call => {
                IO<InvocationOutcome> run = OpenDocument(doc).Bind(open => {
                    uint serial = open.RuntimeSerialNumber;
                    Option<Guid> target = Conversions.Present(Command.LookupCommandId(macro.Command, searchForEnglishName: true));
                    IO<bool> submit = IO.lift(() => Submit(open, macro, call.Text, display, echo));
                    IO<InvocationOutcome> Admitted(AdmissionLimit limit)
                        => submit.Bind(accepted => IO.lift(Fault.Unless(accepted, RhinoReason.Declined, macro.Command)))
                            .Map<InvocationOutcome>(_ => new InvocationOutcome.Admitted(target, serial, limit));
                    return call.Mode switch {
                        InvocationMode.Admit => Admitted(AdmissionLimit.AdmissionOnly),
                        InvocationMode.Correlate => (target.ToNullable(), macro switch {
                            { FromMenu: true } => AdmissionLimit.MenuScriptQueued,
                            { Then.IsSome: true } => AdmissionLimit.ChainedMacro,
                            _ when macro.Steps.Exists(static step => step is MacroStep.Pause) => AdmissionLimit.InteractivePause,
                            _ when target.IsNone => AdmissionLimit.UnresolvedCommand,
                            _ when !Command.InScriptRunnerCommand() => AdmissionLimit.QueuedOutsideScriptRunner,
                            _ => (AdmissionLimit?)null,
                        }) switch {
                            (Guid id, _) when macro.Steps.IsEmpty && macro.Then.IsNone && !macro.FromMenu && macro.Entry != MacroEntry.Nested
                                && display.IsNone && !echo && (!Command.InCommand() || (macro.Entry != MacroEntry.Cancelling && Command.GetCommandStyle(id).HasFlag(Style.Transparent)))
                                => RunDirect(open, macro.Command, macro.Scripted).Map<InvocationOutcome>(result => new InvocationOutcome.Completed(id, serial, result)),
                            (Guid id, null) => Observed(open, id, macro.Command, submit),
                            (_, AdmissionLimit limit) => Admitted(limit),
                            (null, null) => Admitted(AdmissionLimit.UnresolvedCommand),
                        },
                    };
                });
                return call.Mode switch {
                    InvocationMode.Admit => run.OnMainThread,
                    InvocationMode.Correlate => Serialized(run),
                };
            });

    private static IO<InvocationOutcome> Observed(RhinoDoc open, Guid id, string name, IO<bool> submit)
        => (from state in atomIO<Correlation>(new Correlation.Tracking(0))
            let serial = open.RuntimeSerialNumber
            from closing in DocumentEvents.Closing.In(open).Subscribe(_ => ignore(state.Swap(static held => held is Correlation.Finished ? held : new Correlation.Closed())))
            from events in ActiveCommands.Events.In(open).Choose(notice => Conversions.Present(notice.Id == id, notice)).Subscribe(notice =>
                ignore(state.Swap(held => (held, notice.Phase) switch {
                    (Correlation.Tracking { Depth: var depth }, CommandPhase.Begun) => new Correlation.Tracking(depth + 1),
                    (Correlation.Tracking { Depth: 1 }, CommandPhase.Ended) => new Correlation.Finished(notice.Result.IfNone(Result.Failure)),
                    (Correlation.Tracking { Depth: > 1 and var depth }, CommandPhase.Ended) => new Correlation.Tracking(depth - 1),
                    (Correlation.Tracking { Depth: <= 0 }, CommandPhase.Ended) => held,
                    (Correlation.Finished or Correlation.Closed, CommandPhase.Begun or CommandPhase.Ended) => held,
                })))
            from submitted in submit
            from result in IO.lift<InvocationOutcome>((state.Value, submitted) switch {
                (Correlation.Closed, _) => Fault.Of(RhinoReason.Unavailable, serial),
                (Correlation.Tracking or Correlation.Finished, false) => Fault.Of(RhinoReason.Declined, name),
                (Correlation.Finished { Result: var ended }, true) => new InvocationOutcome.Completed(id, serial, ended),
                (Correlation.Tracking { Depth: var depth }, true) => new InvocationOutcome.Admitted(
                    Some(id), serial, depth > 0 ? AdmissionLimit.RemainedActive : AdmissionLimit.NoBeginObserved),
            })
            select result).Bracket();

    private static IO<Result> RunDirect(RhinoDoc open, string name, bool scripted)
        => (from closed in atomIO(value: false)
            let serial = open.RuntimeSerialNumber
            from watching in DocumentEvents.Closing.In(open).Subscribe(_ => ignore(closed.Swap(static _ => true)))
            from result in IO.lift(() => Guarded(() => RhinoApp.ExecuteCommand(open, (scripted ? "_-" : "_") + name), name))
            from alive in IO.lift(() => Fault.Unless(!closed.Value, RhinoReason.Unavailable, serial))
            select result).Bracket();

    internal static IO<RhinoDoc> OpenDocument(RhinoDoc doc, bool includeHeadless = false)
        => IO.lift(() => {
            uint serial = doc.RuntimeSerialNumber;
            return from open in Conversions.Present(serial).Bind(static id => Optional(RhinoDoc.FromRuntimeSerialNumber(id)))
                       .ToFin(Fault.Of(RhinoReason.Missing, serial))
                   from live in Fault.Unless(!open.IsClosing, RhinoReason.Unavailable, serial)
                   from interactive in Fault.Unless(includeHeadless || !open.IsHeadless, RhinoReason.Unsupported, serial)
                   select open;
        }).OnMainThread;

    private static Fin<bool> Submit(RhinoDoc open, Macro macro, string text, Option<string> display, bool echo) {
        uint serial = open.RuntimeSerialNumber;
        return macro.FromMenu
            ? Fault.Unless(serial == RhinoDoc.ActiveDoc?.RuntimeSerialNumber, RhinoReason.Mismatched, serial)
                .Bind(_ => Guarded(() => RhinoApp.RunMenuScript(text), macro.Command))
            : Fault.Unless(!Command.InCommand() || Command.InScriptRunnerCommand(), RhinoReason.Unavailable, macro.Command)
                .Bind(_ => Guarded(() => RhinoApp.RunScript(serial, text, Conversions.Unset(display), echo), macro.Command));
    }

    internal static Fin<T> Guarded<T>(Func<T> call, object subject)
        => Try.lift(call).Run().MapFail(error => error.HasException<ApplicationException>() ? Fault.Of(RhinoReason.Unavailable, subject, inner: error) : error);

    private static IO<T> Serialized<T>(IO<T> work)
        => IO.lift(static () => s_depth.Value > 0).Bind(nested => nested
            ? Nested(work)
            : Scopes.Acquired(IO.liftAsync(static environment => s_gate.EnterAsync(environment.Token)))
                .Bind(_ => Nested(work.OnMainThread))
                .Bracket()).OnMainThread;

    private static IO<T> Nested<T>(IO<T> work)
        => IO.liftVAsync(async environment => {
            int prior = s_depth.Value;
            s_depth.Value = prior + 1;
            try {
                return await work.RunAsync(environment).ConfigureAwait(false);
            } finally {
                s_depth.Value = prior;
            }
        });

    private closed record Correlation {
        public sealed record Tracking(int Depth) : Correlation;

        public sealed record Finished(Result Result) : Correlation;

        public sealed record Closed : Correlation;
    }
}

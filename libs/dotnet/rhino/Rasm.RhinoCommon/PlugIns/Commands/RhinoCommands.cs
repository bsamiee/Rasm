using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Events;
using Rhino;
using Rhino.Commands;
using Rhino.Input;
using Rhino.UI;

namespace Rasm.RhinoCommon.PlugIns.Commands;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class RhinoCommands {
    internal static IO<RhinoDoc> OpenDocument(RhinoDoc doc, bool includeHeadless = false)
        => IO.lift(() => {
            uint serial = doc.RuntimeSerialNumber;
            return from open in Conversions.Document(serial).ToFin(Fault.Of(RhinoReason.Missing, serial))
                   from live in Fault.Unless(!open.IsClosing, RhinoReason.Unavailable, serial)
                   from interactive in Fault.Unless(includeHeadless || !open.IsHeadless, RhinoReason.Unsupported, serial)
                   select open;
        }).OnMainThread;

    internal static Fin<T> Guarded<T>(Func<T> call, object subject)
        => Try.lift(call).Run().MapFail(error => error.HasException<ApplicationException>() ? Fault.Of(RhinoReason.Unavailable, subject, inner: error) : error);

    // --- [ACTIVITY]

    internal static bool IsIdle(RhinoDoc doc) => !doc.IsClosing && !doc.IsCommandRunning && !doc.InGet;

    public static IO<Option<GetterKind>> Waiting(RhinoDoc doc)
        => IO.lift(() => doc switch {
            { InGet: false } => Option<GetterKind>.None,
            { InGetObject: true } => Some(GetterKind.GetObject),
            { InGetPoint: true } => Some(GetterKind.GetPoint),
            { InGetString: true } => Some(GetterKind.GetString),
            { InGetNumber: true } => Some(GetterKind.GetNumber),
            { InGetOption: true } => Some(GetterKind.GetOption),
            { InGetColor: true } => Some(GetterKind.GetColor),
            _ => Some(GetterKind.Other),
        }).OnMainThread;

    public static DocumentEvent<CommandObservation> Observed { get; } = CommandObservation.Recorded
        .PerTurn().Choose(static rows => toSeq(rows.OrderBy(static row => row.EventSequence)).Strict())
        .Documented(static row => Conversions.Present(row.DocumentSerialNumber));

    public static DocumentEvent<CommandEvent> Began { get; } = CommandEvent.Of(static h => Command.BeginCommand += h, static h => Command.BeginCommand -= h);

    public static DocumentEvent<CommandEvent> Ended { get; } = CommandEvent.Of(static h => Command.EndCommand += h, static h => Command.EndCommand -= h);

    // --- [PROMPT]

    public static HostEvent<PromptState> Prompted { get; } =
        HostEvent.Of<CommandPromptChangedEventArgs>(static handler => RhinoApp.CommandPromptChanged += handler, static handler => RhinoApp.CommandPromptChanged -= handler)
            .Choose(static args => Some(new PromptState(args.Prompt, args.PromptDefault, Conversions.Rows(args.Options).Map(PromptOption.Read).Strict())));

    // --- [PROXIES]

    public static IO<Unit> RunProxyCommand(RhinoDoc doc, IO<Unit> body)
        => OpenDocument(doc, includeHeadless: true).Bind(open => open.IsCommandRunning ? body
            : Session.SerializedCommand(OpenDocument(open).Bind(live => live.IsCommandRunning ? body : ExecuteProxy(live, body)))).OnMainThread;

    private static IO<Unit> ExecuteProxy(RhinoDoc open, IO<Unit> body)
        => IO.lift(Fin<Unit> (EnvIO environment) => {
            Fin<Unit> answer = Fault.Of(RhinoReason.Unfinished, open.RuntimeSerialNumber);
            return Guarded(() => {
                Command.RunProxyCommand((_, _, _) => {
                    answer = Session.Run(body.Scoped(Some(environment)));
                    return answer.ToResult().IfFail(Result.Failure);
                }, open, data: null);
                return answer;
            }, open.RuntimeSerialNumber).Bind(static result => result);
        });

    // --- [MACROS]

    internal static IO<Unit> RunFromMenu(RhinoDoc open, string text)
        => IO.lift(() => Fault.Unless(open.RuntimeSerialNumber == RhinoDoc.ActiveDoc?.RuntimeSerialNumber, RhinoReason.Mismatched, open.RuntimeSerialNumber)
            .Bind(_ => Guarded(() => RhinoApp.RunMenuScript(text), text))
            .Bind(accepted => Fault.Unless(accepted, RhinoReason.Declined, text))).OnMainThread;

    internal static IO<Result> Completed(RhinoDoc doc, Macro macro, Option<string> display, bool echo)
        => IO.lift(() => macro.Script).Bind(script => Session.SerializedCommand(OpenDocument(doc).Bind(open => Completed(open, macro, script, display, echo))));

    private static IO<Result> Completed(RhinoDoc open, Macro macro, (string Text, Seq<string> Commands) script, Option<string> display, bool echo) {
        uint serial = open.RuntimeSerialNumber;
        bool direct = macro.Steps.IsEmpty && macro.Then.IsNone && macro.Entry != MacroEntry.Nested && display.IsNone && !echo
            && Conversions.Present(Command.LookupCommandId(macro.Command, searchForEnglishName: true)).Exists(id =>
                !open.IsCommandRunning || (macro.Entry != MacroEntry.Cancelling && Command.GetCommandStyle(id).HasFlag(Style.Transparent)));
        IO<Result> run = direct
            ? IO.lift(() => Guarded(() => RhinoApp.ExecuteCommand(open, script.Text[macro.Entry.Prefix.Length..]), macro.Command))
            : Queued();
        return run.Bind(result => IO.lift(() => Fault.Unless(open.IsLive, RhinoReason.Unavailable, serial).Map(_ => result)).OnMainThread);

        IO<Result> Queued() {
            bool synchronous = open.IsCommandRunning;
            TaskCompletionSource<Fin<Result>> done = new(TaskCreationOptions.RunContinuationsAsynchronously);
            Atom<Invocation> current = Atom(new Invocation(script.Commands));
            void Advance(Func<Invocation, Invocation> next)
                => current.Swap(next).Answer.Iter(answer => ignore(done.TrySetResult(answer)));

            return (from ready in synchronous ? unitIO : Session.Waitable(macro.Command)
                    from observed in CommandObservation.Dispatch.Choose(row => Conversions.Present(row.DocumentSerialNumber == serial, row))
                        .Subscribe(row => Advance(held => held.Read(row, script.Text, macro.Entry)))
                    from begun in Began.In(open).Subscribe(row => Advance(held => held.Command(row.CommandId, None)))
                    from ended in Ended.In(open).Subscribe(row => Advance(held => held.Command(row.CommandId, Some(row.CommandResult))))
                    from closed in DocumentEvents.Closing.In(open).Subscribe(_ => ignore(done.TrySetResult(Fault.Of(RhinoReason.Unavailable, serial))))
                    from submitted in Calls.Script(open, script.Text, echo, display)
                    from answer in synchronous && !done.Task.IsCompleted
                        ? IO.lift(current.Value.Settled(script.Text))
                        : IO.liftAsync(environment => done.Task.WaitAsync(environment.Token)).Bind(IO.lift)
                    select answer).Bracket();
        }
    }

    private sealed record Invocation(Seq<string> Remaining, Option<uint> Script = default, Option<Guid> Running = default,
        int Depth = 0, bool Exhausted = false, Option<Fin<Result>> Answer = default) {
        internal Fin<Result> Settled(string text) => Exhausted && Remaining.IsEmpty && Running.IsNone ? Result.Success : Fault.Of(RhinoReason.Unfinished, text);

        internal Invocation Command(Guid id, Option<Result> end) => Running != Some(id) ? this : end.Match(
            Some: result => Depth switch {
                > 1 => this with { Depth = Depth - 1 },
                _ when result is Result.Success && (!Exhausted || !Remaining.IsEmpty) => this with { Running = None, Depth = 0 },
                _ => Finished(result),
            },
            None: () => this with { Depth = Depth + 1 });

        internal Invocation Read(CommandObservation row, string text, MacroEntry entry) => row.Value switch {
            CommandLineScriptStateChangedEventArgs { State: CommandLineScriptState.Queued } queued
                when Script.IsNone && (queued.Text.AsSpan().Trim().SequenceEqual(text)
                    || (entry == MacroEntry.Cancelling && queued.Text.AsSpan().Trim().SequenceEqual(text.AsSpan(entry.Prefix.Length)))) =>
                this with { Script = Conversions.Present(row.ScriptSerialNumber) },
            _ when Script.IsNone => this,
            GetPromptedEventArgs { ScriptPaused: false, ScriptInputAvailable: false, WaitDuration: 0 } when Depth <= 1 && Running == Some(row.CommandId) =>
                Finished(Fault.Of(RhinoReason.Unfinished, row.CommandEnglishName)),
            CommandLineReadyEventArgs => Finished(Settled(text)),
            _ when Script != Some(row.ScriptSerialNumber) => this,
            CommandLineScriptStateChangedEventArgs { State: CommandLineScriptState.Completed } => this with { Exhausted = true },
            CommandLineScriptStateChangedEventArgs { State: CommandLineScriptState.Discarded } discarded => Finished(discarded.Reason switch {
                CommandLineScriptReason.Cancel or CommandLineScriptReason.ModelessDialogCanceled => Result.Cancel,
                CommandLineScriptReason.UnknownCommand or CommandLineScriptReason.CommandNameOutsideGetter => Result.UnknownCommand,
                _ => Result.Failure,
            }),
            CommandNameResolvedEventArgs { Resolution: CommandNameResolution.Unknown } => Finished(Result.UnknownCommand),
            CommandNameResolvedEventArgs command when Running.IsNone && Remaining.Head.Exists(name => StringComparer.OrdinalIgnoreCase.Equals(name, command.Name)) =>
                command.Resolution switch {
                    CommandNameResolution.Command or CommandNameResolution.CommandFromDemandLoadedPlugIn or CommandNameResolution.EnglishNameFallback =>
                        this with { Running = Conversions.Present(command.ResolvedCommandId), Remaining = Remaining.Tail },
                    _ => Finished(Result.Failure),
                },
            GetPromptedEventArgs or CompletedGet or CommandLineTokenProcessedEventArgs or CommandNameResolvedEventArgs
                or CommandLineScriptStateChangedEventArgs or CommandLineTokensDiscardedEventArgs or null => this,
        };

        private Invocation Finished(Fin<Result> answer) => this with { Answer = Some(answer) };
    }
}

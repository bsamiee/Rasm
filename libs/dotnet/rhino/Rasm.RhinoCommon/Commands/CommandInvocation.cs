using Microsoft.VisualStudio.Threading;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.Commands;

namespace Rasm.RhinoCommon.Commands;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class CommandInvocation {
    private static readonly AsyncSemaphore s_gate = new(1);
    private static readonly System.Threading.AsyncLocal<int> s_depth = new();

    internal static IO<Unit> RunFromMenu(RhinoDoc open, string text)
        => IO.lift(() => Fault.Unless(open.RuntimeSerialNumber == RhinoDoc.ActiveDoc?.RuntimeSerialNumber, RhinoReason.Mismatched, open.RuntimeSerialNumber)
            .Bind(_ => Guarded(() => RhinoApp.RunMenuScript(text), text))
            .Bind(accepted => Fault.Unless(accepted, RhinoReason.Declined, text))).OnMainThread;

    internal static IO<Result> Completed(RhinoDoc doc, Macro macro, Option<string> display, bool echo)
        => IO.lift(() => macro.Text).Bind(text => Serialized(OpenDocument(doc).Bind(open => Completed(open, macro, Calls.Script(open, text, echo, display),
            plain: macro.Steps.IsEmpty && macro.Then.IsNone && macro.Entry != MacroEntry.Nested && display.IsNone && !echo))));

    private static IO<Result> Completed(RhinoDoc open, Macro macro, IO<Unit> submit, bool plain) {
        Option<Guid> target = Conversions.Present(Command.LookupCommandId(macro.Command, searchForEnglishName: true));
        bool waits = macro.Then.IsSome || macro.Steps.Exists(static step => step == MacroStep.Pause || step == MacroStep.MultiPause) || !Command.InScriptRunnerCommand();
        IO<Result> Unseen(RhinoReason reason) => submit >> IO.fail<Result>(Fault.Of(reason, macro.Command));
        return target.ToNullable() switch {
            Guid id when plain && (!Command.InCommand() || (macro.Entry != MacroEntry.Cancelling && Command.GetCommandStyle(id).HasFlag(Style.Transparent)))
                => RunDirect(open, macro.Command, macro.Scripted),
            null => Unseen(RhinoReason.Unknown),
            Guid when waits => Unseen(RhinoReason.Unfinished),
            Guid id => Observed(open, id, macro.Command, submit),
        };
    }

    private static IO<Result> Observed(RhinoDoc open, Guid id, string name, IO<Unit> submit)
        => (from state in atomIO<Correlation>(new Correlation.Tracking(0))
            from closing in DocumentEvents.Closing.In(open).Subscribe(_ => ignore(state.Swap(static held => held is Correlation.Finished ? held : new Correlation.Closed())))
            from began in RhinoCommands.Began.In(open).Subscribe(args => ignore(state.Swap(held => held is Correlation.Tracking { Depth: var depth } && args.CommandId == id
                ? new Correlation.Tracking(depth + 1) : held)))
            from ended in RhinoCommands.Ended.In(open).Subscribe(args => ignore(state.Swap(held => (args.CommandId == id, held) switch {
                (true, Correlation.Tracking { Depth: 1 }) => new Correlation.Finished(args.CommandResult),
                (true, Correlation.Tracking { Depth: > 1 and var depth }) => new Correlation.Tracking(depth - 1),
                _ => held,
            })))
            from submitted in submit | @catch(_ => state.Value is Correlation.Closed, static _ => unitIO)
            from result in IO.lift(Fin<Result> () => state.Value switch {
                Correlation.Closed => Fault.Of(RhinoReason.Unavailable, open.RuntimeSerialNumber),
                Correlation.Finished { Result: var result } => result,
                Correlation.Tracking => Fault.Of(RhinoReason.Unfinished, name),
            })
            select result).Bracket();

    private closed record Correlation {
        public sealed record Tracking(int Depth) : Correlation;

        public sealed record Finished(Result Result) : Correlation;

        public sealed record Closed : Correlation;
    }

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
}

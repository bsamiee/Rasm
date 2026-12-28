using System.ComponentModel;
using Microsoft.VisualStudio.Threading;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino;
using Rhino.Commands;
using Rhino.Input.Custom;
using Rhino.UI;

namespace Rasm.RhinoCommon.Commands;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record PromptOption(int Index, CommandLineOptionType Kind, LocalizeStringPair Name) {
    public Option<string> Text { get; init; }
    public Option<double> Number { get; init; }
    public Seq<LocalizeStringPair> Choices { get; init; }
    public Option<int> Chosen { get; init; }
}

public sealed record PromptState(string Text, string Default, Seq<PromptOption> Options);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class RhinoCommands {
    private static readonly AsyncSemaphore s_gate = new(1);
    private static readonly System.Threading.AsyncLocal<int> s_depth = new();

    // --- [ACTIVITY]

    public static DocumentEvent<CommandEventArgs> Began { get; } =
        HostEvent.Of<CommandEventArgs>(static handler => Command.BeginCommand += handler, static handler => Command.BeginCommand -= handler)
            .Documented(static args => Conversions.Present(args.DocumentRuntimeSerialNumber));

    public static DocumentEvent<CommandEventArgs> Ended { get; } =
        HostEvent.Of<CommandEventArgs>(static handler => Command.EndCommand += handler, static handler => Command.EndCommand -= handler)
            .Documented(static args => Conversions.Present(args.DocumentRuntimeSerialNumber));

    // --- [PROMPT]

    public static HostEvent<PromptState> Prompted { get; } =
        HostEvent.Of<CommandPromptChangedEventArgs>(static handler => RhinoApp.CommandPromptChanged += handler, static handler => RhinoApp.CommandPromptChanged -= handler)
            .Choose(static args => Some(new PromptState(args.Prompt, args.PromptDefault, Conversions.Rows(args.Options).Map(Read).Strict())));

    private static PromptOption Read(CommandLineOption option) {
        PromptOption read = new(option.Index, option.OptionType, new LocalizeStringPair(option.EnglishName, option.LocalName));
        return read.Kind switch {
            CommandLineOptionType.Simple or CommandLineOptionType.Color or CommandLineOptionType.Hidden => read with { Text = Conversions.Present(option.StringOptionValue) },
            CommandLineOptionType.Number => read with { Number = Conversions.Present(option.CurrentNumericValue) },
            CommandLineOptionType.Toggle => read with { Choices = Toggled(), Chosen = Optional(option.CurrentToggleValue).Map(static on => on ? 1 : 0) },
            CommandLineOptionType.List => read with { Choices = Listed(), Chosen = Conversions.Present(option.CurrentListOptionIndex) },
        };

        Seq<LocalizeStringPair> Toggled() {
            option.ToggleValues(english: true, out string englishOff, out string englishOn);
            option.ToggleValues(english: false, out string localOff, out string localOn);
            return [new(englishOff, localOff), new(englishOn, localOn)];
        }

        Seq<LocalizeStringPair> Listed() {
            Seq<string> local = Conversions.Rows(option.ListOptions(english: false));
            return Conversions.Rows(option.ListOptions(english: true)).Map((word, index) => new LocalizeStringPair(word, local.At(index).IfNone(word))).Strict();
        }
    }

    // --- [PROXIES]

    public static IO<Unit> RunProxyCommand(RhinoDoc doc, IO<Unit> body)
        => IO.lift(Command.InCommand).Bind(running => running ? body
            : Serialized(IO.lift(Command.InCommand).Bind(begun => begun ? body : ExecuteProxy(doc, body)))).OnMainThread;

    private static IO<Unit> ExecuteProxy(RhinoDoc doc, IO<Unit> body)
        => OpenDocument(doc).Bind(open => IO.lift(Fin<Unit> (EnvIO environment) => {
            Fin<Unit> answer = Fault.Of(RhinoReason.Unfinished, open.RuntimeSerialNumber);
            return Guarded(() => {
                Command.RunProxyCommand((_, _, _) => {
                    answer = Session.Run(body.Scoped(Some(environment)));
                    return answer.ToResult().IfFail(Result.Failure);
                }, open, data: null);
                return answer;
            }, open.RuntimeSerialNumber).Bind(static result => result);
        }));

    // --- [MACROS]

    internal static IO<Unit> RunFromMenu(RhinoDoc open, string text)
        => IO.lift(() => Fault.Unless(open.RuntimeSerialNumber == RhinoDoc.ActiveDoc?.RuntimeSerialNumber, RhinoReason.Mismatched, open.RuntimeSerialNumber)
            .Bind(_ => Guarded(() => RhinoApp.RunMenuScript(text), text))
            .Bind(accepted => Fault.Unless(accepted, RhinoReason.Declined, text))).OnMainThread;

    [Description("Runs a macro and answers with the result of its last command. One that still waits, for a person or for the command it was started from, is Unfinished")]
    internal static IO<Result> Completed(RhinoDoc doc, Macro macro, Option<string> display, bool echo)
        => IO.lift(() => macro.Text).Bind(text => Serialized(OpenDocument(doc).Bind(open => {
            uint serial = open.RuntimeSerialNumber;
            Option<Guid> target = Conversions.Present(Command.LookupCommandId(macro.Chain[^1].Command, searchForEnglishName: true));
            return (from seen in atomIO(Option<Result>.None)
                    from ended in Ended.In(open).Subscribe(args => ignore(seen.Swap(held => target == Some(args.CommandId) ? Some(args.CommandResult) : held)))
                    from submitted in Submitted(open, macro, text, display, echo)
                    from result in IO.lift(() => (submitted || seen.Value).ToFin(Fault.Of(target.IsSome ? RhinoReason.Unfinished : RhinoReason.Unknown, macro.Command)))
                    from alive in IO.lift(() => Fault.Unless(RhinoDoc.Live(serial).IsSome, RhinoReason.Unavailable, serial))
                    select result).Bracket()
                .MapFail(error => RhinoDoc.Live(serial).IsSome ? error : Fault.Of(RhinoReason.Unavailable, serial, inner: error));
        })));

    private static IO<Option<Result>> Submitted(RhinoDoc open, Macro macro, string text, Option<string> display, bool echo)
        => macro.Steps.IsEmpty && macro.Then.IsNone && macro.Entry != MacroEntry.Nested && display.IsNone && !echo
            && Conversions.Present(Command.LookupCommandId(macro.Command, searchForEnglishName: true)).Exists(id =>
                !Command.InCommand() || (macro.Entry != MacroEntry.Cancelling && Command.GetCommandStyle(id).HasFlag(Style.Transparent)))
            ? IO.lift(() => Guarded(() => RhinoApp.ExecuteCommand(open, (macro.Scripted ? "_-" : "_") + macro.Command), macro.Command)).Map(Some)
            : Calls.Script(open, text, echo, display).Map(static _ => Option<Result>.None);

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

    internal static IO<T> Serialized<T>(IO<T> work)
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

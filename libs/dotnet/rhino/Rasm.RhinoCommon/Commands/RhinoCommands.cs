using Microsoft.VisualStudio.Threading;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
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
    private static readonly AsyncSemaphore s_proxyGate = new(1);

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
        => IO.lift(Command.InCommand).Bind(running => running ? body : Proxied(doc, body)).OnMainThread;

    private static IO<Unit> Proxied(RhinoDoc doc, IO<Unit> body)
        => Scopes.Acquired(IO.liftAsync(static environment => s_proxyGate.EnterAsync(environment.Token)))
            .Bind(_ => IO.lift(Command.InCommand).Bind(running => running ? body : ExecuteProxy(doc, body)).OnMainThread)
            .Bracket();

    private static IO<Unit> ExecuteProxy(RhinoDoc doc, IO<Unit> body)
        => CommandInvocation.OpenDocument(doc).Bind(open => IO.lift(Fin<Unit> (EnvIO environment) => {
            Fin<Unit> answer = Fault.Of(RhinoReason.Unfinished, open.RuntimeSerialNumber);
            return CommandInvocation.Guarded(() => {
                Command.RunProxyCommand((_, _, _) => {
                    answer = Session.Run(body.Scoped(Some(environment)));
                    return answer.ToResult().IfFail(Result.Failure);
                }, open, data: null);
                return answer;
            }, open.RuntimeSerialNumber).Bind(static result => result);
        }));
}

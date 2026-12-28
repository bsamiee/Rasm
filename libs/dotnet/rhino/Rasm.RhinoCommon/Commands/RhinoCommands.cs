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

public sealed record CommandIdentity(Guid Id, Option<string> EnglishName, Option<string> LocalName, Style Style, Option<string> HelpUrl);

public sealed record CommandNotice(CommandIdentity Command, uint DocumentSerial, Option<string> PlugInName, bool Hidden, Option<Result> Result, Seq<Guid> Stack);

public readonly union PromptOptionValue(string, double, PromptOptionValue.Choices) {
    public sealed record Choices(Seq<LocalizeStringPair> Items, Option<int> Current);
}

public sealed record PromptOption(int Index, CommandLineOptionType Kind, LocalizeStringPair Name, Option<PromptOptionValue> Value);

public sealed record PromptState(string Text, string Default, Seq<PromptOption> Options);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class RhinoCommands {
    private static readonly AsyncSemaphore s_proxyGate = new(1);

    // --- [REGISTRY]

    public static IO<Seq<string>> Names(bool english = true, bool loadedOnly = false)
        => IO.lift(() => Conversions.Rows(Command.GetCommandNames(english, loadedOnly)).Strict()).OnMainThread;

    public static IO<Option<CommandIdentity>> Find(string name, bool english = true)
        => IO.lift(() => Conversions.Present(Command.LookupCommandId(name, english)).Map(Identity)).OnMainThread;

    public static IO<Option<CommandIdentity>> Find(Guid id)
        => IO.lift(() => Conversions.Present(id).Map(Identity).Filter(static found => found.EnglishName.IsSome)).OnMainThread;

    private static CommandIdentity Identity(Guid id)
        => new(
            id,
            Conversions.Present(Command.LookupCommandName(id, englishName: true)),
            Conversions.Present(Command.LookupCommandName(id, englishName: false)),
            Command.GetCommandStyle(id),
            Conversions.Present(Command.GetCommandContextHelpUrl(id)));

    // --- [ACTIVITY]

    public static IO<Seq<CommandIdentity>> Active { get; } = IO.lift(static () => Stack().Map(Identity).Strict()).OnMainThread;

    public static IO<Option<(Guid Id, Result Result)>> Last { get; } =
        IO.lift(static () => Conversions.Present(Command.LastCommandId).Map(static id => (id, Command.LastCommandResult))).OnMainThread;

    public static IO<Seq<MostRecentCommandDescription>> Recent { get; } =
        IO.lift(static () => Conversions.Rows(Command.GetMostRecentCommands()).Strict()).OnMainThread;

    public static DocumentEvent<CommandNotice> Events { get; } = Raised()
        .Choose(static call => Some(new CommandNotice(
            new(call.Args.CommandId, Conversions.Present(call.Args.CommandEnglishName), Conversions.Present(call.Args.CommandLocalName),
                Command.GetCommandStyle(call.Args.CommandId), Conversions.Present(call.Args.CommandHelpURL)),
            call.Args.DocumentRuntimeSerialNumber,
            Conversions.Present(call.Args.CommandPluginName),
            call.Args.CommandIsHiddenFromUser,
            call.Ended ? Some(call.Args.CommandResult) : None,
            Stack())))
        .Documented(static notice => Conversions.Present(notice.DocumentSerial));

    internal static Seq<Guid> Stack() => Conversions.Rows(Command.GetCommandStack()).Strict();

    internal static IO<Unit> Track(Seq<Command> commands) {
        FrozenDictionary<Guid, SelectionHost> selectors = commands.OfType<SelectionHost>().ToFrozenDictionary(static command => command.Id);
        return selectors.Count is 0 ? unitIO : Raised().Subscribe(call =>
            Optional(selectors.GetValueOrDefault(call.Args.CommandId)).Iter(host => host.FrameChanged(call.Ended))).Scoped();
    }

    private static HostEvent<(bool Ended, CommandEventArgs Args)> Raised()
        => HostEvent.Of<CommandEventArgs>(static handler => Command.BeginCommand += handler, static handler => Command.BeginCommand -= handler)
                .Choose(static args => Some((Ended: false, Args: args)))
            + HostEvent.Of<CommandEventArgs>(static handler => Command.EndCommand += handler, static handler => Command.EndCommand -= handler)
                .Choose(static args => Some((Ended: true, Args: args)));

    // --- [PROMPT]

    public static IO<string> Prompt { get; } = IO.lift(static () => RhinoApp.CommandPrompt).OnMainThread;

    public static HostEvent<PromptState> Prompted { get; } =
        HostEvent.Of<CommandPromptChangedEventArgs>(static handler => RhinoApp.CommandPromptChanged += handler, static handler => RhinoApp.CommandPromptChanged -= handler)
            .Choose(static args => Some(new PromptState(args.Prompt, args.PromptDefault, Conversions.Rows(args.Options).Map(Read).Strict())));

    private static PromptOption Read(CommandLineOption option) {
        CommandLineOptionType kind = option.OptionType;
        return new(option.Index, kind, new LocalizeStringPair(option.EnglishName, option.LocalName), kind switch {
            CommandLineOptionType.Simple or CommandLineOptionType.Color or CommandLineOptionType.Hidden
                => Conversions.Present(option.StringOptionValue).Map<PromptOptionValue>(static text => text),
            CommandLineOptionType.Number => Conversions.Present(option.CurrentNumericValue).Map<PromptOptionValue>(static number => number),
            CommandLineOptionType.Toggle => Some<PromptOptionValue>(new PromptOptionValue.Choices(Toggled(), Optional(option.CurrentToggleValue).Map(static on => on ? 1 : 0))),
            CommandLineOptionType.List => Some<PromptOptionValue>(new PromptOptionValue.Choices(Listed(), Conversions.Present(option.CurrentListOptionIndex))),
        });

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

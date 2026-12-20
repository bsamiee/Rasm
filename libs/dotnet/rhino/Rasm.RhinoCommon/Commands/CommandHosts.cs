using System.Collections.Generic;
using Microsoft.VisualStudio.Threading;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.UI;
using Rhino;
using Rhino.Collections;
using Rhino.Commands;
using Rhino.DocObjects;
using Rhino.Input.Custom;
using Rhino.PlugIns;
using Rhino.UI;

namespace Rasm.RhinoCommon.Commands;

// --- [TYPES] ---------------------------------------------------------------------------

public enum CommandPhase {
    Begun,
    Ended,
}

// --- [MODELS] --------------------------------------------------------------------------

public sealed record CommandIdentity(Guid Id, Option<string> EnglishName, Option<string> LocalName, Style Style, Option<string> HelpUrl);

public sealed record CommandOutcome(Guid Id, Result Result);

public sealed record RecentCommand(string Display, string Macro);

public sealed record CommandNotice(
    CommandPhase Phase,
    Guid Id,
    uint DocumentSerial,
    string EnglishName,
    string LocalName,
    Option<string> HelpUrl,
    Option<string> PlugInName,
    bool Hidden,
    Option<Result> Result,
    Seq<Guid> Stack);

public closed record PromptOptionValue {
    public sealed record Simple(Option<string> Value) : PromptOptionValue;

    public sealed record Number(Option<double> Value) : PromptOptionValue;

    public sealed record Toggle(LocalizeStringPair Off, LocalizeStringPair On, Option<bool> Current) : PromptOptionValue;

    public sealed record Color(Option<string> Value) : PromptOptionValue;

    public sealed record List(Seq<LocalizeStringPair> Items, Option<int> CurrentIndex) : PromptOptionValue;

    public sealed record Hidden(Option<string> Value) : PromptOptionValue;
}

public sealed record PromptOption(int Index, CommandLineOptionType Kind, LocalizeStringPair Name, PromptOptionValue Value) {
    internal static PromptOption Read(CommandLineOption option) {
        CommandLineOptionType kind = option.OptionType;
        return new(option.Index, kind, new LocalizeStringPair(option.EnglishName, option.LocalName), kind switch {
            CommandLineOptionType.Simple => new PromptOptionValue.Simple(Conversions.Present(option.StringOptionValue)),
            CommandLineOptionType.Number => new PromptOptionValue.Number(Conversions.Present(option.CurrentNumericValue)),
            CommandLineOptionType.Toggle => Toggle(),
            CommandLineOptionType.Color => new PromptOptionValue.Color(Conversions.Present(option.StringOptionValue)),
            CommandLineOptionType.List => List(),
            CommandLineOptionType.Hidden => new PromptOptionValue.Hidden(Conversions.Present(option.StringOptionValue)),
        });

        PromptOptionValue Toggle() {
            option.ToggleValues(english: true, out string englishOff, out string englishOn);
            option.ToggleValues(english: false, out string localOff, out string localOn);
            return new PromptOptionValue.Toggle(new(englishOff, localOff), new(englishOn, localOn), Optional(option.CurrentToggleValue));
        }

        PromptOptionValue List() {
            Seq<string> local = Conversions.Rows(option.ListOptions(english: false));
            return new PromptOptionValue.List(Conversions.Rows(option.ListOptions(english: true))
                .Map((word, index) => new LocalizeStringPair(word, local.At(index).IfNone(word))).Strict(), Conversions.Present(option.CurrentListOptionIndex));
        }
    }
}

public sealed record PromptState(string Text, string Default, Seq<PromptOption> Entries) {
    public Seq<LocalizeStringPair> Options => Entries.Map(static entry => entry.Name);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ActiveCommands {
    private static readonly AsyncSemaphore s_proxyGate = new(1);

    public static IO<Seq<Guid>> Stack { get; } = IO.lift(ReadStack).OnMainThread;

    public static IO<Option<Guid>> Current => Stack.Map(static stack => stack.Last);

    public static IO<Seq<CommandIdentity>> Active { get; } = IO.lift(static () => ReadStack().Map(ReadIdentity).Strict()).OnMainThread;

    public static IO<Option<CommandIdentity>> ActiveCommand => Current.Map(static id => id.Map(ReadIdentity)).OnMainThread;

    public static IO<Option<Guid>> Lookup(string name, bool english = true)
        => IO.lift(() => Conversions.Present(Command.LookupCommandId(name, english))).OnMainThread;

    public static IO<bool> Exists(string name) => IO.lift(() => Command.IsCommand(name)).OnMainThread;

    public static IO<Option<CommandIdentity>> Describe(Guid id)
        => IO.lift(() => Conversions.Present(id).Bind(valid => Conversions.Present(Command.LookupCommandName(valid, englishName: true))
            .Map(english => ReadIdentity(valid, Some(english))))).OnMainThread;

    public static IO<Option<CommandOutcome>> Last { get; } =
        IO.lift(static () => Conversions.Present(Command.LastCommandId).Map(static id => new CommandOutcome(id, Command.LastCommandResult))).OnMainThread;

    public static IO<string> Prompt { get; } = IO.lift(static () => RhinoApp.CommandPrompt).OnMainThread;

    public static Condition<Option<RhinoDoc>> IsCurrent(CommandDefinition command)
        => new(document => IO.lift(() => (
            HasDocument: document.ForAll(doc => doc.RuntimeSerialNumber == RhinoDoc.ActiveDoc?.RuntimeSerialNumber),
            Id: Command.LookupCommandId(command.EnglishName, searchForEnglishName: true)))
            .Bind(target => Current.Map(current => target.HasDocument && target.Id != Guid.Empty && current == Some(target.Id))).OnMainThread) {
            Changed = static _ => Changed.Signal(),
            Menus = true,
        };

    private static HostEvent<(CommandPhase Phase, CommandEventArgs Args)> Callbacks { get; } =
        HostEvent.Of<CommandEventArgs>(static handler => Command.BeginCommand += handler, static handler => Command.BeginCommand -= handler)
            .Choose(static args => Some((Phase: CommandPhase.Begun, Args: args)))
        + HostEvent.Of<CommandEventArgs>(static handler => Command.EndCommand += handler, static handler => Command.EndCommand -= handler)
            .Choose(static args => Some((Phase: CommandPhase.Ended, Args: args)));

    public static DocumentEvent<CommandNotice> Events { get; } = Callbacks.Choose(static call => Some(ReadNotice(call.Phase, call.Args)))
        .Documented(static notice => Conversions.Present(notice.DocumentSerial));

    public static HostEvent<Seq<Guid>> Changed { get; } = Callbacks.Signal().PerTurn().Choose(static _ => Some(ReadStack()));

    internal static IO<Unit> Track(Seq<Command> commands) {
        FrozenDictionary<Guid, SelectionHost> selectors = commands.OfType<SelectionHost>().ToFrozenDictionary(static command => command.Id);
        return selectors.Count == 0 ? unitIO : Callbacks.Subscribe(call =>
            Optional(selectors.GetValueOrDefault(call.Args.CommandId)).Iter(host => host.FrameChanged(call.Phase))).Scoped();
    }

    public static HostEvent<PromptState> Prompted { get; } =
        HostEvent.Of<CommandPromptChangedEventArgs>(static handler => RhinoApp.CommandPromptChanged += handler, static handler => RhinoApp.CommandPromptChanged -= handler)
            .Choose(static args => Some(new PromptState(args.Prompt, args.PromptDefault, Conversions.Rows(args.Options).Map(PromptOption.Read).Strict())));

    public static IO<Seq<MostRecentCommandDescription>> Recent { get; } =
        IO.lift(static () => Conversions.Rows(Command.GetMostRecentCommands()).Strict()).OnMainThread;

    public static IO<Seq<RecentCommand>> RecentCommands { get; } = Recent.Map(static rows => rows.Map(static entry => new RecentCommand(entry.DisplayString, entry.Macro)).Strict());

    public static IO<Seq<string>> Names(bool english, bool loadedOnly)
        => IO.lift(() => Conversions.Rows(Command.GetCommandNames(english, loadedOnly)).Strict()).OnMainThread;

    public static IO<Style> StyleOf(Guid command) => IO.lift(() => Command.GetCommandStyle(command)).OnMainThread;

    public static IO<Result> Execute(RhinoDoc doc, string commandName, bool scripted = false) => CommandInvocation.Execute(doc, commandName, scripted);

    public static IO<Unit> RunProxyCommand(RhinoDoc doc, IO<Unit> body)
        => IO.lift(Command.InCommand).Bind(running => running ? body : Proxied(doc, body)).OnMainThread;

    private static IO<Unit> Proxied(RhinoDoc doc, IO<Unit> body)
        => (from entered in Scopes.Acquired(IO.liftAsync(static environment => s_proxyGate.EnterAsync(environment.Token)))
            from invoked in IO.lift(Command.InCommand).Bind(running => running ? body : CommandInvocation.OpenDocument(doc).Bind(open =>
                IO.lift(Fin<Unit> (environment) => {
                    Fin<Unit> answer = Fault.Of(RhinoReason.Unfinished, open.RuntimeSerialNumber);
                    return CommandInvocation.Guarded(() => {
                        Command.RunProxyCommand((_, _, _) => {
                            answer = Session.Run(body.Scoped(Some(environment)));
                            return answer.ToResult().IfFail(Result.Failure);
                        }, open, data: null);
                        return answer;
                    }, open.RuntimeSerialNumber).Bind(static result => result);
                }))).OnMainThread
            select invoked).Bracket();

    private static Seq<Guid> ReadStack() => Conversions.Rows(Command.GetCommandStack()).Strict();

    private static CommandIdentity ReadIdentity(Guid id) => ReadIdentity(id, Conversions.Present(Command.LookupCommandName(id, englishName: true)));

    private static CommandIdentity ReadIdentity(Guid id, Option<string> english)
        => new(
            id,
            english,
            Conversions.Present(Command.LookupCommandName(id, englishName: false)),
            Command.GetCommandStyle(id),
            Conversions.Present(Command.GetCommandContextHelpUrl(id)));

    private static CommandNotice ReadNotice(CommandPhase phase, CommandEventArgs args)
        => new(
            phase,
            args.CommandId,
            args.DocumentRuntimeSerialNumber,
            args.CommandEnglishName,
            args.CommandLocalName,
            Conversions.Present(args.CommandHelpURL),
            Conversions.Present(args.CommandPluginName),
            args.CommandIsHiddenFromUser,
            phase switch {
                CommandPhase.Begun => None,
                CommandPhase.Ended => Some(args.CommandResult),
            },
            ReadStack());
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public abstract class DocumentHost(CommandDefinition definition) : Command {
    internal CommandBody Body { get; } = new(definition);

    public sealed override Guid Id => Body.Id(this, () => base.Id);

    public sealed override string EnglishName => Body.Definition.EnglishName;

    public sealed override string LocalName => Body.LocalName(this);

    protected sealed override string CommandContextHelpUrl => Body.HelpUrl;

    protected sealed override string GetHelpUrl(int localeId, bool forEmbeddedBrowser, bool searchLocalHelp)
        => Body.HelpUrlFor(new HelpRequest(localeId, forEmbeddedBrowser, searchLocalHelp));

    protected sealed override void OnHelp() => Body.Help();

    protected sealed override bool ReplayHistory(ReplayHistoryData replayData) => Body.Replay(replayData, base.ReplayHistory);

    protected sealed override Result RunCommand(RhinoDoc doc, RunMode mode)
        => Body.Run(this, doc, mode, Body.Definition.Input is CommandInput.Document input ? Some(input.Body) : None);
}

public abstract class SelectionHost(CommandDefinition definition) : SelCommand {
    private sealed record Pending(Option<uint> Document, uint Serial, SelectionAnswer Answer);

    private sealed class Frame(Frame? parent) {
        internal Frame? Parent { get; } = parent;
        internal Pending? Selection;
    }

    private Frame _current = new(null);

    internal CommandBody Body { get; } = new(definition);

    internal void FrameChanged(CommandPhase phase)
        => _current = phase switch {
            CommandPhase.Begun => new Frame(_current),
            CommandPhase.Ended => _current.Parent ?? new Frame(null),
        };

    public sealed override Guid Id => Body.Id(this, () => base.Id);

    public sealed override string EnglishName => Body.Definition.EnglishName;

    public sealed override string LocalName => Body.LocalName(this);

    protected sealed override string CommandContextHelpUrl => Body.HelpUrl;

    protected sealed override string GetHelpUrl(int localeId, bool forEmbeddedBrowser, bool searchLocalHelp)
        => Body.HelpUrlFor(new HelpRequest(localeId, forEmbeddedBrowser, searchLocalHelp));

    protected sealed override void OnHelp() => Body.Help();

    protected sealed override bool ReplayHistory(ReplayHistoryData replayData) => Body.Replay(replayData, base.ReplayHistory);

    protected sealed override Result RunCommand(RhinoDoc doc, RunMode mode)
        => Body.Definition.Input is CommandInput.Selection ? base.RunCommand(doc, mode) : Body.Run(this, doc, mode, None);

    protected sealed override bool SelFilter(RhinoObject rhObj) {
        Frame frame = _current;
        frame.Selection = null;
        SelectionAnswer answer = Answered(rhObj);
        frame.Selection = answer is SelectionAnswer.Whole ? null : new(Conversions.Serial(rhObj.Document), rhObj.RuntimeSerialNumber, answer);
        return answer is SelectionAnswer.Whole;
    }

    protected sealed override bool SelSubObjectFilter(RhinoObject rhObj, List<ComponentIndex> indicesToSelect) {
        SelectionAnswer answer = Interlocked.Exchange(ref _current.Selection, null) is { } prior
            && prior.Document == Conversions.Serial(rhObj.Document) && prior.Serial == rhObj.RuntimeSerialNumber ? prior.Answer : Answered(rhObj);
        Seq<ComponentIndex> chosen = answer is SelectionAnswer.Subobjects selected ? selected.Indices.ToSeq().Choose(Conversions.Present).Strict() : [];
        indicesToSelect.AddRange(chosen);
        return !chosen.IsEmpty;
    }

    private SelectionAnswer Answered(RhinoObject rhObj)
        => Body.Definition.Input is CommandInput.Selection { Filter: var filter } ? filter(rhObj) : new SelectionAnswer.Skipped();
}

public abstract class TransformationHost(CommandDefinition definition) : TransformCommand {
    internal CommandBody Body { get; } = new(definition);

    public sealed override Guid Id => Body.Id(this, () => base.Id);

    public sealed override string EnglishName => Body.Definition.EnglishName;

    public sealed override string LocalName => Body.LocalName(this);

    protected sealed override string CommandContextHelpUrl => Body.HelpUrl;

    protected sealed override string GetHelpUrl(int localeId, bool forEmbeddedBrowser, bool searchLocalHelp)
        => Body.HelpUrlFor(new HelpRequest(localeId, forEmbeddedBrowser, searchLocalHelp));

    protected sealed override void OnHelp() => Body.Help();

    protected sealed override bool ReplayHistory(ReplayHistoryData replayData) => Body.Replay(replayData, base.ReplayHistory);

    protected sealed override Result RunCommand(RhinoDoc doc, RunMode mode)
        => Body.Run(this, doc, mode, Body.Definition.Input is CommandInput.Transformation input
            ? Some<Func<CommandRun, IO<Unit>>>(run => Transformed(input, run))
            : None);

    private IO<Unit> Transformed(CommandInput.Transformation input, CommandRun run)
        => (from list in use(static () => new TransformObjectList())
            from selected in IO.lift(() => {
                string prompt = LocalText.Of(input.Prompt).Local;
                return (input.Filter is ObjectType.AnyObject ? SelectObjects(prompt, list) : SelectObjects(prompt, input.Filter, list))
                    .ToFin(input.Prompt)
                    .Bind(_ => Fault.Unless(list.Count > 0, RhinoReason.Nothing, input.Prompt));
            })
            from moved in input.Body(run, list)
            from applied in IO.lift(() => Fault.Unless(moved.Xform.IsValid, RhinoReason.Invalid, moved.Xform))
                >> IO.lift(() => TransformObjects(list, moved.Xform, moved.Copy, input.AutoHistory))
                >> IO.lift(() => moved.Copy && input.ResetGripsOnCopy && list.GripCount > 0).Bind(reset => when(reset, IO.lift(() => ResetGrips(list))).As())
            select unit).Bracket().OnMainThread;
}

internal sealed class DocumentCommand(CommandDefinition definition) : DocumentHost(definition);

internal sealed class SelectionCommand(CommandDefinition definition) : SelectionHost(definition);

internal sealed class TransformationCommand(CommandDefinition definition) : TransformationHost(definition);

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class CommandBody(CommandDefinition definition) {
    private HostSession? _owner;
    private Guid _id;

    public CommandDefinition Definition { get; } = definition;

    public Fin<Unit> Bind(HostSession owner, CommandDefinition declared, Guid id, Command command)
        => Fault.Unless(_owner is null && Definition.EnglishName == declared.EnglishName && Definition.Input.GetType() == declared.Input.GetType()
                && Definition.Id.ForAll(actual => actual == id),
            RhinoReason.Mismatched, (declared.EnglishName, id, command.GetType()))
            .Map(_ => ignore((_owner, _id) = (owner, id)));

    private Fin<PlugIn> PlugInOwner => _owner?.PlugIn ?? Session.PlugIn;

    public string LocalName(Command command)
        => (Optional(command.PlugIn).Map(static plugIn => plugIn.GetType().Assembly)
                || Optional(_owner).Map(static owner => owner.Assembly)
                || Session.Assembly.ToOption())
            .Bind(assembly => Conversions.Present(Localization.LocalizeCommandName(Definition.EnglishName, assembly)))
            .IfNone(Definition.EnglishName);

    public string HelpUrl
        => Conversions.Unset(Definition.Help.Map(static string (topic) => topic)
            || (PlugInOwner.Map(static plugIn => plugIn.Id).ToOption() || Session.Product.ToOption())
                .Bind(static id => Conversions.Present(PlugIn.GetPlugInInfo(id)?.WebSite)));

    public string HelpUrlFor(HelpRequest request)
        => Definition.HelpUrl.Bind(resolve => resolve(request).Bind(Conversions.Present)).IfNone(() => HelpUrl);

    public Guid Id(Command command, Func<Guid> inherited)
        => _id != Guid.Empty ? _id
            : (Definition.Id.Bind(Conversions.Present)
                || (Optional(command.PlugIn).Bind(static plugIn => Conversions.Present(plugIn.Id))
                    || Session.Product.ToOption()
                    || Conversions.Identified(command.GetType().Assembly).ToOption())
                    .Bind(owner => Definition.ResolveId(owner).ToOption()))
                .IfNone(inherited);

    public Unit Help()
        => ignore(Executed((Definition.Help.Map(static topic => topic.Show)
                || Definition.HelpUrl
                    .Bind(static resolve => resolve(new HelpRequest(Localization.CurrentLanguageId, EmbeddedBrowser: false, SearchLocalHelp: true)).Bind(Conversions.Present))
                    .Map(static url => Calls.Accepted(() => RhinoHelp.Show(url)).OnMainThread))
            .IfNone(() => IO.lift(() => PlugInOwner)
                .Bind(static host => Calls.Accepted(() => host.DisplayHelp(windowHandle: 0))))));

    public bool Replay(ReplayHistoryData data, Func<ReplayHistoryData, bool> inherited)
        => Executed(Definition.History.Map(history => history.Replay(data).Map(static _ => true)).IfNone(() => IO.lift(() => inherited(data))))
            .IfFail(alternative: false);

    public Result Run(Command command, RhinoDoc doc, RunMode mode, Option<Func<CommandRun, IO<Unit>>> body)
        => Executed(body.Match(
                Some: effect => unitIO.Bind(_ => effect(new CommandRun(doc, mode, command))),
                None: () => IO.fail<Unit>(Definition.Mismatch(command))))
            .ToResult()
            .IfFail(Result.Failure);

    private Fin<T> Executed<T>(IO<T> work)
        => _owner?.Run(work, Definition.EnglishName) ?? Session.Run(work, Definition.EnglishName);
}

using System.Collections.Generic;
using System.Reflection;
using System.Runtime.CompilerServices;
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
    string PlugInName,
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

public sealed record PromptOption(int Index, CommandLineOptionType Kind, LocalizeStringPair Name, PromptOptionValue Value);

public sealed record PromptState(string Text, string Default, Seq<LocalizeStringPair> Options) {
    public Seq<PromptOption> Entries { get; init; }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ActiveCommands {
    private static readonly AsyncSemaphore s_proxyGate = new(1);

    public static IO<Seq<Guid>> Stack { get; } = IO.lift(ReadStack).OnMainThread;

    public static IO<Option<Guid>> Current => Stack.Map(static stack => stack.Last);

    public static IO<Seq<CommandIdentity>> Active { get; } = IO.lift(static () => ReadStack().Map(ReadIdentity).Strict()).OnMainThread;

    public static IO<Option<CommandIdentity>> ActiveCommand => Stack.Map(static stack => stack.Last.Map(ReadIdentity));

    public static IO<Option<Guid>> Lookup(string name, bool english = true)
        => IO.lift(() => Conversions.Present(Command.LookupCommandId(name, english))).OnMainThread;

    public static IO<bool> Exists(string name) => IO.lift(() => Command.IsCommand(name)).OnMainThread;

    public static IO<Option<CommandIdentity>> Describe(Guid id)
        => IO.lift(() => Conversions.Present(id).Filter(static valid => Command.LookupCommandName(valid, englishName: true) is not null).Map(ReadIdentity)).OnMainThread;

    public static IO<Option<CommandOutcome>> Last { get; } =
        IO.lift(static () => Conversions.Present(Command.LastCommandId).Map(static id => new CommandOutcome(id, Command.LastCommandResult))).OnMainThread;

    public static IO<string> Prompt { get; } = IO.lift(static () => RhinoApp.CommandPrompt ?? string.Empty).OnMainThread;

    public static Condition<Option<RhinoDoc>> IsCurrent(CommandDefinition command)
        => new(document => IO.lift(() => (
            HasDocument: document.ForAll(doc => doc.RuntimeSerialNumber == RhinoDoc.ActiveDoc?.RuntimeSerialNumber),
            Id: Command.LookupCommandId(command.EnglishName, searchForEnglishName: true)))
            .Bind(target => Current.Map(current => target.HasDocument && target.Id != Guid.Empty && current == Some(target.Id))).OnMainThread) {
            Changed = static _ => Changed.Signal(),
            Menus = true,
        };

    public static DocumentEvent<CommandNotice> Events { get; } =
        (HostEvent.Of<CommandEventArgs>(static handler => Command.BeginCommand += handler, static handler => Command.BeginCommand -= handler)
                .Choose(static args => Some(ReadNotice(CommandPhase.Begun, args)))
            + HostEvent.Of<CommandEventArgs>(static handler => Command.EndCommand += handler, static handler => Command.EndCommand -= handler)
                .Choose(static args => Some(ReadNotice(CommandPhase.Ended, args))))
        .Documented(static notice => Conversions.Present(notice.DocumentSerial));

    public static HostEvent<Seq<Guid>> Changed { get; } =
        (HostEvent.Of<CommandEventArgs>(static handler => Command.BeginCommand += handler, static handler => Command.BeginCommand -= handler)
            + HostEvent.Of<CommandEventArgs>(static handler => Command.EndCommand += handler, static handler => Command.EndCommand -= handler))
        .PerTurn().Choose(static _ => Some(ReadStack()));

    public static HostEvent<PromptState> Prompted { get; } =
        HostEvent.Of<CommandPromptChangedEventArgs>(static handler => RhinoApp.CommandPromptChanged += handler, static handler => RhinoApp.CommandPromptChanged -= handler)
            .Choose(static args => {
                Seq<PromptOption> entries = Conversions.Rows(args.Options).Map(ReadPromptOption).Strict();
                return Some(new PromptState(
                    args.Prompt ?? string.Empty,
                    args.PromptDefault ?? string.Empty,
                    entries.Map(static entry => entry.Name).Strict()) {
                    Entries = entries,
                });
            });

    public static IO<Seq<MostRecentCommandDescription>> Recent { get; } =
        IO.lift(static () => Conversions.Rows(Command.GetMostRecentCommands()).Strict()).OnMainThread;

    public static IO<Seq<RecentCommand>> RecentCommands { get; } =
        IO.lift(static () => Conversions.Rows(Command.GetMostRecentCommands())
            .Map(static entry => new RecentCommand(entry.DisplayString ?? string.Empty, entry.Macro ?? string.Empty))
            .Strict()).OnMainThread;

    public static IO<Seq<string>> Names(bool english, bool loadedOnly)
        => IO.lift(() => Conversions.Rows(Command.GetCommandNames(english, loadedOnly)).Strict()).OnMainThread;

    public static IO<Style> StyleOf(Guid command) => IO.lift(() => Command.GetCommandStyle(command)).OnMainThread;

    public static IO<Result> Execute(RhinoDoc doc, string commandName, bool scripted = false) => CommandInvocation.Execute(doc, commandName, scripted);

    public static IO<Unit> RunProxyCommand(RhinoDoc doc, IO<Unit> body)
        => IO.lift(Command.InCommand).Bind(running => running ? body : Proxied(doc, body)).OnMainThread;

    private static IO<Unit> Proxied(RhinoDoc doc, IO<Unit> body)
        => (from entered in use(IO.liftAsync(static environment => s_proxyGate.EnterAsync(environment.Token)))
            from running in IO.lift(Command.InCommand).OnMainThread
            from ran in running
                ? body
                : (from open in IO.lift(() =>
                       from live in Conversions.Required(RhinoDoc.FromRuntimeSerialNumber(doc.RuntimeSerialNumber), subject: doc.RuntimeSerialNumber)
                       from active in Fault.Unless(!live.IsClosing, RhinoReason.Unavailable, live.RuntimeSerialNumber)
                       from interactive in Fault.Unless(!live.IsHeadless, RhinoReason.Unsupported, live.RuntimeSerialNumber)
                       select live)
                   from scope in IO.env
                   from answer in atomIO(Option<Fin<Unit>>.None)
                   from invoked in IO.lift(() => RunProxyGuarded(open, scope, body, answer))
                   from outcome in IO.lift(() => answer.Value.Match(
                       Some: static result => result,
                       None: () => Fault.Of(RhinoReason.Unfinished, open.RuntimeSerialNumber)))
                   select outcome).OnMainThread
            select ran).Bracket();

    private static Fin<Unit> RunProxyGuarded(RhinoDoc open, EnvIO scope, IO<Unit> body, Atom<Option<Fin<Unit>>> answer) {
        try {
            Command.RunProxyCommand((_, _, _) => {
                Fin<Unit> outcome = Session.Run(body.Scoped(Some(scope)));
                ignore(answer.Swap(_ => Some(outcome)));
                return outcome.ToResult().IfFail(Result.Failure);
            }, open, data: null);
            return unit;
        } catch (ApplicationException raised) {
            return Fault.Of(RhinoReason.Unavailable, open.RuntimeSerialNumber, inner: Error.New(raised));
        }
    }

    internal static Seq<Guid> ReadStack() => Conversions.Rows(Command.GetCommandStack()).Strict();

    private static CommandIdentity ReadIdentity(Guid id)
        => new(
            id,
            Conversions.Present(Command.LookupCommandName(id, englishName: true)),
            Conversions.Present(Command.LookupCommandName(id, englishName: false)),
            Command.GetCommandStyle(id),
            Conversions.Present(Command.GetCommandContextHelpUrl(id)));

    private static CommandNotice ReadNotice(CommandPhase phase, CommandEventArgs args)
        => new(
            phase,
            args.CommandId,
            args.DocumentRuntimeSerialNumber,
            args.CommandEnglishName ?? string.Empty,
            args.CommandLocalName ?? string.Empty,
            Conversions.Present(args.CommandHelpURL),
            args.CommandPluginName ?? string.Empty,
            args.CommandIsHiddenFromUser,
            phase is CommandPhase.Ended ? Some(args.CommandResult) : None,
            ReadStack());

    private static PromptOption ReadPromptOption(CommandLineOption option) {
        CommandLineOptionType kind = option.OptionType;
        LocalizeStringPair name = new(option.EnglishName ?? string.Empty, option.LocalName ?? string.Empty);
        PromptOptionValue value = kind switch {
            CommandLineOptionType.Simple => new PromptOptionValue.Simple(Conversions.Present(option.StringOptionValue)),
            CommandLineOptionType.Number => new PromptOptionValue.Number(Conversions.Present(option.CurrentNumericValue)),
            CommandLineOptionType.Toggle => ReadToggle(option),
            CommandLineOptionType.Color => new PromptOptionValue.Color(Conversions.Present(option.StringOptionValue)),
            CommandLineOptionType.List => ReadList(option),
            CommandLineOptionType.Hidden => new PromptOptionValue.Hidden(Conversions.Present(option.StringOptionValue)),
            _ => new PromptOptionValue.Simple(Conversions.Present(option.StringOptionValue)),
        };
        return new(option.Index, kind, name, value);
    }

    private static PromptOptionValue.Toggle ReadToggle(CommandLineOption option) {
        option.ToggleValues(english: true, out string englishOff, out string englishOn);
        option.ToggleValues(english: false, out string localOff, out string localOn);
        return new(
            new LocalizeStringPair(englishOff ?? string.Empty, localOff ?? string.Empty),
            new LocalizeStringPair(englishOn ?? string.Empty, localOn ?? string.Empty),
            Optional(option.CurrentToggleValue));
    }

    private static PromptOptionValue.List ReadList(CommandLineOption option) {
        Seq<string> english = Conversions.Rows(option.ListOptions(english: true));
        Seq<string> local = Conversions.Rows(option.ListOptions(english: false));
        Seq<LocalizeStringPair> items = english.Map((word, index) => new LocalizeStringPair(word, local.At(index).IfNone(word))).Strict();
        return new(items, Conversions.Present(option.CurrentListOptionIndex));
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public abstract class DocumentHost(CommandDefinition definition) : Command {
    internal CommandBody Body { get; } = new(definition);

    public sealed override Guid Id => Body.Id(this, GetType().Assembly, () => base.Id);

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
    private sealed record PendingSelection(uint DocumentSerial, uint ObjectSerial, Option<Seq<ComponentIndex>> Subobjects);

    private readonly Atom<HashMap<long, PendingSelection>> _pending = Atom(HashMap<long, PendingSelection>());

    internal CommandBody Body { get; } = new(definition);

    public sealed override Guid Id => Body.Id(this, GetType().Assembly, () => base.Id);

    public sealed override string EnglishName => Body.Definition.EnglishName;

    public sealed override string LocalName => Body.LocalName(this);

    protected sealed override string CommandContextHelpUrl => Body.HelpUrl;

    protected sealed override string GetHelpUrl(int localeId, bool forEmbeddedBrowser, bool searchLocalHelp)
        => Body.HelpUrlFor(new HelpRequest(localeId, forEmbeddedBrowser, searchLocalHelp));

    protected sealed override void OnHelp() => Body.Help();

    protected sealed override bool ReplayHistory(ReplayHistoryData replayData) => Body.Replay(replayData, base.ReplayHistory);

    protected sealed override Result RunCommand(RhinoDoc doc, RunMode mode) {
        long frame = SelectionFrames.Current;
        try {
            ignore(_pending.Swap(held => held.Remove(frame)));
            return Body.Definition.Input is CommandInput.Selection ? base.RunCommand(doc, mode) : Body.Run(this, doc, mode, None);
        } finally {
            ignore(_pending.Swap(held => held.Remove(frame)));
        }
    }

    protected sealed override bool SelFilter(RhinoObject rhObj) {
        long frame = SelectionFrames.Current;
        uint docSerial = rhObj.Document?.RuntimeSerialNumber ?? 0u;
        uint objectSerial = rhObj.RuntimeSerialNumber;
        ignore(_pending.Swap(held => Pruned(held, frame)));
        SelectionAnswer answer = Answered(rhObj);
        return answer switch {
            SelectionAnswer.Whole => true,
            SelectionAnswer.Subobjects { Indices: var indices } => Store(frame, new PendingSelection(
                docSerial, objectSerial, Some(indices.ToSeq().Filter(static index => !index.IsUnset()).Strict()))),
            SelectionAnswer.Skipped => Store(frame, new PendingSelection(docSerial, objectSerial, None)),
        };
    }

    protected sealed override bool SelSubObjectFilter(RhinoObject rhObj, List<ComponentIndex> indicesToSelect) {
        long frame = SelectionFrames.Current;
        uint docSerial = rhObj.Document?.RuntimeSerialNumber ?? 0u;
        uint objectSerial = rhObj.RuntimeSerialNumber;
        Option<PendingSelection> matched = Pop(frame, docSerial, objectSerial);
        Seq<ComponentIndex> chosen = matched.Match(
            Some: static pending => pending.Subobjects.IfNone([]),
            None: () => Answered(rhObj) switch {
                SelectionAnswer.Subobjects { Indices: var indices } => indices.ToSeq().Filter(static index => !index.IsUnset()).Strict(),
                SelectionAnswer.Whole or SelectionAnswer.Skipped => [],
            });
        if (chosen.IsEmpty) return false;
        indicesToSelect.AddRange(chosen);
        return true;
    }

    private bool Store(long frame, PendingSelection pending) {
        ignore(_pending.Swap(held => held.AddOrUpdate(frame, pending)));
        return false;
    }

    private Option<PendingSelection> Pop(long frame, uint docSerial, uint objectSerial) {
        Option<PendingSelection> found = None;
        ignore(_pending.Swap(held => {
            found = held.Find(frame).Filter(entry => entry.DocumentSerial == docSerial && entry.ObjectSerial == objectSerial);
            return held.Remove(frame);
        }));
        return found;
    }

    private static HashMap<long, PendingSelection> Pruned(HashMap<long, PendingSelection> held, long current) {
        HashSet<long> live = SelectionFrames.Live;
        return held.Filter((key, _) => key != current && live.Contains(key));
    }

    private SelectionAnswer Answered(RhinoObject rhObj)
        => Body.Definition.Input is CommandInput.Selection { Filter: var filter } ? filter(rhObj) : new SelectionAnswer.Skipped();
}

public abstract class TransformationHost(CommandDefinition definition) : TransformCommand {
    internal CommandBody Body { get; } = new(definition);

    public sealed override Guid Id => Body.Id(this, GetType().Assembly, () => base.Id);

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
                return (input.Filter is ObjectType.AnyObject ? SelectObjects(prompt, list) : SelectObjects(prompt, input.Filter, list)).ToFin(input.Prompt);
            })
            from nonEmpty in IO.lift(() => Fault.Unless(list.Count > 0, RhinoReason.Nothing, input.Prompt))
            from moved in input.Body(run, list)
            from applied in IO.lift(() => Fault.Unless(moved.Xform.IsValid, RhinoReason.Invalid, moved.Xform))
                >> IO.lift(() => {
                    TransformObjects(list, moved.Xform, moved.Copy, input.AutoHistory);
                    if (moved.Copy && input.ResetGripsOnCopy && list.GripCount > 0) ResetGrips(list);
                })
            select unit).Bracket().OnMainThread;
}

internal sealed class DocumentCommand(CommandDefinition definition) : DocumentHost(definition);

internal sealed class SelectionCommand(CommandDefinition definition) : SelectionHost(definition);

internal sealed class TransformationCommand(CommandDefinition definition) : TransformationHost(definition);

// --- [SERVICES] ------------------------------------------------------------------------

internal static class HostRegistration {
    internal static bool Register(PlugIn owner, Command command) => RegisterCommand(owner, command);

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = nameof(RegisterCommand))]
    private static extern bool RegisterCommand(PlugIn plugIn, Command command);
}

internal static class SelectionFrames {
    private static readonly Atom<Seq<long>> s_stack = Atom(Seq<long>());
    private static readonly Atom<int> s_attached = Atom(0);
    private static long s_next;

    internal static long Current => s_stack.Value.Head.IfNone(0L);

    internal static HashSet<long> Live => toHashSet(s_stack.Value);

    internal static Unit EnsureAttached() {
        if (s_attached.Swap(static held => held == 0 ? 1 : held) == 1) return unit;
        Command.BeginCommand += OnBegin;
        Command.EndCommand += OnEnd;
        return unit;
    }

    private static void OnBegin(object? sender, CommandEventArgs args) {
        long token = Interlocked.Increment(ref s_next);
        ignore(s_stack.Swap(stack => token.Cons(stack)));
    }

    private static void OnEnd(object? sender, CommandEventArgs args)
        => ignore(s_stack.Swap(static stack => stack.IsEmpty ? stack : stack.Tail));
}

internal sealed class CommandBody(CommandDefinition definition) {
    private readonly Atom<Option<PlugIn>> _owner = Atom(Option<PlugIn>.None);

    public CommandDefinition Definition { get; } = definition;

    public Unit Bind(PlugIn owner) => ignore(_owner.Swap(_ => Some(owner)));

    public string LocalName(Command command)
        => (Optional(command.PlugIn).Map(static plugIn => plugIn.GetType().Assembly)
                || _owner.Value.Map(static plugIn => plugIn.GetType().Assembly)
                || Session.Assembly.ToOption())
            .Bind(assembly => Conversions.Present(Localization.LocalizeCommandName(Definition.EnglishName, assembly)))
            .IfNone(Definition.EnglishName);

    public string HelpUrl
        => Conversions.Unset(Definition.Help.Map(static string (topic) => topic)
            || _owner.Value.Bind(static plugIn => Conversions.Present(PlugIn.GetPlugInInfo(plugIn.Id)?.WebSite))
            || Session.Product.ToOption().Bind(static product => Optional(PlugIn.GetPlugInInfo(product))).Bind(static info => Conversions.Present(info.WebSite)));

    public string HelpUrlFor(HelpRequest request)
        => Definition.HelpUrl.Bind(resolve => resolve(request).Bind(Conversions.Present)).IfNone(() => HelpUrl);

    public Guid Id(Command command, Assembly assembly, Func<Guid> inherited)
        => (Definition.Id.Bind(Conversions.Present).Map(Fin.Succ)
                || (Optional(command.PlugIn).Bind(static plugIn => Conversions.Present(plugIn.Id))
                    || _owner.Value.Bind(static plugIn => Conversions.Present(plugIn.Id))
                    || Session.Product.ToOption()
                    || Conversions.Identified(assembly).ToOption())
                    .Map(Definition.ResolveId))
            .Match(Some: static fin => fin.IfFail(_ => Guid.Empty), None: inherited) is var resolved && resolved != Guid.Empty
                ? resolved
                : inherited();

    public Unit Help()
        => ignore(Session.Run(Definition.Help.Map(static topic => topic.Show)
            || Definition.HelpUrl
                .Bind(static resolve => resolve(new HelpRequest(Localization.CurrentLanguageId, EmbeddedBrowser: false, SearchLocalHelp: true)).Bind(Conversions.Present))
                .Map(static url => Calls.Accepted(() => RhinoHelp.Show(url)).OnMainThread)
            || Some(IO.lift(() => _owner.Value.ToFin(Fault.Of(RhinoReason.Unavailable, typeof(PlugIn))) | Session.PlugIn)
                .Bind(static host => Calls.Accepted(() => host.DisplayHelp(windowHandle: 0)))), Definition.EnglishName));

    public bool Replay(ReplayHistoryData data, Func<ReplayHistoryData, bool> inherited)
        => Session.Run(Definition.History.Map(history => history.Replay(data).Map(static _ => true)).IfNone(() => IO.lift(() => inherited(data))), Definition.EnglishName)
            .IfFail(alternative: false);

    public Result Run(Command command, RhinoDoc doc, RunMode mode, Option<Func<CommandRun, IO<Unit>>> body)
        => Session.Run(body.Match(
                Some: effect => unitIO.Bind(_ => effect(new CommandRun(doc, mode, command))),
                None: () => IO.fail<Unit>(Definition.Mismatch(command))),
                Definition.EnglishName)
            .ToResult()
            .IfFail(Result.Failure);
}

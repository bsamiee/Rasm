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
using Rhino.Runtime;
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

    public static IO<string> Prompt { get; } = IO.lift(static () => RhinoApp.CommandPrompt).OnMainThread;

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
                Seq<PromptOption> entries = Conversions.Rows(args.Options).Map(static option => {
                    CommandLineOptionType kind = option.OptionType;
                    LocalizeStringPair name = new(option.EnglishName, option.LocalName);
                    PromptOptionValue value = kind switch {
                        CommandLineOptionType.Simple => new PromptOptionValue.Simple(Conversions.Present(option.StringOptionValue)),
                        CommandLineOptionType.Number => new PromptOptionValue.Number(Conversions.Present(option.CurrentNumericValue)),
                        CommandLineOptionType.Toggle => fun(() => {
                            option.ToggleValues(english: true, out string englishOff, out string englishOn);
                            option.ToggleValues(english: false, out string localOff, out string localOn);
                            return (PromptOptionValue)new PromptOptionValue.Toggle(
                                new LocalizeStringPair(englishOff, localOff),
                                new LocalizeStringPair(englishOn, localOn),
                                Optional(option.CurrentToggleValue));
                        })(),
                        CommandLineOptionType.Color => new PromptOptionValue.Color(Conversions.Present(option.StringOptionValue)),
                        CommandLineOptionType.List => fun(() => {
                            Seq<string> english = Conversions.Rows(option.ListOptions(english: true));
                            Seq<string> local = Conversions.Rows(option.ListOptions(english: false));
                            return (PromptOptionValue)new PromptOptionValue.List(
                                english.Map((word, index) => new LocalizeStringPair(word, local.At(index).IfNone(word))).Strict(),
                                Conversions.Present(option.CurrentListOptionIndex));
                        })(),
                        CommandLineOptionType.Hidden => new PromptOptionValue.Hidden(Conversions.Present(option.StringOptionValue)),
                    };
                    return new PromptOption(option.Index, kind, name, value);
                }).Strict();
                return Some(new PromptState(args.Prompt, args.PromptDefault, entries.Map(static entry => entry.Name).Strict()) { Entries = entries });
            });

    public static IO<Seq<MostRecentCommandDescription>> Recent { get; } =
        IO.lift(static () => Conversions.Rows(Command.GetMostRecentCommands()).Strict()).OnMainThread;

    public static IO<Seq<RecentCommand>> RecentCommands { get; } =
        IO.lift(static () => Conversions.Rows(Command.GetMostRecentCommands())
            .Map(static entry => new RecentCommand(entry.DisplayString, entry.Macro))
            .Strict()).OnMainThread;

    public static IO<Seq<string>> Names(bool english, bool loadedOnly)
        => IO.lift(() => Conversions.Rows(Command.GetCommandNames(english, loadedOnly)).Strict()).OnMainThread;

    public static IO<Style> StyleOf(Guid command) => IO.lift(() => Command.GetCommandStyle(command)).OnMainThread;

    public static IO<Result> Execute(RhinoDoc doc, string commandName, bool scripted = false) => CommandInvocation.Execute(doc, commandName, scripted);

    public static IO<Unit> RunProxyCommand(RhinoDoc doc, IO<Unit> body)
        => IO.lift(Command.InCommand).Bind(running => running ? body : Proxied(doc, body)).OnMainThread;

    private static IO<Unit> Proxied(RhinoDoc doc, IO<Unit> body)
        => (from entered in Scopes.Acquired(IO.liftAsync(static environment => s_proxyGate.EnterAsync(environment.Token)))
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
                   from invoked in IO.lift(Fin<Unit> () => Try.lift(() => Command.RunProxyCommand((_, _, _) => {
                       Fin<Unit> outcome = Session.Run(body.Scoped(Some(scope)));
                       ignore(answer.Swap(_ => Some(outcome)));
                       return outcome.ToResult().IfFail(Result.Failure);
                   }, open, data: null)).Run()
                       .MapFail(error => error.HasException<ApplicationException>() ? Fault.Of(RhinoReason.Unavailable, open.RuntimeSerialNumber, inner: error) : error))
                   from outcome in IO.lift(Fin<Unit> () => answer.Value.IfNone(() => Fault.Of(RhinoReason.Unfinished, open.RuntimeSerialNumber)))
                   select outcome).OnMainThread
            select ran).Bracket();

    private static Seq<Guid> ReadStack() => Conversions.Rows(Command.GetCommandStack()).Strict();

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

public abstract class SelectionHost : SelCommand {
    private sealed record PendingSelection(Option<uint> DocumentSerial, uint ObjectSerial, Option<Seq<ComponentIndex>> Subobjects);

    private readonly Atom<(HashMap<Option<long>, PendingSelection> Entries, Option<PendingSelection> Popped)> _pending =
        Atom((HashMap<Option<long>, PendingSelection>(), Option<PendingSelection>.None));

    protected SelectionHost(CommandDefinition definition) {
        Body = new(definition);
        ignore(SelectionFrames.EnsureAttached());
    }

    internal CommandBody Body { get; }

    public sealed override Guid Id => Body.Id(this, GetType().Assembly, () => base.Id);

    public sealed override string EnglishName => Body.Definition.EnglishName;

    public sealed override string LocalName => Body.LocalName(this);

    protected sealed override string CommandContextHelpUrl => Body.HelpUrl;

    protected sealed override string GetHelpUrl(int localeId, bool forEmbeddedBrowser, bool searchLocalHelp)
        => Body.HelpUrlFor(new HelpRequest(localeId, forEmbeddedBrowser, searchLocalHelp));

    protected sealed override void OnHelp() => Body.Help();

    protected sealed override bool ReplayHistory(ReplayHistoryData replayData) => Body.Replay(replayData, base.ReplayHistory);

    protected sealed override Result RunCommand(RhinoDoc doc, RunMode mode) {
        Option<long> frame = SelectionFrames.Current;
        try {
            ignore(_pending.Swap(held => (held.Entries.Remove(frame), None)));
            return Body.Definition.Input is CommandInput.Selection ? base.RunCommand(doc, mode) : Body.Run(this, doc, mode, None);
        } finally {
            ignore(_pending.Swap(held => (held.Entries.Remove(frame), None)));
        }
    }

    protected sealed override bool SelFilter(RhinoObject rhObj) {
        Option<long> frame = SelectionFrames.Current;
        Option<uint> docSerial = Conversions.Serial(rhObj.Document);
        uint objectSerial = rhObj.RuntimeSerialNumber;
        LanguageExt.HashSet<long> live = SelectionFrames.Live;
        ignore(_pending.Swap(held => (held.Entries.Filter((key, _) => key != frame && key.Exists(live.Contains)), None)));
        return Answered(rhObj) switch {
            SelectionAnswer.Whole => true,
            SelectionAnswer.Subobjects { Indices: var indices } => Store(frame, new PendingSelection(
                docSerial, objectSerial, Some(indices.ToSeq().Filter(static index => !index.IsUnset()).Strict()))),
            SelectionAnswer.Skipped => Store(frame, new PendingSelection(docSerial, objectSerial, None)),
        };
    }

    protected sealed override bool SelSubObjectFilter(RhinoObject rhObj, List<ComponentIndex> indicesToSelect) {
        Option<long> frame = SelectionFrames.Current;
        Option<uint> docSerial = Conversions.Serial(rhObj.Document);
        uint objectSerial = rhObj.RuntimeSerialNumber;
        Option<PendingSelection> matched = _pending.Swap(held => (
            held.Entries.Remove(frame),
            held.Entries.Find(frame).Filter(entry => entry.DocumentSerial == docSerial && entry.ObjectSerial == objectSerial))).Popped;
        Seq<ComponentIndex> chosen = matched.Match(
            Some: static pending => pending.Subobjects.IfNone([]),
            None: () => Answered(rhObj) switch {
                SelectionAnswer.Subobjects { Indices: var indices } => indices.ToSeq().Filter(static index => !index.IsUnset()).Strict(),
                SelectionAnswer.Whole or SelectionAnswer.Skipped => [],
            });
        indicesToSelect.AddRange(chosen);
        return !chosen.IsEmpty;
    }

    private bool Store(Option<long> frame, PendingSelection pending) {
        ignore(_pending.Swap(held => (held.Entries.AddOrUpdate(frame, pending), None)));
        return false;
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

internal static class HostRegistration {
    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = nameof(RegisterCommand))]
    internal static extern bool RegisterCommand(PlugIn plugIn, Command command);
}

internal static class SelectionFrames {
    private static readonly Atom<Seq<long>> s_stack = Atom(Seq<long>());
    private static readonly Atom<long> s_next = Atom(0L);
    private static readonly Lazy<Unit> s_hooked = new(static () => {
        Command.BeginCommand += static (_, _) => {
            long token = s_next.Swap(static held => held + 1);
            ignore(s_stack.Swap(stack => token.Cons(stack)));
        };
        Command.EndCommand += static (_, _) => ignore(s_stack.Swap(static stack => stack.Tail));
        return unit;
    });

    internal static Option<long> Current => s_stack.Value.Head;

    internal static LanguageExt.HashSet<long> Live => toHashSet(s_stack.Value);

    internal static Unit EnsureAttached() => HostUtils.RunningInRhino ? s_hooked.Value : unit;
}

internal sealed class CommandBody(CommandDefinition definition) {
    private readonly Atom<Option<(PlugIn PlugIn, Option<HostSession> Session)>> _owner = Atom(Option<(PlugIn, Option<HostSession>)>.None);

    public CommandDefinition Definition { get; } = definition;

    public Fin<Guid> Bind(PlugIn owner, Command command) {
        Option<HostSession> session = Session.Assembly.Bind(Session.For)
            .ToOption().Filter(bound => bound.PlugIn.Exists(plugIn => ReferenceEquals(plugIn, owner)));
        ignore(_owner.Swap(_ => Some((owner, session))));
        Guid id = command.Id;
        return Fault.Unless(id != Guid.Empty, RhinoReason.Invalid, (Definition.EnglishName, id)).Map(_ => id);
    }

    public string LocalName(Command command)
        => (Optional(command.PlugIn).Map(static plugIn => plugIn.GetType().Assembly)
                || _owner.Value.Map(static owner => owner.PlugIn.GetType().Assembly)
                || Session.Assembly.ToOption())
            .Bind(assembly => Conversions.Present(Localization.LocalizeCommandName(Definition.EnglishName, assembly)))
            .IfNone(Definition.EnglishName);

    public string HelpUrl
        => Conversions.Unset(Definition.Help.Map(static string (topic) => topic)
            || _owner.Value.Bind(static owner => Conversions.Present(PlugIn.GetPlugInInfo(owner.PlugIn.Id)?.WebSite))
            || Session.Product.ToOption().Bind(static product => Optional(PlugIn.GetPlugInInfo(product))).Bind(static info => Conversions.Present(info.WebSite)));

    public string HelpUrlFor(HelpRequest request)
        => Definition.HelpUrl.Bind(resolve => resolve(request).Bind(Conversions.Present)).IfNone(() => HelpUrl);

    public Guid Id(Command command, Assembly assembly, Func<Guid> inherited)
        => (Definition.Id.Bind(Conversions.Present)
                || (Optional(command.PlugIn).Bind(static plugIn => Conversions.Present(plugIn.Id))
                    || _owner.Value.Bind(static owner => Conversions.Present(owner.PlugIn.Id))
                    || Session.Product.ToOption()
                    || Conversions.Identified(assembly).ToOption())
                    .Bind(owner => Definition.ResolveId(owner).ToOption()))
            .IfNone(inherited);

    public Unit Help()
        => ignore(Executed((Definition.Help.Map(static topic => topic.Show)
                || Definition.HelpUrl
                    .Bind(static resolve => resolve(new HelpRequest(Localization.CurrentLanguageId, EmbeddedBrowser: false, SearchLocalHelp: true)).Bind(Conversions.Present))
                    .Map(static url => Calls.Accepted(() => RhinoHelp.Show(url)).OnMainThread))
            .IfNone(() => IO.lift(() => _owner.Value.Map(static owner => owner.PlugIn).ToFin(Fault.Of(RhinoReason.Unavailable, typeof(PlugIn))) | Session.PlugIn)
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
        => _owner.Value.Bind(static owner => owner.Session)
            .Match(Some: owner => owner.Run(work, Definition.EnglishName), None: () => Session.Run(work, Definition.EnglishName));
}

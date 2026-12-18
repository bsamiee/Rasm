using System.Collections.Generic;
using System.Reflection;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.UI;
using Rhino;
using Rhino.Collections;
using Rhino.Commands;
using Rhino.DocObjects;
using Rhino.PlugIns;
using Rhino.UI;
using UUIDNext;

namespace Rasm.RhinoCommon.Commands;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record PromptState(string Text, string Default, Seq<LocalizeStringPair> Options);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ActiveCommands {
    public static IO<Seq<Guid>> Stack { get; } = IO.lift(ReadStack).OnMainThread;

    public static IO<Option<Guid>> Current => Stack.Map(static stack => stack.Last);

    public static Condition<Option<RhinoDoc>> IsCurrent(CommandDefinition command)
        => new(document => IO.lift(() => (
            HasDocument: document.ForAll(doc => doc.RuntimeSerialNumber == RhinoDoc.ActiveDoc?.RuntimeSerialNumber),
            Id: Command.LookupCommandId(command.EnglishName, searchForEnglishName: true)))
            .Bind(target => Current.Map(current => target.HasDocument && target.Id != Guid.Empty && current == Some(target.Id))).OnMainThread) {
            Changed = static _ => Changed.Signal(),
            Menus = true,
        };

    public static HostEvent<Seq<Guid>> Changed { get; } =
        (HostEvent.Of<CommandEventArgs>(static handler => Command.BeginCommand += handler, static handler => Command.BeginCommand -= handler)
            + HostEvent.Of<CommandEventArgs>(static handler => Command.EndCommand += handler, static handler => Command.EndCommand -= handler))
        .PerTurn().Choose(static _ => Some(ReadStack()));

    private static Seq<Guid> ReadStack() => Conversions.Rows(Command.GetCommandStack()).Strict();

    public static HostEvent<PromptState> Prompted { get; } =
        HostEvent.Of<CommandPromptChangedEventArgs>(static handler => RhinoApp.CommandPromptChanged += handler, static handler => RhinoApp.CommandPromptChanged -= handler)
            .Choose(static args => Some(new PromptState(
                args.Prompt,
                args.PromptDefault,
                Conversions.Rows(args.Options).Map(static option => new LocalizeStringPair(option.EnglishName, option.LocalName)).Strict())));

    public static IO<Seq<MostRecentCommandDescription>> Recent { get; } =
        IO.lift(static () => Conversions.Rows(Command.GetMostRecentCommands()).Strict()).OnMainThread;

    public static IO<Seq<string>> Names(bool english, bool loadedOnly) => IO.lift(() => Conversions.Rows(Command.GetCommandNames(english, loadedOnly)).Strict()).OnMainThread;

    public static IO<Style> StyleOf(Guid command) => IO.lift(() => Command.GetCommandStyle(command)).OnMainThread;

    public static IO<Unit> RunProxyCommand(RhinoDoc doc, IO<Unit> body) => IO.lift(Command.InCommand).Bind(running => running ? body : Proxied(doc, body)).OnMainThread;

    private static IO<Unit> Proxied(RhinoDoc doc, IO<Unit> body)
        => IO.env.Bind(scope => Calls.Captured<Unit>(deliver => IO.lift(() =>
            Command.RunProxyCommand((_, _, _) => {
                Fin<Unit> outcome = Session.Run(body.Scoped(Some(scope)));
                deliver(outcome);
                return outcome.ToResult().IfFail(Result.Failure);
            }, doc, data: null))));
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public abstract class DocumentHost(CommandDefinition definition) : Command {
    private readonly CommandBody _body = new(definition);

    public sealed override Guid Id => _body.Id(GetType().Assembly, () => base.Id);

    public sealed override string EnglishName => _body.Definition.EnglishName;

    public sealed override string LocalName => _body.LocalName;

    protected sealed override string CommandContextHelpUrl => _body.HelpUrl;

    protected sealed override void OnHelp() => _body.Help();

    protected sealed override bool ReplayHistory(ReplayHistoryData replayData) => _body.Replay(replayData, base.ReplayHistory);

    protected sealed override Result RunCommand(RhinoDoc doc, RunMode mode) => _body.Run(this, doc, mode, _body.Definition.Input is CommandInput.Document input ? Some(input.Body) : None);
}

public abstract class SelectionHost(CommandDefinition definition) : SelCommand {
    private readonly CommandBody _body = new(definition);
    private (uint Serial, SelectionAnswer Answer)? _rejected;

    public sealed override Guid Id => _body.Id(GetType().Assembly, () => base.Id);

    public sealed override string EnglishName => _body.Definition.EnglishName;

    public sealed override string LocalName => _body.LocalName;

    protected sealed override string CommandContextHelpUrl => _body.HelpUrl;

    protected sealed override void OnHelp() => _body.Help();

    protected sealed override bool ReplayHistory(ReplayHistoryData replayData) => _body.Replay(replayData, base.ReplayHistory);

    protected sealed override Result RunCommand(RhinoDoc doc, RunMode mode) {
        _rejected = null;
        return _body.Definition.Input is CommandInput.Selection ? base.RunCommand(doc, mode) : _body.Run(this, doc, mode, None);
    }

    protected sealed override bool SelFilter(RhinoObject rhObj) {
        _rejected = null;
        SelectionAnswer answer = Answered(rhObj);
        bool whole = answer is SelectionAnswer.Whole;
        _rejected = whole ? null : (rhObj.RuntimeSerialNumber, answer);
        return whole;
    }

    protected sealed override bool SelSubObjectFilter(RhinoObject rhObj, List<ComponentIndex> indicesToSelect) {
        (uint Serial, SelectionAnswer Answer)? rejected = _rejected;
        _rejected = null;
        return (rejected is (var serial, var answer) && serial == rhObj.RuntimeSerialNumber ? answer : Answered(rhObj)) switch {
            SelectionAnswer.Subobjects { Indices: var indices } => fun(() => indicesToSelect.AddRange(indices))().Return(anything: true),
            SelectionAnswer.Whole or SelectionAnswer.Skipped => false,
        };
    }

    private SelectionAnswer Answered(RhinoObject rhObj) => _body.Definition.Input is CommandInput.Selection { Filter: var filter } ? filter(rhObj) : new SelectionAnswer.Skipped();
}

public abstract class TransformationHost(CommandDefinition definition) : TransformCommand {
    private readonly CommandBody _body = new(definition);

    public sealed override Guid Id => _body.Id(GetType().Assembly, () => base.Id);

    public sealed override string EnglishName => _body.Definition.EnglishName;

    public sealed override string LocalName => _body.LocalName;

    protected sealed override string CommandContextHelpUrl => _body.HelpUrl;

    protected sealed override void OnHelp() => _body.Help();

    protected sealed override bool ReplayHistory(ReplayHistoryData replayData) => _body.Replay(replayData, base.ReplayHistory);

    protected sealed override Result RunCommand(RhinoDoc doc, RunMode mode)
        => _body.Run(this, doc, mode, _body.Definition.Input is CommandInput.Transformation input
            ? Some<Func<CommandRun, IO<Unit>>>(run => Transformed(input, run))
            : None);

    private IO<Unit> Transformed(CommandInput.Transformation input, CommandRun run)
        => (from list in use(static () => new TransformObjectList())
            from selected in IO.lift(() => {
                string prompt = LocalText.Of(input.Prompt).Local;
                return (input.Filter is ObjectType.AnyObject ? SelectObjects(prompt, list) : SelectObjects(prompt, input.Filter, list)).ToFin(input.Prompt);
            })
            from moved in input.Body(run, list)
            from applied in IO.lift(() => Fault.Unless(moved.Xform.IsValid, RhinoReason.Invalid, moved.Xform))
                >> IO.lift(() => TransformObjects(list, moved.Xform, moved.Copy, input.AutoHistory)).OnMainThread
            select unit).Bracket();
}

internal sealed class DocumentCommand(CommandDefinition definition) : DocumentHost(definition);

internal sealed class SelectionCommand(CommandDefinition definition) : SelectionHost(definition);

internal sealed class TransformationCommand(CommandDefinition definition) : TransformationHost(definition);

internal sealed class CommandBody(CommandDefinition definition) {
    public CommandDefinition Definition { get; } = definition;

    public string LocalName => Session.Assembly.Map(assembly => Localization.LocalizeCommandName(Definition.EnglishName, assembly)).IfFail(Definition.EnglishName);

    public string HelpUrl
        => Conversions.Unset(Definition.Help.Map(static string (topic) => topic)
            || Session.Product.ToOption().Bind(static product => Optional(PlugIn.GetPlugInInfo(product))).Bind(static info => Conversions.Present(info.WebSite)));

    public Guid Id(Assembly assembly, Func<Guid> inherited)
        => (Session.Product | Conversions.Identified(assembly))
            .Map(owner => Uuid.NewNameBased(owner, Definition.EnglishName)).IfFail(_ => inherited());

    public Unit Help()
        => ignore(Session.Run(Definition.Help.Map(static topic => topic.Show)
            .IfNone(static () => IO.lift(Session.PlugIn).Bind(static host => Calls.Accepted(() => host.DisplayHelp(windowHandle: 0)))), Definition.EnglishName));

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

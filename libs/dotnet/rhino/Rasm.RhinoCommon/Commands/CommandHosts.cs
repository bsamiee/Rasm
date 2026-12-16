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

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class CommandBody(CommandDefinition definition) {
    public CommandDefinition Definition { get; } = definition;

    public string LocalName => Session.PlugIn.Map(plugIn => Localization.LocalizeCommandName(Definition.EnglishName, plugIn)).IfFail(Definition.EnglishName);

    public string HelpUrl
        => Conversions.Unset(Definition.Help.Map(static string (topic) => topic)
            || Session.PlugIn.ToOption().Bind(static plugIn => Optional(PlugIn.GetPlugInInfo(plugIn.Id))).Bind(static info => Conversions.Present(info.WebSite)));

    public Guid Id(Assembly assembly, Guid inherited)
        => (Session.PlugIn.Map(static plugIn => plugIn.Id) | Conversions.Identified(assembly)).Map(owner => Uuid.NewNameBased(owner, Definition.EnglishName)).IfFail(inherited);

    public Unit Help()
        => ignore(Session.Run(Definition.Help.Map(static topic => topic.Show)
            .IfNone(static () => IO.lift(Session.PlugIn).Bind(static host => Products.Accepted(() => host.DisplayHelp(windowHandle: 0)))), Definition.EnglishName));

    public bool Replay(ReplayHistoryData data, Func<ReplayHistoryData, bool> inherited)
        => Session.Run(Definition.History.Map(history => history.Replay(data).Map(static _ => true)).IfNone(() => IO.lift(() => inherited(data))), Definition.EnglishName)
            .IfFail(alternative: false);

    public Result Run(Command command, RhinoDoc doc, RunMode mode)
        => Session.Run(
                (Definition.Input, command) switch {
                    (CommandInput.Document { Body: var body }, DocumentHost) => body(new CommandRun(doc, mode, command)),
                    (CommandInput.Selection, SelectionHost) => unitIO,
                    (CommandInput.Transformation transformation, TransformationHost moving) => moving.Transformed(transformation, doc, mode),
                    (CommandInput.Document or CommandInput.Selection or CommandInput.Transformation, _)
                        => IO.fail<Unit>(Fault.Of(RhinoReason.Mismatched, (Definition.EnglishName, command.GetType()))),
                },
                Definition.EnglishName)
            .ToResult()
            .IfFail(Result.Failure);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ActiveCommands {
    public static HostEvent<Seq<Guid>> Changed { get; } =
        (HostEvent.Of<CommandEventArgs>(static handler => Command.BeginCommand += handler, static handler => Command.BeginCommand -= handler)
            + HostEvent.Of<CommandEventArgs>(static handler => Command.EndCommand += handler, static handler => Command.EndCommand -= handler))
        .Choose(static _ => Some(Conversions.Rows(Command.GetCommandStack())));

    public static HostEvent<PromptState> Prompted { get; } =
        HostEvent.Of<CommandPromptChangedEventArgs>(static handler => RhinoApp.CommandPromptChanged += handler, static handler => RhinoApp.CommandPromptChanged -= handler)
            .Choose(static args => Some(new PromptState(
                args.Prompt,
                args.PromptDefault,
                Conversions.Rows(args.Options).Map(static option => new LocalizeStringPair(option.EnglishName, option.LocalName)).Strict())));

    public static IO<Seq<MostRecentCommandDescription>> Recent { get; } = IO.lift(static () => Conversions.Rows(Command.GetMostRecentCommands()));

    public static IO<Seq<string>> Names(bool english, bool loadedOnly) => IO.lift(() => Conversions.Rows(Command.GetCommandNames(english, loadedOnly)));

    public static IO<Style> StyleOf(Guid command) => IO.lift(() => Command.GetCommandStyle(command));

    public static IO<Unit> RunProxyCommand(RhinoDoc doc, IO<Unit> body)
        => IO.lift(Command.InCommand).Bind(running => iff(
            running,
            body,
            Products.Captured<RhinoDoc, Unit>(deliver => Command.RunProxyCommand((proxied, _, _) => fun(deliver)(proxied).Return(Result.Success), doc, data: null), _ => body)).As());
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public abstract class DocumentHost(CommandDefinition definition) : Command {
    private readonly CommandBody _body = new(definition);

    public sealed override Guid Id => _body.Id(GetType().Assembly, base.Id);

    public sealed override string EnglishName => _body.Definition.EnglishName;

    public sealed override string LocalName => _body.LocalName;

    protected sealed override string CommandContextHelpUrl => _body.HelpUrl;

    protected sealed override void OnHelp() => _body.Help();

    protected sealed override bool ReplayHistory(ReplayHistoryData replayData) => _body.Replay(replayData, base.ReplayHistory);

    protected sealed override Result RunCommand(RhinoDoc doc, RunMode mode) => _body.Run(this, doc, mode);
}

public abstract class SelectionHost(CommandDefinition definition) : SelCommand {
    private readonly CommandBody _body = new(definition);
    private readonly Atom<(uint Of, SelectionAnswer Answer)> _last = Atom<(uint Of, SelectionAnswer Answer)>((0u, new SelectionAnswer.Skipped()));

    public sealed override Guid Id => _body.Id(GetType().Assembly, base.Id);

    public sealed override string EnglishName => _body.Definition.EnglishName;

    public sealed override string LocalName => _body.LocalName;

    protected sealed override string CommandContextHelpUrl => _body.HelpUrl;

    protected sealed override void OnHelp() => _body.Help();

    protected sealed override bool ReplayHistory(ReplayHistoryData replayData) => _body.Replay(replayData, base.ReplayHistory);

    protected sealed override Result RunCommand(RhinoDoc doc, RunMode mode) => _body.Run(this, doc, mode);

    protected sealed override bool SelFilter(RhinoObject rhObj)
        => Answered(rhObj) is var answer && _last.Swap(_ => (rhObj.RuntimeSerialNumber, answer)).Answer is SelectionAnswer.Whole;

    protected sealed override bool SelSubObjectFilter(RhinoObject rhObj, List<ComponentIndex> indicesToSelect)
        => (_last.Value is (var of, var answer) && of == rhObj.RuntimeSerialNumber ? answer : Answered(rhObj)) switch {
            SelectionAnswer.Subobjects { Indices: var indices } => fun(() => indicesToSelect.AddRange(indices))().Return(anything: true),
            SelectionAnswer.Whole or SelectionAnswer.Skipped => false,
        };

    private SelectionAnswer Answered(RhinoObject rhObj)
        => _body.Definition.Input switch {
            CommandInput.Selection { Filter: var filter } => filter(rhObj),
            CommandInput.Document or CommandInput.Transformation => new SelectionAnswer.Skipped(),
        };
}

public abstract class TransformationHost(CommandDefinition definition) : TransformCommand {
    private readonly CommandBody _body = new(definition);

    public sealed override Guid Id => _body.Id(GetType().Assembly, base.Id);

    public sealed override string EnglishName => _body.Definition.EnglishName;

    public sealed override string LocalName => _body.LocalName;

    protected sealed override string CommandContextHelpUrl => _body.HelpUrl;

    protected sealed override void OnHelp() => _body.Help();

    protected sealed override bool ReplayHistory(ReplayHistoryData replayData) => _body.Replay(replayData, base.ReplayHistory);

    protected sealed override Result RunCommand(RhinoDoc doc, RunMode mode) => _body.Run(this, doc, mode);

    internal IO<Unit> Transformed(CommandInput.Transformation input, RhinoDoc doc, RunMode mode)
        => (from list in use(static () => new TransformObjectList())
            from selected in IO.lift(() => SelectObjects(LocalText.Of(input.Prompt).Local, input.Filter, list).ToFin(input.Prompt))
            from moved in input.Body(new CommandRun(doc, mode, this), list)
            from applied in IO.lift(() => TransformObjects(list, moved.Xform, moved.Copy, autoHistory: true))
            select unit).Bracket();
}

internal sealed class DocumentCommand(CommandDefinition definition) : DocumentHost(definition);

internal sealed class SelectionCommand(CommandDefinition definition) : SelectionHost(definition);

internal sealed class TransformationCommand(CommandDefinition definition) : TransformationHost(definition);

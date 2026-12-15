using System.Collections.Generic;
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

internal sealed class CommandBody(CommandDefinition definition, PlugIn host) {
    private readonly PlugIn _host = host;

    public CommandBody(CommandDefinition definition) : this(definition, Session.PlugIn.ThrowIfFail()) { }

    public CommandDefinition Definition { get; } = definition;

    public Guid Id { get; } = Uuid.NewNameBased(host.Id, definition.EnglishName);

    public string LocalName => Localization.LocalizeCommandName(Definition.EnglishName, _host);

    public string HelpUrl
        => Conversions.Unset(Definition.Help.Map(static string (topic) => topic) || Optional(PlugIn.GetPlugInInfo(_host.Id)).Bind(static info => Conversions.Present(info.WebSite)));

    public Unit Help()
        => ignore(Session.Run(Definition.Help.Map(static topic => topic.Show).IfNone(() => Products.Accepted(() => _host.DisplayHelp(windowHandle: 0))), Definition.EnglishName));

    public bool Replay(ReplayHistoryData data, Func<ReplayHistoryData, bool> inherited)
        => Session.Run(Definition.History.Map(history => history.Replay(data).Map(static _ => true)).IfNone(() => IO.lift(() => inherited(data))), Definition.EnglishName)
            .IfFail(false);

    public Result Run(Command command, RhinoDoc doc, RunMode mode)
        => Session.Run(
                (Definition.Input, command) switch {
                    (CommandInput.Document { Body: var body }, DocumentHost) => body(new CommandRun(doc, mode, command)),
                    (CommandInput.Selection or CommandInput.Subobjects, SelCommand) => unitIO,
                    (CommandInput.Transformation transformation, TransformationHost moving) => moving.Transformed(transformation, doc, mode),
                    (CommandInput.Document or CommandInput.Selection or CommandInput.Subobjects or CommandInput.Transformation, _)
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
            Products.Captured<RhinoDoc, Unit>(
                deliver => Command.RunProxyCommand((proxied, _, _) => fun(deliver)(proxied).Return(Result.Success), doc, data: null),
                _ => body)).As());
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public abstract class DocumentHost(CommandDefinition definition) : Command {
    private readonly CommandBody _body = new(definition);

    public sealed override Guid Id => _body.Id;

    public sealed override string EnglishName => _body.Definition.EnglishName;

    public sealed override string LocalName => _body.LocalName;

    protected sealed override string CommandContextHelpUrl => _body.HelpUrl;

    protected sealed override void OnHelp() => _body.Help();

    protected sealed override bool ReplayHistory(ReplayHistoryData replayData) => _body.Replay(replayData, base.ReplayHistory);

    protected sealed override Result RunCommand(RhinoDoc doc, RunMode mode) => _body.Run(this, doc, mode);
}

public abstract class SelectionHost(CommandDefinition definition) : SelCommand {
    private readonly CommandBody _body = new(definition);

    public sealed override Guid Id => _body.Id;

    public sealed override string EnglishName => _body.Definition.EnglishName;

    public sealed override string LocalName => _body.LocalName;

    protected sealed override string CommandContextHelpUrl => _body.HelpUrl;

    protected sealed override void OnHelp() => _body.Help();

    protected sealed override bool ReplayHistory(ReplayHistoryData replayData) => _body.Replay(replayData, base.ReplayHistory);

    protected sealed override Result RunCommand(RhinoDoc doc, RunMode mode) => _body.Run(this, doc, mode);

    protected sealed override bool SelFilter(RhinoObject rhObj)
        => _body.Definition.Input switch {
            CommandInput.Selection { Filter: var filter } => filter(rhObj),
            CommandInput.Document or CommandInput.Subobjects or CommandInput.Transformation => false,
        };

    protected sealed override bool SelSubObjectFilter(RhinoObject rhObj, List<ComponentIndex> indicesToSelect) => false;
}

public abstract class SubobjectsHost(CommandDefinition definition) : SelCommand {
    private readonly CommandBody _body = new(definition);
    private readonly Atom<(uint Of, SelectionAnswer Answer)> _last = Atom<(uint Of, SelectionAnswer Answer)>((0u, new SelectionAnswer.Skipped()));

    public sealed override Guid Id => _body.Id;

    public sealed override string EnglishName => _body.Definition.EnglishName;

    public sealed override string LocalName => _body.LocalName;

    protected sealed override string CommandContextHelpUrl => _body.HelpUrl;

    protected sealed override void OnHelp() => _body.Help();

    protected sealed override bool ReplayHistory(ReplayHistoryData replayData) => _body.Replay(replayData, base.ReplayHistory);

    protected sealed override Result RunCommand(RhinoDoc doc, RunMode mode) => _body.Run(this, doc, mode);

    protected sealed override bool SelFilter(RhinoObject rhObj) => _last.Swap(_ => (rhObj.RuntimeSerialNumber, Answered(rhObj))).Answer is SelectionAnswer.Whole;

    protected sealed override bool SelSubObjectFilter(RhinoObject rhObj, List<ComponentIndex> indicesToSelect)
        => ((_last.Value is var last && last.Of == rhObj.RuntimeSerialNumber) ? last.Answer : Answered(rhObj)) switch {
            SelectionAnswer.Subobjects { Indices: var indices } => fun(() => indicesToSelect.AddRange(indices))().Return(true),
            SelectionAnswer.Whole or SelectionAnswer.Skipped => false,
        };

    private SelectionAnswer Answered(RhinoObject rhObj)
        => _body.Definition.Input switch {
            CommandInput.Subobjects { Filter: var filter } => filter(rhObj),
            CommandInput.Document or CommandInput.Selection or CommandInput.Transformation => new SelectionAnswer.Skipped(),
        };
}

public abstract class TransformationHost(CommandDefinition definition) : TransformCommand {
    private readonly CommandBody _body = new(definition);

    public sealed override Guid Id => _body.Id;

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

internal sealed class SubobjectsCommand(CommandDefinition definition) : SubobjectsHost(definition);

internal sealed class TransformationCommand(CommandDefinition definition) : TransformationHost(definition);

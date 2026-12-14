using System.Collections.Generic;
using Rhino;
using Rhino.Collections;
using Rhino.Commands;
using Rhino.DocObjects;
using Rhino.PlugIns;
using Rhino.UI;
using UUIDNext;

namespace Rasm.RhinoCommon.Commands;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class CommandBody<TInput>(CommandDefinition<TInput> definition) where TInput : CommandInput, ICommandInput<TInput> {

    // --- [IDENTITY]

    private readonly PlugIn _host = Session.PlugIn;

    public CommandDefinition<TInput> Definition => definition;

    public Guid Id { get; } = Uuid.NewNameBased(Session.PlugIn.Id, definition.EnglishName);

    public string LocalName => Localization.LocalizeCommandName(definition.EnglishName, _host);

    // --- [HELP]

    public string HelpUrl => Conversions.Unset(Optional(PlugIn.GetPlugInInfo(_host.Id)).Bind(static info => Conversions.Present(info.WebSite)));

    public void Help()
        => Session.Run(definition.Help.Match(Some: static topic => topic.Show, None: () => IO.lift(() => ignore(_host.DisplayHelp(windowHandle: 0)))), member: definition.EnglishName);

    // --- [EXECUTION]

    public Result Run(IO<Unit> body) => Session.Operation($"{nameof(Command)}.{definition.EnglishName}", Results.Of(body), Result.Failure);

    public bool Replay(ReplayHistoryData data, Func<ReplayHistoryData, bool> inherited)
        => Session.Run(
            definition.History.Match(
                Some: row => row.Replay(data).Map(value: true),
                None: () => IO.lift(() => inherited(data))),
            failed: false,
            member: definition.EnglishName);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public abstract class RunHost(CommandDefinition<CommandInput.Run> definition) : Command {
    private readonly CommandBody<CommandInput.Run> _body = new(definition);

    public sealed override Guid Id => _body.Id;

    public sealed override string EnglishName => _body.Definition.EnglishName;

    public sealed override string LocalName => _body.LocalName;

    protected sealed override string CommandContextHelpUrl => _body.HelpUrl;

    protected sealed override void OnHelp() => _body.Help();

    protected sealed override bool ReplayHistory(ReplayHistoryData replayData) => _body.Replay(replayData, base.ReplayHistory);

    protected sealed override Result RunCommand(RhinoDoc doc, RunMode mode) => _body.Run(IO.lift(() => _body.Definition.Input.Body(doc, mode, this)).Flatten());
}

public abstract class SelCommandHost<TInput> : SelCommand where TInput : CommandInput, ICommandInput<TInput> {
    private protected SelCommandHost(CommandDefinition<TInput> definition) => Body = new(definition);

    public sealed override Guid Id => Body.Id;

    public sealed override string EnglishName => Body.Definition.EnglishName;

    public sealed override string LocalName => Body.LocalName;

    private protected CommandBody<TInput> Body { get; }

    protected sealed override string CommandContextHelpUrl => Body.HelpUrl;

    protected sealed override void OnHelp() => Body.Help();

    protected sealed override bool ReplayHistory(ReplayHistoryData replayData) => Body.Replay(replayData, base.ReplayHistory);
}

public abstract class SelectionHost(CommandDefinition<CommandInput.Selection> definition) : SelCommandHost<CommandInput.Selection>(definition) {
    protected sealed override bool SelFilter(RhinoObject rhObj) => Body.Definition.Input.Filter(rhObj);
}

public abstract class SubobjectsHost(CommandDefinition<CommandInput.Subobjects> definition) : SelCommandHost<CommandInput.Subobjects>(definition) {
    private readonly Atom<(uint Of, SelectionAnswer Answer)> _last = Atom<(uint Of, SelectionAnswer Answer)>((0u, new SelectionAnswer.Skipped()));

    protected sealed override bool SelFilter(RhinoObject rhObj) => _last.Swap(_ => (rhObj.RuntimeSerialNumber, Body.Definition.Input.Filter(rhObj))).Answer is SelectionAnswer.Whole;

    protected sealed override bool SelSubObjectFilter(RhinoObject rhObj, List<ComponentIndex> indicesToSelect)
        => (_last.Value is var last && last.Of == rhObj.RuntimeSerialNumber ? last.Answer : Body.Definition.Input.Filter(rhObj)).Switch(
            indicesToSelect,
            whole: static (_, _) => false,
            subobjects: static (selected, parts) => {
                selected.AddRange(parts.Indices);
                return true;
            },
            skipped: static (_, _) => false);
}

public abstract class TransformationHost(CommandDefinition<CommandInput.Transformation> definition) : TransformCommand {
    private readonly CommandBody<CommandInput.Transformation> _body = new(definition);

    public sealed override Guid Id => _body.Id;

    public sealed override string EnglishName => _body.Definition.EnglishName;

    public sealed override string LocalName => _body.LocalName;

    protected sealed override string CommandContextHelpUrl => _body.HelpUrl;

    protected sealed override void OnHelp() => _body.Help();

    protected sealed override bool ReplayHistory(ReplayHistoryData replayData) => _body.Replay(replayData, base.ReplayHistory);

    protected sealed override Result RunCommand(RhinoDoc doc, RunMode mode)
        => _body.Run(
            (from list in use(static () => new TransformObjectList())
             from selected in IO.lift(Results.Ended(SelectObjects(LocalText.Of(_body.Definition.Input.Prompt).Local, _body.Definition.Input.Filter, list)))
             from moved in _body.Definition.Input.Body(doc, mode, list)
             from applied in IO.lift(() => TransformObjects(list, moved.Xform, moved.Copy, autoHistory: true))
             select unit).Bracket());
}

internal sealed class PlainRunCommand(CommandDefinition<CommandInput.Run> definition) : RunHost(definition);

internal sealed class PlainSelectionCommand(CommandDefinition<CommandInput.Selection> definition) : SelectionHost(definition);

internal sealed class PlainSubobjectsCommand(CommandDefinition<CommandInput.Subobjects> definition) : SubobjectsHost(definition);

internal sealed class PlainTransformationCommand(CommandDefinition<CommandInput.Transformation> definition) : TransformationHost(definition);

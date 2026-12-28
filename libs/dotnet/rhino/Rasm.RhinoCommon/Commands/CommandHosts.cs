using System.Collections.Generic;
using System.Diagnostics;
using System.Reflection.Emit;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Notices;
using Rasm.RhinoCommon.UI.Views;
using Rasm.Traversals;
using Rhino;
using Rhino.Collections;
using Rhino.Commands;
using Rhino.DocObjects;
using Rhino.PlugIns;
using Rhino.UI;

namespace Rasm.RhinoCommon.Commands;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record CommandBody(CommandDefinition Definition, HostSession Owner, Guid Id) {
    public string LocalName => Conversions.Present(Localization.LocalizeCommandName(Definition.EnglishName, Owner.Assembly)).IfNone(Definition.EnglishName);

    public string HelpUrl(int localeId, bool embeddedBrowser, bool searchLocalHelp)
        => Conversions.Unset(HelpTopic.Of(Definition.Help((localeId, embeddedBrowser, searchLocalHelp)))
                .Bind(topic => Conversions.Present(RhinoHelp.GetHelpUrl(topic, localeId, embeddedBrowser, searchLocalHelp)))
            || Owner.Product.ToOption().Bind(static id => Conversions.Present(PlugIn.GetPlugInInfo(id)?.WebSite)));

    public bool Replay(ReplayHistoryData data, Func<ReplayHistoryData, bool> inherited)
        => Owner.Run(Definition.History.Map(history => history.Replay(data).Map(static _ => true)).IfNone(() => IO.lift(() => inherited(data))), Definition.EnglishName)
            .IfFail(alternative: false);

    public Result Run(Command command, RhinoDoc doc, RunMode mode, Func<CommandRun, IO<Unit>> body)
        => Owner.Run(unitIO.Bind(_ => body(new CommandRun(doc, mode, command))).ToResult()
            | @catch(static error => error.IsExpected && !error.IsCancellation, error => Refused(doc, error)), Definition.EnglishName).IfFail(Result.Failure);

    private IO<Result> Refused(RhinoDoc doc, Error error)
        => from told in (error is ManyErrors many ? many.Errors : Seq(error)).IterM(each => Notice.Tell(Definition.Refusal(doc, each)))
           from traced in IO.lift(() => Activity.Current.Failed(error))
           select Result.Failure;
}

internal abstract class DocumentHost(CommandBody body, Func<CommandRun, IO<Unit>> run) : Command {
    public sealed override Guid Id => body.Id;

    public sealed override string EnglishName => body.Definition.EnglishName;

    public sealed override string LocalName => body.LocalName;

    protected sealed override string GetHelpUrl(int localeId, bool forEmbeddedBrowser, bool searchLocalHelp) => body.HelpUrl(localeId, forEmbeddedBrowser, searchLocalHelp);

    protected sealed override bool ReplayHistory(ReplayHistoryData replayData) => body.Replay(replayData, base.ReplayHistory);

    protected sealed override Result RunCommand(RhinoDoc doc, RunMode mode) => body.Run(this, doc, mode, run);
}

internal abstract class SelectionHost(CommandBody body, Func<RhinoObject, bool> filter, Func<RhinoObject, Seq<ComponentIndex>> parts) : SelCommand {
    public sealed override Guid Id => body.Id;

    public sealed override string EnglishName => body.Definition.EnglishName;

    public sealed override string LocalName => body.LocalName;

    protected sealed override string GetHelpUrl(int localeId, bool forEmbeddedBrowser, bool searchLocalHelp) => body.HelpUrl(localeId, forEmbeddedBrowser, searchLocalHelp);

    protected sealed override bool ReplayHistory(ReplayHistoryData replayData) => body.Replay(replayData, base.ReplayHistory);

    protected sealed override bool SelFilter(RhinoObject rhObj) => filter(rhObj);

    protected sealed override bool SelSubObjectFilter(RhinoObject rhObj, List<ComponentIndex> indicesToSelect) {
        Seq<ComponentIndex> chosen = parts(rhObj).Choose(Conversions.Present).Strict();
        indicesToSelect.AddRange(chosen);
        return !chosen.IsEmpty;
    }
}

internal abstract class TransformationHost(CommandBody body, string prompt, Func<CommandRun, TransformObjectList, IO<(Transform Xform, bool Copy)>> move,
    ObjectType filter, bool autoHistory, bool resetGripsOnCopy) : TransformCommand {
    public sealed override Guid Id => body.Id;

    public sealed override string EnglishName => body.Definition.EnglishName;

    public sealed override string LocalName => body.LocalName;

    protected sealed override string GetHelpUrl(int localeId, bool forEmbeddedBrowser, bool searchLocalHelp) => body.HelpUrl(localeId, forEmbeddedBrowser, searchLocalHelp);

    protected sealed override bool ReplayHistory(ReplayHistoryData replayData) => body.Replay(replayData, base.ReplayHistory);

    protected sealed override Result RunCommand(RhinoDoc doc, RunMode mode) => body.Run(this, doc, mode, Transformed);

    private IO<Unit> Transformed(CommandRun run)
        => (from list in use(static () => new TransformObjectList())
            from selected in IO.lift(() => {
                string shown = LocalText.Of(prompt).Local;
                return (filter is ObjectType.AnyObject ? SelectObjects(shown, list) : SelectObjects(shown, filter, list))
                    .ToFin(prompt)
                    .Bind(_ => Fault.Unless(list.Count > 0, RhinoReason.Nothing, prompt));
            })
            from moved in move(run, list)
            from applied in IO.lift(() => Fault.Unless(moved.Xform.IsValid, RhinoReason.Invalid, moved.Xform))
                >> IO.lift(() => TransformObjects(list, moved.Xform, moved.Copy, autoHistory))
                >> IO.lift(() => moved.Copy && resetGripsOnCopy && list.GripCount > 0).Bind(reset => when(reset, IO.lift(() => ResetGrips(list))).As())
            select unit).Bracket().OnMainThread;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class CommandHosts {
    internal static Command Create<THost>(CommandBody body, params Seq<object> bound) where THost : Command
        => (Command)Activator.CreateInstance(HostTypes.Derived<THost>(body.Definition.EnglishName,
            new CustomAttributeBuilder(typeof(CommandStyleAttribute).GetConstructors()[0], [body.Definition.Style]), [body, .. bound]))!;
}

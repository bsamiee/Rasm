using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.Reflection.Emit;
using Microsoft.VisualStudio.Threading;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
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
        => Conversions.Unset(ViewCatalog.Topic(Definition.Help((localeId, embeddedBrowser, searchLocalHelp)))
                .Bind(topic => Conversions.Present(RhinoHelp.GetHelpUrl(topic, localeId, embeddedBrowser, searchLocalHelp)))
            || Owner.Product.ToOption().Bind(static id => Conversions.Present(PlugIn.GetPlugInInfo(id)?.WebSite)));

    public bool Replay(ReplayHistoryData data, Func<ReplayHistoryData, bool> inherited)
        => Owner.Run(Definition.History.Map(history => history.Replay(data).Map(static _ => true)).IfNone(() => IO.lift(() => inherited(data))), Definition.EnglishName)
            .IfFail(alternative: false);

    public Result Run(Command command, RhinoDoc doc, RunMode mode, Func<CommandRun, IO<Unit>> body)
        => Answered(doc, Definition.Allowed.Bind(_ => body(new CommandRun(doc, mode, command))).ToResult(), Result.Failure);

    public bool Allows(RhinoDoc doc) => Answered(doc, Definition.Allowed.Map(static _ => true), refused: false);

    private T Answered<T>(RhinoDoc doc, IO<T> work, T refused)
        => Owner.Run(work | @catch(static error => error.IsExpected && !error.IsCancellation, error =>
            from told in (error is ManyErrors many ? many.Errors : Seq(error)).IterM(each => Notice.Tell(Definition.Refusal(doc, each)))
            from traced in IO.lift(() => Activity.Current.Failed(error))
            select refused), Definition.EnglishName).IfFail(refused);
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
    private bool _allowed;

    [Description("Rhino asks for one object after another and never runs the command itself, so its rule is asked once as it begins")]
    internal IO<Unit> Beginning
        => RhinoCommands.Began.Choose(args => args.CommandId == Id ? Optional(args.Document) : None).Within(doc => IO.lift(() => { _allowed = body.Allows(doc); }));

    public sealed override Guid Id => body.Id;

    public sealed override string EnglishName => body.Definition.EnglishName;

    public sealed override string LocalName => body.LocalName;

    protected sealed override string GetHelpUrl(int localeId, bool forEmbeddedBrowser, bool searchLocalHelp) => body.HelpUrl(localeId, forEmbeddedBrowser, searchLocalHelp);

    protected sealed override bool ReplayHistory(ReplayHistoryData replayData) => body.Replay(replayData, base.ReplayHistory);

    protected sealed override bool SelFilter(RhinoObject rhObj) => _allowed && filter(rhObj);

    protected sealed override bool SelSubObjectFilter(RhinoObject rhObj, List<ComponentIndex> indicesToSelect) {
        Seq<ComponentIndex> chosen = _allowed ? parts(rhObj).Choose(Conversions.Present).Strict() : [];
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

internal static class CommandInvocation {
    private static readonly AsyncSemaphore s_gate = new(1);
    private static readonly System.Threading.AsyncLocal<int> s_depth = new();

    internal static IO<Unit> RunFromMenu(RhinoDoc open, string text)
        => IO.lift(() => Fault.Unless(open.RuntimeSerialNumber == RhinoDoc.ActiveDoc?.RuntimeSerialNumber, RhinoReason.Mismatched, open.RuntimeSerialNumber)
            .Bind(_ => Guarded(() => RhinoApp.RunMenuScript(text), text))
            .Bind(accepted => Fault.Unless(accepted, RhinoReason.Declined, text))).OnMainThread;

    [Description("Runs a macro and answers with the result of its last command. One that still waits, for a person or for the command it was started from, is Unfinished")]
    internal static IO<Result> Completed(RhinoDoc doc, Macro macro, Option<string> display, bool echo)
        => IO.lift(() => macro.Text).Bind(text => Serialized(OpenDocument(doc).Bind(open => {
            uint serial = open.RuntimeSerialNumber;
            Option<Guid> target = Conversions.Present(Command.LookupCommandId(macro.Chain[^1].Command, searchForEnglishName: true));
            return (from seen in atomIO(Option<Result>.None)
                    from ended in RhinoCommands.Ended.In(open).Subscribe(args => ignore(seen.Swap(held => target == Some(args.CommandId) ? Some(args.CommandResult) : held)))
                    from submitted in Submitted(open, macro, text, display, echo)
                    from result in IO.lift(() => (submitted || seen.Value).ToFin(Fault.Of(target.IsSome ? RhinoReason.Unfinished : RhinoReason.Unknown, macro.Command)))
                    from alive in IO.lift(() => Fault.Unless(RhinoDoc.Live(serial).IsSome, RhinoReason.Unavailable, serial))
                    select result).Bracket()
                .MapFail(error => RhinoDoc.Live(serial).IsSome ? error : Fault.Of(RhinoReason.Unavailable, serial, inner: error));
        })));

    private static IO<Option<Result>> Submitted(RhinoDoc open, Macro macro, string text, Option<string> display, bool echo)
        => macro.Steps.IsEmpty && macro.Then.IsNone && macro.Entry != MacroEntry.Nested && display.IsNone && !echo
            && Conversions.Present(Command.LookupCommandId(macro.Command, searchForEnglishName: true)).Exists(id =>
                !Command.InCommand() || (macro.Entry != MacroEntry.Cancelling && Command.GetCommandStyle(id).HasFlag(Style.Transparent)))
            ? IO.lift(() => Guarded(() => RhinoApp.ExecuteCommand(open, (macro.Scripted ? "_-" : "_") + macro.Command), macro.Command)).Map(Some)
            : Calls.Script(open, text, echo, display).Map(static _ => Option<Result>.None);

    internal static IO<RhinoDoc> OpenDocument(RhinoDoc doc, bool includeHeadless = false)
        => IO.lift(() => {
            uint serial = doc.RuntimeSerialNumber;
            return from open in Conversions.Present(serial).Bind(static id => Optional(RhinoDoc.FromRuntimeSerialNumber(id)))
                       .ToFin(Fault.Of(RhinoReason.Missing, serial))
                   from live in Fault.Unless(!open.IsClosing, RhinoReason.Unavailable, serial)
                   from interactive in Fault.Unless(includeHeadless || !open.IsHeadless, RhinoReason.Unsupported, serial)
                   select open;
        }).OnMainThread;

    internal static Fin<T> Guarded<T>(Func<T> call, object subject)
        => Try.lift(call).Run().MapFail(error => error.HasException<ApplicationException>() ? Fault.Of(RhinoReason.Unavailable, subject, inner: error) : error);

    internal static IO<T> Serialized<T>(IO<T> work)
        => IO.lift(static () => s_depth.Value > 0).Bind(nested => nested
            ? Nested(work)
            : Scopes.Acquired(IO.liftAsync(static environment => s_gate.EnterAsync(environment.Token)))
                .Bind(_ => Nested(work.OnMainThread))
                .Bracket()).OnMainThread;

    private static IO<T> Nested<T>(IO<T> work)
        => IO.liftVAsync(async environment => {
            int prior = s_depth.Value;
            s_depth.Value = prior + 1;
            try {
                return await work.RunAsync(environment).ConfigureAwait(false);
            } finally {
                s_depth.Value = prior;
            }
        });
}

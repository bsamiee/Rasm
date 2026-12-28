using System.Collections.Generic;
using System.Reflection;
using System.Reflection.Emit;
using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Views;
using Rhino;
using Rhino.Collections;
using Rhino.Commands;
using Rhino.DocObjects;
using Rhino.PlugIns;
using Rhino.UI;

[assembly: InternalsVisibleTo(nameof(CommandHosts))]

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
        => Owner.Run(unitIO.Bind(_ => body(new CommandRun(doc, mode, command))), Definition.EnglishName).ToResult().IfFail(Result.Failure);
}

internal abstract class DocumentHost(CommandBody body, CommandInput.Document input) : Command {
    public sealed override Guid Id => body.Id;

    public sealed override string EnglishName => body.Definition.EnglishName;

    public sealed override string LocalName => body.LocalName;

    protected sealed override string GetHelpUrl(int localeId, bool forEmbeddedBrowser, bool searchLocalHelp) => body.HelpUrl(localeId, forEmbeddedBrowser, searchLocalHelp);

    protected sealed override bool ReplayHistory(ReplayHistoryData replayData) => body.Replay(replayData, base.ReplayHistory);

    protected sealed override Result RunCommand(RhinoDoc doc, RunMode mode) => body.Run(this, doc, mode, input.Body);
}

internal abstract class SelectionHost(CommandBody body, CommandInput.Selection input) : SelCommand {
    private sealed record Pending(Option<uint> Document, uint Serial, SelectionAnswer Answer);

    private sealed record Frame(Option<Frame> Parent, Option<Pending> Selection);

    private readonly Ref<Frame> _current = Ref(new Frame(None, None));

    public sealed override Guid Id => body.Id;

    public sealed override string EnglishName => body.Definition.EnglishName;

    public sealed override string LocalName => body.LocalName;

    protected sealed override string GetHelpUrl(int localeId, bool forEmbeddedBrowser, bool searchLocalHelp) => body.HelpUrl(localeId, forEmbeddedBrowser, searchLocalHelp);

    protected sealed override bool ReplayHistory(ReplayHistoryData replayData) => body.Replay(replayData, base.ReplayHistory);

    internal void FrameChanged(bool ended)
        => ignore(atomic(() => _current.Swap(frame => ended ? frame.Parent.IfNone(static () => new Frame(None, None)) : new Frame(Some(frame), None))));

    protected sealed override bool SelFilter(RhinoObject rhObj) {
        _ = atomic(() => _current.Swap(static frame => frame with { Selection = None }));
        SelectionAnswer answer = input.Filter(rhObj);
        _ = atomic(() => _current.Swap(frame => frame with {
            Selection = answer is true ? None : Some(new Pending(Conversions.Serial(rhObj.Document), rhObj.RuntimeSerialNumber, answer)),
        }));
        return answer is true;
    }

    protected sealed override bool SelSubObjectFilter(RhinoObject rhObj, List<ComponentIndex> indicesToSelect) {
        Option<Pending> taken = atomic(() => (Held: _current.Value.Selection, Next: _current.Swap(static frame => frame with { Selection = None })).Held);
        SelectionAnswer answer = taken
            .Filter(prior => prior.Document == Conversions.Serial(rhObj.Document) && prior.Serial == rhObj.RuntimeSerialNumber)
            .Map(static prior => prior.Answer)
            .IfNone(() => input.Filter(rhObj));
        Seq<ComponentIndex> chosen = answer is IterableNE<ComponentIndex> parts ? parts.ToSeq().Choose(Conversions.Present).Strict() : [];
        indicesToSelect.AddRange(chosen);
        return !chosen.IsEmpty;
    }
}

internal abstract class TransformationHost(CommandBody body, CommandInput.Transformation input) : TransformCommand {
    public sealed override Guid Id => body.Id;

    public sealed override string EnglishName => body.Definition.EnglishName;

    public sealed override string LocalName => body.LocalName;

    protected sealed override string GetHelpUrl(int localeId, bool forEmbeddedBrowser, bool searchLocalHelp) => body.HelpUrl(localeId, forEmbeddedBrowser, searchLocalHelp);

    protected sealed override bool ReplayHistory(ReplayHistoryData replayData) => body.Replay(replayData, base.ReplayHistory);

    protected sealed override Result RunCommand(RhinoDoc doc, RunMode mode) => body.Run(this, doc, mode, Transformed);

    private IO<Unit> Transformed(CommandRun run)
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

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class CommandHosts {
    internal static Command Create(CommandBody body)
        => body.Definition.Input switch {
            CommandInput.Document input => Create<DocumentHost>(body, input),
            CommandInput.Selection input => Create<SelectionHost>(body, input),
            CommandInput.Transformation input => Create<TransformationHost>(body, input),
        };

    private static Command Create<THost>(CommandBody body, CommandInput input) where THost : Command {
        TypeBuilder type = AssemblyBuilder.DefineDynamicAssembly(new AssemblyName(nameof(CommandHosts)), AssemblyBuilderAccess.Run)
            .DefineDynamicModule(nameof(CommandHosts))
            .DefineType(body.Definition.EnglishName, TypeAttributes.Public | TypeAttributes.Sealed, typeof(THost));
        type.SetCustomAttribute(new CustomAttributeBuilder(typeof(CommandStyleAttribute).GetConstructors()[0], [body.Definition.Style]));
        ConstructorInfo inherited = typeof(THost).GetConstructors(BindingFlags.Instance | BindingFlags.NonPublic)[0];
        ILGenerator built = type.DefineConstructor(MethodAttributes.Public, CallingConventions.HasThis, [typeof(CommandBody), input.GetType()]).GetILGenerator();
        built.Emit(OpCodes.Ldarg_0);
        built.Emit(OpCodes.Ldarg_1);
        built.Emit(OpCodes.Ldarg_2);
        built.Emit(OpCodes.Call, inherited);
        built.Emit(OpCodes.Ret);
        return (THost)Activator.CreateInstance(type.CreateType(), body, input)!;
    }
}

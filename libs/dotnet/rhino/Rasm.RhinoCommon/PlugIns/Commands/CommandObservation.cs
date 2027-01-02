using System.Drawing;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Events;
using Rasm.RhinoCommon.PlugIns.Input;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.Commands;
using Rhino.DocObjects;
using Rhino.Input;
using Rhino.Input.Custom;
using Rhino.UI;

namespace Rasm.RhinoCommon.PlugIns.Commands;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record CommandEvent(Guid CommandId, string CommandEnglishName, string CommandLocalName, string CommandPluginName,
    Option<string> CommandHelpURL, bool CommandIsHiddenFromUser, uint DocumentRuntimeSerialNumber, RunMode RunMode, Option<Result> CommandResult) {
    public Option<RhinoDoc> Document => Conversions.Document(DocumentRuntimeSerialNumber);

    internal static DocumentEvent<CommandEvent> Of(Action<EventHandler<CommandEventArgs>> add, Action<EventHandler<CommandEventArgs>> remove,
        Func<CommandEventArgs, Option<Result>> result, [System.Runtime.CompilerServices.CallerMemberName] string label = "")
        => HostEvent.Of(add, remove, label).Choose(args => Some(new CommandEvent(
                args.CommandId, args.CommandEnglishName, args.CommandLocalName, args.CommandPluginName, Conversions.Present(args.CommandHelpURL),
                args.CommandIsHiddenFromUser, args.DocumentRuntimeSerialNumber, args.RunMode, result(args))))
            .Shared().Documented(static row => Conversions.Present(row.DocumentRuntimeSerialNumber));
}

public sealed record PromptOption(CommandLineOptionSnapshot Option, Seq<LocalizeStringPair> Choices) {
    internal static PromptOption Read(CommandLineOption option)
        => new(new CommandLineOptionSnapshot(option), option.OptionType switch {
            CommandLineOptionType.List => Listed(option),
            CommandLineOptionType.Toggle => Toggled(option),
            _ => [],
        });

    private static Seq<LocalizeStringPair> Toggled(CommandLineOption option) {
        option.ToggleValues(english: true, out string englishOff, out string englishOn);
        option.ToggleValues(english: false, out string localOff, out string localOn);
        return [new(englishOff, localOff), new(englishOn, localOn)];
    }

    private static Seq<LocalizeStringPair> Listed(CommandLineOption option) {
        Seq<string> local = Conversions.Rows(option.ListOptions(english: false));
        return Conversions.Rows(option.ListOptions(english: true)).Map((word, index) => new LocalizeStringPair(word, local.At(index).IfNone(word))).Strict();
    }
}

public sealed record PromptState(string Text, string Default, Seq<PromptOption> Options);

public readonly union GetAnswer(Unit, PromptOption, double, string, Color, Point3d, System.Drawing.Point, Rectangle, Seq<System.Drawing.Point>, Seq<PickCapture>);

public sealed record CompletedGet(GetterKind GetterKind, GetResult Result, Result CommandResult, GetAnswer Answer) {
    public bool IsInsideAnotherGet { get; init; }
    public bool GotDefault { get; init; }
    public Option<uint> ViewSerialNumber { get; init; }
    public Option<System.Drawing.Point> WindowPoint { get; init; }
    public Option<Point3d> BasePoint { get; init; }
    public Vector3d Vector { get; init; }
    public OsnapModes OsnapEventType { get; init; }
    public Option<PickCapture> PointOnObject { get; init; }
    public int MinimumObjectCount { get; init; }
    public int MaximumObjectCount { get; init; }
    public bool ObjectsWerePreselected { get; init; }
    public Rectangle PickRectangle { get; init; }

    internal static CompletedGet Read(GetCompletedEventArgs args) {
        GetBaseClass getter = args.Get;
        GetResult result = getter.Result();
        GetAnswer answer = result switch {
            GetResult.Point => getter.Point(),
            GetResult.Point2d => getter.Point2d(),
            GetResult.Rectangle2d => getter.Rectangle2d(),
            GetResult.Line2d => Conversions.Rows(getter.Line2d()),
            GetResult.Number => getter.Number(),
            GetResult.String => getter.StringResult(),
            GetResult.Color => getter.Color(),
            GetResult.Option when getter.Option() is { } option => PromptOption.Read(option),
            GetResult.Object when getter is GetObject objects => Picks.Captured(objects),
            _ => unit,
        };
        CompletedGet completed = new(args.GetterKind, result, getter.CommandResult(), answer) {
            IsInsideAnotherGet = args.IsInsideAnotherGet, GotDefault = getter.GotDefault(),
            MinimumObjectCount = args.MinimumObjectCount, MaximumObjectCount = args.MaximumObjectCount,
            ViewSerialNumber = Optional(getter.View()).Map(static view => view.RuntimeSerialNumber),
        };
        return getter switch {
            GetPoint point when result is GetResult.Point => completed with {
                WindowPoint = completed.GotDefault || completed.ViewSerialNumber.IsNone ? None : PointPick.Client(point.Point2d()),
                BasePoint = PointPick.Started(point),
                Vector = point.Vector(),
                OsnapEventType = point.OsnapEventType,
                PointOnObject = completed.GotDefault ? None : Snapped(point),
            },
            GetObject objects => completed with { ObjectsWerePreselected = objects.ObjectsWerePreselected, PickRectangle = objects.PickRectangle() },
            _ => completed,
        };
    }

    private static Option<PickCapture> Snapped(GetPoint point) {
        using ObjRef? reference = point.PointOnObject();
        return Optional(reference).Map(PickCapture.Read);
    }
}

public readonly union CommandActivity(
    GetPromptedEventArgs, CompletedGet, CommandLineTokenProcessedEventArgs, CommandNameResolvedEventArgs,
    CommandLineScriptStateChangedEventArgs, CommandLineTokensDiscardedEventArgs, CommandLineReadyEventArgs);

public sealed record CommandObservation(uint DocumentSerialNumber, long EventSequence, uint ScriptSerialNumber,
    Guid CommandId, string CommandEnglishName, int CommandNestingDepth, CommandActivity Value) {
    public IO<Option<string>> HelpUrl => IO.lift(() =>
        Conversions.Present(Value is CommandNameResolvedEventArgs resolved ? resolved.ResolvedCommandId : CommandId)
            .Bind(static id => Conversions.Present(Command.GetCommandContextHelpUrl(id)))).OnMainThread;

    internal static HostEvent<CommandObservation> Dispatch { get; } = (
        Event<GetPromptedEventArgs>(static h => CommandLineEvents.GetPrompted += h, static h => CommandLineEvents.GetPrompted -= h, static args => args)
        + Event<CommandNameResolvedEventArgs>(static h => CommandLineEvents.CommandNameResolved += h, static h => CommandLineEvents.CommandNameResolved -= h, static args => args)
        + Event<CommandLineScriptStateChangedEventArgs>(static h => CommandLineEvents.ScriptStateChanged += h, static h => CommandLineEvents.ScriptStateChanged -= h, static args => args)
        + Event<CommandLineReadyEventArgs>(static h => CommandLineEvents.Ready += h, static h => CommandLineEvents.Ready -= h, static args => args)).Shared();

    internal static HostEvent<CommandObservation> Recorded { get; } = (Dispatch
        + Event<GetCompletedEventArgs>(static h => CommandLineEvents.GetCompleted += h, static h => CommandLineEvents.GetCompleted -= h, static args => CompletedGet.Read(args))
        + Event<CommandLineTokenProcessedEventArgs>(static h => CommandLineEvents.TokenProcessed += h, static h => CommandLineEvents.TokenProcessed -= h, static args => args)
        + Event<CommandLineTokensDiscardedEventArgs>(static h => CommandLineEvents.TokensDiscarded += h, static h => CommandLineEvents.TokensDiscarded -= h, static args => args)).Shared();

    private static HostEvent<CommandObservation> Event<T>(Action<EventHandler<T>> add, Action<EventHandler<T>> remove, Func<T, CommandActivity> read) where T : CommandLineEventArgs
        => HostEvent.Of(add, remove, nameof(CommandLineEvents)).Choose(args => Some(new CommandObservation(
            args.m_doc_sn, args.EventSequence, args.ScriptSerialNumber, args.CommandId, args.CommandEnglishName, args.CommandNestingDepth, read(args))));
}

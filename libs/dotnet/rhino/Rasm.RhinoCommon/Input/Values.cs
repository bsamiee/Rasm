using Rasm.Data.Files;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Notices;
using Rasm.RhinoCommon.UI.StockDialogs;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.RhinoCommon.Viewport;
using Rasm.UI.Controls;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Interfaces;
using Rhino;
using Rhino.Display;
using Rhino.Input;
using Rhino.Input.Custom;

namespace Rasm.RhinoCommon.Input;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Entered<T>(T Value, bool GotDefault);

[SmartEnum]
public sealed partial class TextEntry {
    public static readonly TextEntry Token = new(static getter => getter.Get());
    public static readonly TextEntry Literal = new(static getter => getter.GetLiteralString());

    [UseDelegateFromConstructor]
    internal partial GetResult Get(GetString getter);
}

[SmartEnum<int>]
public sealed partial class MeshingInterface {
    public static readonly MeshingInterface Simple = new(0);
    public static readonly MeshingInterface Detailed = new(1);
    public static readonly MeshingInterface Scripted = new(2);
}

public sealed record MeshingAnswer(MeshingParameters Parameters, MeshingInterface Interface);

public sealed record ValueRequest<T>(Domain<T> Allowed) : Request<Entered<T>> where T : notnull {
    public Option<T> Default { get; init; }
    public TextEntry Entry { get; init; } = TextEntry.Token;
    public Option<GetFileNameMode> FileMode { get; init; }

    internal override IO<TOut> Ask<TOut>(RhinoDoc doc, Asked<TOut> asked, Func<Entered<T>, IO<TOut>> answered)
        => (Allowed, this, answered) switch {
            (Domain<Unit>.Any, _, _) => asked.Run(doc, static () => new GetOption(), static (getter, _) => IO.lift(getter.Get), static _ => []),
            (Domain<T>.Measured { Scale: { Dimension: Rasm.UI.Editing.Quantities.Dimension.Spatial { Power: 1 } } scale }, _, _) when asked.Bare
                => DocumentUnits.Read(doc).Bind(units => asked.Closed(
                    IO.lift(() => (RhinoGet.GetDistance(asked.Shown, Conversions.Unset(Default.Bind(static held => Domain.Number(held)).Map(based => scale.Dimension.Shown(based, units.Length))),
                        out double distance), distance)),
                    distance => Numbered(doc, scale.Dimension.Based(distance, units.Length), gotDefault: false).Bind(answered))),
            (Domain<T>.Measured { Scale.Dimension: Rasm.UI.Editing.Quantities.Dimension.Angle }, _, _) when asked.Bare => asked.Closed(
                IO.lift(() => (RhinoGet.GetAngle(asked.Shown, Point3d.Unset, Point3d.Unset, Conversions.Unset(Default.Bind(static held => Domain.Number(held))), out double radians), radians)),
                radians => Numbered(doc, radians, gotDefault: false).Bind(answered)),
            (Domain<T>.Measured { Scale: var scale }, _, _) => Counted(doc, asked, scale, answered),
            (Domain<T>.Offered or Domain<T>.Any, _, _) when PromptOptions.Offered(Allowed) is { IsEmpty: false } items => Offered(doc, asked, items, Default, answered),
            (Domain<T>.Text or Domain<T>.Any, ValueRequest<string> text, Func<Entered<string>, IO<TOut>> then) => Typed(doc, asked, text, then),
            (Domain<T>.File { Rules: var rules }, ValueRequest<string> file, Func<Entered<string>, IO<TOut>> then) => Filed(doc, asked, file, rules, then),
            (Domain<T>.Any, ValueRequest<System.Drawing.Color> color, Func<Entered<System.Drawing.Color>, IO<TOut>> then) => Colored(doc, asked, color, then),
            (Domain<T>.Any, ValueRequest<Point3d> point, Func<Entered<Point3d>, IO<TOut>> then)
                => new PointRequest { Default = point.Default }.Ask(doc, asked, pick => then(new Entered<Point3d>(pick.Point, pick.GotDefault))),
            (Domain<T>.Any or Domain<T>.Offered or Domain<T>.Text or Domain<T>.File, _, _) => IO.fail<TOut>(Fault.Of(RhinoReason.Mismatched, (typeof(T), Allowed))),
        };

    private IO<Entered<T>> Numbered(RhinoDoc doc, double based, bool gotDefault)
        => IO.lift(Domain.Numbered(Default, based).ToFin(Fault.Of(RhinoReason.Mismatched, based)).Bind(static made => made).Bind(value => Allowed.Admitted(value, RhinoQuantities.Of(doc)))).Map(value => new Entered<T>(value, gotDefault));

    private IO<TOut> Counted<TOut>(RhinoDoc doc, Asked<TOut> asked, Scale scale, Func<Entered<T>, IO<TOut>> answered)
        => PromptOptions.Integral<T>()
            ? Counted(doc, asked, scale, answered, static () => new GetInteger(),
                static (getter, low) => getter.SetLowerLimit(int.CreateSaturating(double.Ceiling(low)), strictlyGreaterThan: false),
                static (getter, high) => getter.SetUpperLimit(int.CreateSaturating(double.Floor(high)), strictlyLessThan: false),
                static (getter, shown) => getter.SetDefaultInteger(int.CreateSaturating(double.Round(shown, MidpointRounding.ToEven))),
                static getter => getter.Get())
            : Counted(doc, asked, scale, answered, static () => new GetNumber(),
                static (getter, low) => getter.SetLowerLimit(low, strictlyGreaterThan: false),
                static (getter, high) => getter.SetUpperLimit(high, strictlyLessThan: false),
                static (getter, shown) => getter.SetDefaultNumber(shown),
                static getter => getter.Get());

    private IO<TOut> Counted<TOut, TGetter>(
        RhinoDoc doc, Asked<TOut> asked, Scale scale, Func<Entered<T>, IO<TOut>> answered, Func<TGetter> create,
        Action<TGetter, double> low, Action<TGetter, double> high, Action<TGetter, double> seed, Func<TGetter, GetResult> get) where TGetter : GetBaseClass
        => IO.lift(() => Viewports.Units(doc, None)).Bind(length => asked.Run(
            doc,
            create,
            (getter, _) => IO.lift(() => PromptOptions.Bounded(scale, scale.Low, length).Iter(bound => low(getter, bound)))
                .Bind(_ => IO.lift(() => PromptOptions.Bounded(scale, scale.High, length).Iter(bound => high(getter, bound))))
                .Bind(_ => IO.lift(() => Default.Bind(static held => Domain.Number(held)).Iter(based => seed(getter, scale.Dimension.Shown(based, length)))))
                .Map(_ => get(getter)),
            getter => [new Route<TOut>(GetResult.Number, IO.lift(() => (Number: getter.Number(), Defaulted: getter.GotDefault()))
                .Bind(got => Numbered(doc, scale.Dimension.Based(got.Number, length), got.Defaulted)).Bind(answered))]));

    private static IO<TOut> Offered<TItem, TOut>(RhinoDoc doc, Asked<TOut> asked, Seq<TItem> items, Option<TItem> @default, Func<Entered<TItem>, IO<TOut>> answered)
        where TItem : notnull
        => from words in IO.lift(items.Traverse(static item => PromptOptions.Worded(item)).As())
           from shown in IO.lift(@default.Traverse(static held => PromptOptions.Worded(held)).As())
           from answer in (asked with {
               Options = Some(new PromptOptions<TOut> {
                   Rows = asked.Options.ToSeq().Bind(static held => held.Rows)
                       + items.Zip(words).Map<Func<GetBaseClass, RhinoDoc, IO<PromptOption<TOut>>>>(item => (getter, _) =>
                           PromptOptions.Plain(getter, item.Second, None, hidden: false, () => answered(new Entered<TItem>(item.First, GotDefault: false)))),
               }),
           }).Run(
               doc,
               static () => new GetOption(),
               static (getter, _) => IO.lift(getter.Get),
               getter => @default.Map(held => new Route<TOut>(GetResult.Nothing, answered(new Entered<TItem>(held, GotDefault: true))) {
                   Enable = IO.lift(() => getter.AcceptNothing(enable: true))
                       .Bind(_ => shown.Traverse(word => IO.lift(() => getter.SetCommandPromptDefault(word.Local))).As())
                       .Map(static _ => unit),
               }).ToSeq())
           select answer;

    private static IO<TOut> Typed<TOut>(RhinoDoc doc, Asked<TOut> asked, ValueRequest<string> request, Func<Entered<string>, IO<TOut>> answered)
        => asked.Run(
            doc,
            static () => new GetString(),
            (getter, _) => request.Default.Traverse(held => IO.lift(() => getter.SetDefaultString(held))).As().Map(_ => request.Entry.Get(getter)),
            getter => [new Route<TOut>(GetResult.String, IO.lift(() => new Entered<string>(getter.StringResult(), getter.GotDefault())).Bind(answered))]);

    private static IO<TOut> Filed<TOut>(RhinoDoc doc, Asked<TOut> asked, ValueRequest<string> request, FileRules rules, Func<Entered<string>, IO<TOut>> answered)
        => (request.FileMode || rules.Choice.Map(open: Some(GetFileNameMode.Open), save: Some(GetFileNameMode.Save), folder: Option<GetFileNameMode>.None)).Match(
            Some: mode => IO.lift(() => Conversions.Present(RhinoGet.GetFileName(mode, Conversions.Unset(request.Default), asked.Shown, parent: null)).ToFin(Errors.Cancelled)),
            None: () => IO.lift(() => request.Default.Traverse(static held => FilePath.From(held)).As())
                .Bind(current => FileBrowse.Asked(LocalText.Of(asked.Text), rules, current, many: false, Some(doc)))
                .Bind(static chosen => IO.lift(chosen.Head.Map(static path => path.To()).ToFin(Errors.Cancelled))))
            .Bind(path => answered(new Entered<string>(path, GotDefault: request.Default == Some(path))));

    private static IO<TOut> Colored<TOut>(RhinoDoc doc, Asked<TOut> asked, ValueRequest<System.Drawing.Color> request, Func<Entered<System.Drawing.Color>, IO<TOut>> answered)
        => asked.Bare
            ? asked.Closed(
                IO.lift(() => Conversions.Unset(request.Default) is var color ? (RhinoGet.GetColor(asked.Shown, acceptNothing: false, ref color), color) : default),
                color => answered(new Entered<System.Drawing.Color>(color, GotDefault: request.Default.Exists(held => Conversions.Same(held, color)))))
            : asked.Run(
                doc,
                static () => new GetOption(),
                (getter, _) => IO.lift(() => getter.AcceptColor(enable: true))
                    .Bind(_ => request.Default.Traverse(held => IO.lift(() => getter.SetDefaultColor(held))).As())
                    .Map(_ => getter.Get()),
                getter => [new Route<TOut>(GetResult.Color, IO.lift(() => new Entered<System.Drawing.Color>(getter.Color(), getter.GotDefault())).Bind(answered))]);
}

public sealed record ViewRequest : Request<Seq<RhinoViewport>> {
    public bool Several { get; init; }

    internal override IO<T> Ask<T>(RhinoDoc doc, Asked<T> asked, Func<Seq<RhinoViewport>, IO<T>> answered)
        => Several
            ? asked.Closed(IO.lift(() => (RhinoGet.GetViewports(asked.Shown, out RhinoViewport[] viewports), Conversions.Rows(viewports))), answered)
            : asked.Closed(IO.lift(() => (RhinoGet.GetView(asked.Shown, out RhinoView view), Optional(view).Map(static held => held.ActiveViewport).ToSeq())), answered);
}

public sealed record PrintWindowRequest(ViewCaptureSettings Settings) : Request<ViewCaptureSettings> {
    internal override IO<T> Ask<T>(RhinoDoc doc, Asked<T> asked, Func<ViewCaptureSettings, IO<T>> answered)
        => asked.Closed(IO.lift(() => Settings is var settings ? (RhinoGet.GetPrintWindow(ref settings), settings) : default), answered);
}

public sealed record MeshingRequest(MeshingAnswer Initial) : Request<MeshingAnswer> {
    internal override IO<T> Ask<T>(RhinoDoc doc, Asked<T> asked, Func<MeshingAnswer, IO<T>> answered)
        => asked.Closed(
            IO.lift(() => (Initial.Parameters, Initial.Interface.Key) is var (parameters, style)
                ? (RhinoGet.GetMeshParameters(doc, ref parameters, ref style), new MeshingAnswer(parameters, MeshingInterface.TryGet(style, out MeshingInterface? chosen) ? chosen : Initial.Interface))
                : default),
            answered);
}

public sealed record WorkRequest<T>(Func<WorkProgress<T>, IO<T>> Work) : Request<T> where T : notnull {
    public Option<string> Meter { get; init; }
    public long Total { get; init; } = 1;
    public Option<int> ConcurrentTasks { get; init; }

    internal override IO<TOut> Ask<TOut>(RhinoDoc doc, Asked<TOut> asked, Func<T, IO<TOut>> answered)
        => (from getter in use(() => new GetCancel {
            ProgressReporting = Meter.IsSome,
            ProgressMessage = Conversions.Unset(Meter.Map(static meter => LocalText.Of(meter).Local)),
        })
            from prompted in IO.lift(() => getter.SetCommandPrompt(asked.Shown))
            from guided in ConcurrentTasks.Traverse(tasks => IO.lift(() => Guide.Guided(getter, new rasm_rhino_getter_guide {
                concurrent_tasks = tasks,
                kind = rasm_rhino_getter_kind.cancel,
            }))).As()
            from reading in atomIO<Content<T>>(new Content<T>.Pending())
            let progress = new WorkProgress<T>(reading, Total)
            from reported in progress.Changed.Within(_ => progress.Now.Bind(now => IO.lift(() => Reported(getter, now.Content))))
            from scope in use(() => EnvIO.New(token: getter.Token))
            from running in Session.Detached(Work(progress)).Scoped(Some(scope))
            from waited in IO.lift(() => getter.Wait(running, doc).ToFin(asked.Text))
            from value in IO.liftAsync(() => running).Bind(static ran => IO.lift(ran))
            from answer in answered(value)
            select answer).Bracket();

    private static Unit Reported(GetCancel getter, Content<T> content)
        => (content switch {
            Content<T>.Pending { Work: var work } => work.Bind(static held => held switch {
                Progress.Running running => running.Share,
                Progress.Waiting or Progress.Done or Progress.Failed => None,
            }),
            Content<T>.Ready or Content<T>.Empty or Content<T>.Failed => None,
        }).Iter(share => getter.Progress.Report((float)share));
}

using Rasm.Storage.Files;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Notices;
using Rasm.RhinoCommon.UI.StockDialogs;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.RhinoCommon.Viewport;
using Rasm.Traversals;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Interfaces;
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
            (Domain<T>.Measured { Scale: { Notation: Notation.Spatial { Power: 1 } } scale }, _, _) when asked.Bare
                => ActiveSpace(doc).Bind(space => DocumentUnits.Read(doc, space).Bind(units =>
                   asked.Closed(doc, IO.lift(() => (RhinoGet.GetDistance(asked.Shown,
                           Conversions.Unset(Default.Bind(Domain.Number).Map(based => scale.Notation.Shown(based, units.Length))),
                           out double distance), distance)),
                       distance => Numbered(doc, space, scale.Notation.Based(distance, units.Length), gotDefault: false).Bind(answered)))),
            (Domain<T>.Measured { Scale.Notation: Notation.Angle }, _, _) when asked.Bare
                => ActiveSpace(doc).Bind(space => asked.Closed(doc,
                       IO.lift(() => (RhinoGet.GetAngle(asked.Shown, Point3d.Unset, Point3d.Unset,
                           Conversions.Unset(Default.Bind(static held => Domain.Number(held))), out double radians), radians)),
                       radians => Numbered(doc, space, radians, gotDefault: false).Bind(answered))),
            (Domain<T>.Measured { Scale: var scale }, _, _) => Counted(doc, asked, scale, answered),
            (Domain<T>.Offered or Domain<T>.Any, _, _) when PromptOptions.Offered(Allowed) is { IsEmpty: false } items => Offered(doc, asked, items, answered),
            (Domain<T>.Text or Domain<T>.File or Domain<T>.Any, ValueRequest<string> text, Func<Entered<string>, IO<TOut>> then) => Text(doc, asked, text, then),
            (Domain<T>.Any, ValueRequest<System.Drawing.Color> color, Func<Entered<System.Drawing.Color>, IO<TOut>> then) => Colored(doc, asked, color, then),
            (Domain<T>.Any, ValueRequest<Point3d> point, Func<Entered<Point3d>, IO<TOut>> then)
                => new PointRequest { Default = point.Default }.Ask(doc, asked, pick => then(new Entered<Point3d>(pick.Point, pick.GotDefault))),
            (Domain<T>.Any or Domain<T>.Offered or Domain<T>.Text or Domain<T>.File, _, _) => IO.fail<TOut>(Fault.Of(RhinoReason.Mismatched, (typeof(T), Allowed))),
        };

    private IO<Entered<T>> Numbered(RhinoDoc doc, Space space, double based, bool gotDefault)
        => IO.lift(() => Allowed.Entered(Default, based, RhinoQuantities.Of(doc, space))).Map(value => new Entered<T>(value, gotDefault));

    private static IO<Space> ActiveSpace(RhinoDoc doc) => IO.lift(() => Viewports.SpaceIn(Optional(doc.Views.ActiveView).Map(static view => view.ActiveViewport))).OnMainThread;

    private IO<TOut> Counted<TOut>(RhinoDoc doc, Asked<TOut> asked, Scale scale, Func<Entered<T>, IO<TOut>> answered)
        => PromptOptions.FitsInteger<T>(scale)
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
        => from space in ActiveSpace(doc)
           from units in DocumentUnits.Read(doc, space)
           from answer in asked.Run(
               doc,
               create,
               (getter, _) => IO.lift(() => {
                   PromptOptions.Bounded(scale, scale.Low, units.Length).Iter(bound => low(getter, bound));
                   PromptOptions.Bounded(scale, scale.High, units.Length).Iter(bound => high(getter, bound));
                   Default.Bind(Domain.Number).Iter(based => seed(getter, scale.Notation.Shown(based, units.Length)));
                   return get(getter);
               }),
               getter => [new Route<TOut>(GetResult.Number, IO.lift(() => (Number: getter is GetInteger integer ? integer.Number() : getter.Number(), Defaulted: getter.GotDefault()))
                   .Bind(got => Numbered(doc, space, scale.Notation.Based(got.Number, units.Length), got.Defaulted)).Bind(answered))])
           select answer;

    private IO<TOut> Offered<TOut>(RhinoDoc doc, Asked<TOut> asked, Seq<T> items, Func<Entered<T>, IO<TOut>> answered)
        => (from fallback in IO.lift(() => Default.Filter(_ => asked.Accepts.Nothing.IsNone).Traverse(item =>
               from admitted in Allowed.Admitted(item)
               from word in PromptOptions.Worded(admitted)
               select new NothingEntry<TOut>(Some(word.Local), IO.pure(new Entered<T>(admitted, GotDefault: true)).Bind(answered))).As())
            let choices = PromptOptions.Choices(asked.Text, items, Default, item => answered(new Entered<T>(item, GotDefault: false)))
            from answer in (asked with {
                Accepts = asked.Accepts with { Nothing = asked.Accepts.Nothing || fallback },
                Options = choices.After(asked.Options),
            }).Run(doc, static () => new GetOption(), static (getter, _) => IO.lift(getter.Get), static _ => [])
            select answer).OnMainThread;

    private static IO<TOut> Text<TOut>(RhinoDoc doc, Asked<TOut> asked, ValueRequest<string> request, Func<Entered<string>, IO<TOut>> answered) {
        IO<TOut> Enter(Entered<string> entry) => IO.lift(request.Allowed.Entered(entry.Value, asked.Text)).Bind(value => answered(entry with { Value = value }));
        return request.Allowed is Domain<string>.File file ? Filed(doc, asked, request, file.Rules, Enter) : Typed(doc, asked, request, Enter);
    }

    private static IO<TOut> Typed<TOut>(RhinoDoc doc, Asked<TOut> asked, ValueRequest<string> request, Func<Entered<string>, IO<TOut>> answered)
        => asked.Run(
            doc,
            static () => new GetString(),
            (getter, _) => request.Default.Traverse(held => IO.lift(() => getter.SetDefaultString(held))).As().Map(_ => request.Entry.Get(getter)),
            getter => [new Route<TOut>(GetResult.String, IO.lift(() => new Entered<string>(getter.StringResult(), getter.GotDefault())).Bind(answered))]);

    private static IO<TOut> Filed<TOut>(RhinoDoc doc, Asked<TOut> asked, ValueRequest<string> request, FileRules rules, Func<Entered<string>, IO<TOut>> answered) {
        Fin<string> FileName(GetFileNameMode mode, bool scripted)
            => Conversions.Known(mode).Bind(known => Conversions.Present(scripted
                ? RhinoGet.GetFileNameScripted(known, Conversions.Unset(request.Default))
                : RhinoGet.GetFileName(known, Conversions.Unset(request.Default), asked.Shown, parent: null)).ToFin(Errors.Cancelled));

        return asked.Refused(IO.lift(static () => RhinoApp.IsRunningUnattended || Rhino.Commands.Command.InScriptRunnerCommand())
            .Bind(scripted => (request.FileMode || (scripted || rules.Kinds.IsEmpty
            ? rules.Choice.Map(open: Some(GetFileNameMode.Open), save: Some(GetFileNameMode.Save), folder: Option<GetFileNameMode>.None)
            : None)).Match(
                Some: mode => PromptWake.Wait(doc, _ => IO.lift(() => FileName(mode, scripted)))
                    .Bind(path => answered(new Entered<string>(path, GotDefault: request.Default == Some(path)))),
                None: () => scripted
                    ? Typed(doc, asked, request with { Entry = TextEntry.Literal }, answered)
                    : IO.lift(() => request.Default.Traverse(static held => FilePath.From(held)).As())
                    .Bind(current => new ValueDialog<FilePath>(LocalText.Of(asked.Text), ValueKind.File(rules)) { Initial = current }.Ask(Some(doc)))
                    .Map(static chosen => chosen.To())
                    .Bind(path => answered(new Entered<string>(path, GotDefault: request.Default == Some(path))))))).OnMainThread;
    }

    private static IO<TOut> Colored<TOut>(RhinoDoc doc, Asked<TOut> asked, ValueRequest<System.Drawing.Color> request, Func<Entered<System.Drawing.Color>, IO<TOut>> answered)
        => asked.Run(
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
            ? asked.Closed(doc, IO.lift(() => (RhinoGet.GetViewports(asked.Shown, out RhinoViewport[] viewports), Conversions.Rows(viewports))), answered)
            : asked.Closed(doc, IO.lift(() => (RhinoGet.GetView(asked.Shown, out RhinoView view), Optional(view).Map(static held => held.ActiveViewport).ToSeq())), answered);
}

public sealed record PrintWindowRequest(ViewCaptureSettings Settings) : Request<ViewCaptureSettings> {
    internal override IO<T> Ask<T>(RhinoDoc doc, Asked<T> asked, Func<ViewCaptureSettings, IO<T>> answered)
        => asked.Closed(doc, IO.lift(() => {
            ViewCaptureSettings settings = Settings;
            return (RhinoGet.GetPrintWindow(ref settings), settings);
        }), answered);
}

public sealed record MeshingRequest(MeshingAnswer Initial) : Request<MeshingAnswer> {
    internal override IO<T> Ask<T>(RhinoDoc doc, Asked<T> asked, Func<MeshingAnswer, IO<T>> answered)
        => asked.Closed(doc,
            IO.lift(() => {
                (MeshingParameters parameters, int style) = (Initial.Parameters, Initial.Interface.Key);
                Rhino.Commands.Result result = RhinoGet.GetMeshParameters(doc, ref parameters, ref style);
                return (result, (parameters, style));
            }),
            selected => IO.lift(MeshingInterface.TryGet(selected.style, out MeshingInterface? chosen)
                ? Fin.Succ(new MeshingAnswer(selected.parameters, chosen))
                : Fault.Of(RhinoReason.Unsupported, (typeof(MeshingInterface), selected.style))).Bind(answered));
}

public sealed record WorkRequest<T>(Func<WorkProgress<T>, IO<T>> Work) : Request<T> where T : notnull {
    public Option<string> Meter { get; init; }
    public long Total { get; init; } = 1;
    public Option<(int Count, TimeProvider Clock)> ConcurrentTasks { get; init; }

    internal override IO<TOut> Ask<TOut>(RhinoDoc doc, Asked<TOut> asked, Func<T, IO<TOut>> answered)
        => ConcurrentTasks.Match(Some: concurrency => Queued(doc, asked.Shown, concurrency), None: () => Waited(doc, asked.Shown)).Bind(answered).OnMainThread;

    private IO<T> Queued(RhinoDoc doc, string prompt, (int Count, TimeProvider Clock) concurrency) {
        IO<T> Run(WorkProgress<T> progress) => BackgroundWork.Run(doc, prompt, concurrency.Count, concurrency.Clock, IO.lift(() => Work(progress)).Flatten());
        return Meter.Match(Some: meter => Progresses.Metered<T>(new ProgressScope.Document(doc), meter, Total, Run), None: () => Run(new WorkProgress<T>(Total)));
    }

    private IO<T> Waited(RhinoDoc doc, string prompt)
        => (from getter in use(() => new GetCancel {
            ProgressReporting = Meter.IsSome,
            ProgressMessage = Conversions.Unset(Meter.Map(static meter => LocalText.Of(meter).Local)),
        })
            from prompted in IO.lift(() => getter.SetCommandPrompt(prompt))
            let progress = new WorkProgress<T>(Total)
            from reported in when(Meter.IsSome, progress.Changed.Within(_ => progress.Now.Bind(now => IO.lift(() => Reported(getter, now.Content))))).As()
            from environment in IO.env
            from scope in use(() => EnvIO.New(token: getter.Token))
            let start = Session.Detached(IO.lift(() => Work(progress)).Flatten()).Scoped(Some(scope))
            from value in IO.lift(() => environment.Token.Register(getter.Cancel)).Using(_ => start.Using(
                running => IO.lift(() => getter.Wait(running, doc).ToFin(prompt)) >> IO.liftAsync(env => running.WaitAsync(env.Token)).Bind(static ran => IO.lift(ran)),
                running => running.IsCompleted ? unitIO : IO.lift(getter.Cancel) >> IO.liftAsync(() => running.WaitAsync(CancellationToken.None).ToUnit())))
            select value).Bracket();

    private static Unit Reported(GetCancel getter, Content<T> content)
        => (content is Content<T>.Pending { Work: var work }
            ? work.Bind(static held => held is Progress.Running running ? running.Share : None)
            : None).Iter(share => getter.Progress.Report((float)share));
}

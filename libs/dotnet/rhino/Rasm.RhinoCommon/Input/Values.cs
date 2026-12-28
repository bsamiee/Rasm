using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Notices;
using Rasm.RhinoCommon.UI.StockDialogs;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.RhinoCommon.Viewport;
using Rasm.Skia.Controls.Fields;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.Input;
using Rhino.Input.Custom;

namespace Rasm.RhinoCommon.Input;

// --- [TYPES] ---------------------------------------------------------------------------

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

public sealed record FileRequest(FileRules Rules) : Request<FilePath> {
    public Option<string> Default { get; init; }

    public override IO<T> Ask<T>(RhinoDoc doc, Prompt<T> prompt, Func<FilePath, IO<T>> answered)
        => new ValueRequest<string>(new Domain<string>.File(Rules)) { Default = Default }
            .Ask(doc, prompt, entered => IO.lift(FilePath.From(entered.Value)).Bind(answered));
}

public sealed record ValueRequest<T>(Domain<T> Allowed) : Request<Entered<T>> where T : notnull {
    public Option<T> Default { get; init; }
    public TextEntry Entry { get; init; } = TextEntry.Token;
    public Option<GetFileNameMode> FileMode { get; init; }

    public override IO<TOut> Ask<TOut>(RhinoDoc doc, Prompt<TOut> prompt, Func<Entered<T>, IO<TOut>> answered)
        => (Allowed, this, answered) switch {
            (Domain<T>.Measured { Scale: { Notation: Notation.Spatial { Power: 1 } } scale }, _, _) when prompt.Bare
                => ActiveSpace(doc).Bind(space => DocumentUnits.Read(doc, space).Bind(units =>
                   prompt.Run(doc, text => IO.lift(() => (RhinoGet.GetDistance(text,
                           Conversions.Unset(Default.Bind(Domain.Number).Map(based => scale.Notation.Shown(based, units.Length))),
                           out double distance), distance)),
                       distance => Numbered(doc, space, scale.Notation.Based(distance, units.Length), gotDefault: false).Bind(answered)))),
            (Domain<T>.Measured { Scale.Notation: Notation.Angle }, _, _) when prompt.Bare
                => ActiveSpace(doc).Bind(space => prompt.Run(doc,
                       text => IO.lift(() => (RhinoGet.GetAngle(text, Point3d.Unset, Point3d.Unset,
                           Conversions.Unset(Default.Bind(static held => Domain.Number(held))), out double radians), radians)),
                       radians => Numbered(doc, space, radians, gotDefault: false).Bind(answered))),
            (Domain<T>.Measured { Scale: var scale }, _, _) => Counted(doc, prompt, scale, answered),
            (Domain<T>.Offered or Domain<T>.Any, _, _) when PromptOptions.Offered(Allowed) is { IsEmpty: false } items => Offered(doc, prompt, items, answered),
            (Domain<T>.Text or Domain<T>.File or Domain<T>.Any, ValueRequest<string> text, Func<Entered<string>, IO<TOut>> then) => Text(doc, prompt, text, then),
            (Domain<T>.Any, ValueRequest<System.Drawing.Color> color, Func<Entered<System.Drawing.Color>, IO<TOut>> then) => Colored(doc, prompt, color, then),
            (Domain<T>.Any, ValueRequest<Point3d> point, Func<Entered<Point3d>, IO<TOut>> then)
                => new PointRequest { Default = point.Default }.Ask(doc, prompt, pick => then(new Entered<Point3d>(pick.Point, pick.GotDefault))),
            (Domain<T>.Any or Domain<T>.Offered or Domain<T>.Text or Domain<T>.File, _, _) => IO.fail<TOut>(Fault.Of(RhinoReason.Mismatched, (typeof(T), Allowed))),
        };

    private IO<Entered<T>> Numbered(RhinoDoc doc, Space space, double based, bool gotDefault)
        => IO.lift(() => Allowed.Entered(Default, based, RhinoQuantities.Of(doc, space))).Map(value => new Entered<T>(value, gotDefault));

    private static IO<Space> ActiveSpace(RhinoDoc doc) => IO.lift(() => Viewports.SpaceIn(Optional(doc.Views.ActiveView).Map(static view => view.ActiveViewport))).OnMainThread;

    private IO<TOut> Counted<TOut>(RhinoDoc doc, Prompt<TOut> prompt, Scale scale, Func<Entered<T>, IO<TOut>> answered)
        => PromptOptions.FitsInteger<T>(scale)
            ? Counted(doc, prompt, scale, answered, static () => new GetInteger(),
                static (getter, low) => getter.SetLowerLimit(int.CreateSaturating(double.Ceiling(low)), strictlyGreaterThan: false),
                static (getter, high) => getter.SetUpperLimit(int.CreateSaturating(double.Floor(high)), strictlyLessThan: false),
                static (getter, shown) => getter.SetDefaultInteger(int.CreateSaturating(double.Round(shown, MidpointRounding.ToEven))),
                static getter => getter.Get())
            : Counted(doc, prompt, scale, answered, static () => new GetNumber(),
                static (getter, low) => getter.SetLowerLimit(low, strictlyGreaterThan: false),
                static (getter, high) => getter.SetUpperLimit(high, strictlyLessThan: false),
                static (getter, shown) => getter.SetDefaultNumber(shown),
                static getter => getter.Get());

    private IO<TOut> Counted<TOut, TGetter>(
        RhinoDoc doc, Prompt<TOut> prompt, Scale scale, Func<Entered<T>, IO<TOut>> answered, Func<TGetter> create,
        Action<TGetter, double> low, Action<TGetter, double> high, Action<TGetter, double> seed, Func<TGetter, GetResult> get) where TGetter : GetBaseClass
        => from space in ActiveSpace(doc)
           from units in DocumentUnits.Read(doc, space)
           from answer in prompt.Run(
               doc,
               create,
               (getter, _) => IO.lift(() => {
                   PromptOptions.Bounded(scale, scale.Low, units.Length).Iter(bound => low(getter, bound));
                   PromptOptions.Bounded(scale, scale.High, units.Length).Iter(bound => high(getter, bound));
                   Default.Bind(Domain.Number).Iter(based => seed(getter, scale.Notation.Shown(based, units.Length)));
                   return get(getter);
               }),
               getter => [(GetResult.Number, IO.lift(() => (Number: getter is GetInteger integer ? integer.Number() : getter.Number(), Defaulted: getter.GotDefault()))
                   .Bind(got => Numbered(doc, space, scale.Notation.Based(got.Number, units.Length), got.Defaulted)).Bind(answered))])
           select answer;

    private IO<TOut> Offered<TOut>(RhinoDoc doc, Prompt<TOut> prompt, Seq<T> items, Func<Entered<T>, IO<TOut>> answered)
        => (from fallback in IO.lift(() => Default.Filter(_ => prompt.Accepts.Nothing.IsNone).Traverse(item =>
               from admitted in Allowed.Admitted(item)
               from word in PromptOptions.Worded(admitted)
               select new NothingEntry<TOut>(Some(word.Local), IO.pure(new Entered<T>(admitted, GotDefault: true)).Bind(answered))).As())
            let choices = PromptOptions.Choices(prompt.Text, items, Default, item => answered(new Entered<T>(item, GotDefault: false)))
            from answer in (prompt with {
                Accepts = prompt.Accepts with { Nothing = prompt.Accepts.Nothing || fallback },
                Options = choices.After(prompt.Options),
            }).Run(doc, static () => new GetOption(), static (getter, _) => IO.lift(getter.Get), static _ => [])
            select answer).OnMainThread;

    private static IO<TOut> Text<TOut>(RhinoDoc doc, Prompt<TOut> prompt, ValueRequest<string> request, Func<Entered<string>, IO<TOut>> answered) {
        IO<TOut> Enter(Entered<string> entry) => IO.lift(request.Allowed.Entered(entry.Value, prompt.Text)).Bind(value => answered(entry with { Value = value }));
        return request.Allowed is Domain<string>.File file ? Filed(doc, prompt, request, file.Rules, Enter) : Typed(doc, prompt, request, Enter);
    }

    private static IO<TOut> Typed<TOut>(RhinoDoc doc, Prompt<TOut> prompt, ValueRequest<string> request, Func<Entered<string>, IO<TOut>> answered)
        => prompt.Run(
            doc,
            static () => new GetString(),
            (getter, _) => request.Default.Traverse(held => IO.lift(() => getter.SetDefaultString(held))).As().Map(_ => request.Entry.Get(getter)),
            getter => [(GetResult.String, IO.lift(() => new Entered<string>(getter.StringResult(), getter.GotDefault())).Bind(answered))]);

    private static IO<TOut> Filed<TOut>(RhinoDoc doc, Prompt<TOut> prompt, ValueRequest<string> request, FileRules rules, Func<Entered<string>, IO<TOut>> answered) {
        Fin<string> FileName(GetFileNameMode mode, bool scripted)
            => Conversions.Known(mode).Bind(known => Conversions.Present(scripted
                ? RhinoGet.GetFileNameScripted(known, Conversions.Unset(request.Default))
                : RhinoGet.GetFileName(known, Conversions.Unset(request.Default), prompt.Shown, parent: null)).ToFin(Errors.Cancelled));

        return prompt.Answer(IO.lift(static () => RhinoApp.IsRunningUnattended || Rhino.Commands.Command.InScriptRunnerCommand())
            .Bind(scripted => (request.FileMode || (scripted || rules.Kinds.IsEmpty
            ? rules.Choice.Map(open: Some(GetFileNameMode.Open), save: Some(GetFileNameMode.Save), folder: Option<GetFileNameMode>.None)
            : None)).Match(
                Some: mode => PromptWake.Wait(doc, _ => IO.lift(() => FileName(mode, scripted)))
                    .Bind(path => answered(new Entered<string>(path, GotDefault: request.Default == Some(path)))),
                None: () => scripted
                    ? Typed(doc, prompt, request with { Entry = TextEntry.Literal }, answered)
                    : IO.lift(() => request.Default.Traverse(static held => FilePath.From(held)).As())
                    .Bind(current => StockDialog.File(prompt.Text, rules, doc, current))
                    .Map(static chosen => chosen.To())
                    .Bind(path => answered(new Entered<string>(path, GotDefault: request.Default == Some(path))))))).OnMainThread;
    }

    private static IO<TOut> Colored<TOut>(RhinoDoc doc, Prompt<TOut> prompt, ValueRequest<System.Drawing.Color> request, Func<Entered<System.Drawing.Color>, IO<TOut>> answered)
        => prompt.Run(
            doc,
            static () => new GetOption(),
            (getter, _) => IO.lift(() => getter.AcceptColor(enable: true))
                .Bind(_ => request.Default.Traverse(held => IO.lift(() => getter.SetDefaultColor(held))).As())
                .Map(_ => getter.Get()),
            getter => [(GetResult.Color, IO.lift(() => new Entered<System.Drawing.Color>(getter.Color(), getter.GotDefault())).Bind(answered))]);
}

public sealed record ViewRequest : Request<Seq<RhinoViewport>> {
    public bool Several { get; init; }

    public override IO<T> Ask<T>(RhinoDoc doc, Prompt<T> prompt, Func<Seq<RhinoViewport>, IO<T>> answered)
        => Several
            ? prompt.Run(doc, text => IO.lift(() => (RhinoGet.GetViewports(text, out RhinoViewport[] viewports), Conversions.Rows(viewports))), answered)
            : prompt.Run(doc, text => IO.lift(() => (RhinoGet.GetView(text, out RhinoView view), Optional(view).Map(static held => held.ActiveViewport).ToSeq())), answered);
}

public sealed record PrintWindowRequest(ViewCaptureSettings Settings) : Request<ViewCaptureSettings> {
    public override IO<T> Ask<T>(RhinoDoc doc, Prompt<T> prompt, Func<ViewCaptureSettings, IO<T>> answered)
        => prompt.Run(doc, _ => IO.lift(() => {
            ViewCaptureSettings settings = Settings;
            return (RhinoGet.GetPrintWindow(ref settings), settings);
        }), answered);
}

public sealed record MeshingRequest(MeshingAnswer Initial) : Request<MeshingAnswer> {
    public override IO<T> Ask<T>(RhinoDoc doc, Prompt<T> prompt, Func<MeshingAnswer, IO<T>> answered)
        => prompt.Run(doc,
            _ => IO.lift(() => {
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

    public override IO<TOut> Ask<TOut>(RhinoDoc doc, Prompt<TOut> prompt, Func<T, IO<TOut>> answered)
        => ConcurrentTasks.Match(Some: concurrency => Queued(doc, prompt.Shown, concurrency), None: () => Waited(doc, prompt.Shown)).Bind(answered).OnMainThread;

    private IO<T> Queued(RhinoDoc doc, string prompt, (int Count, TimeProvider Clock) concurrency) {
        IO<T> Run(WorkProgress<T> progress) => BackgroundWork.Run(doc, prompt, concurrency.Count, concurrency.Clock, IO.lift(() => Work(progress)).Flatten());
        return Meter.Match(Some: meter => WorkProgress.Metered<T>(meter, Total, Run, doc), None: () => Run(new WorkProgress<T>(Total)));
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

using System.ComponentModel;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Notices;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.RhinoCommon.Viewport;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;
using Rhino.Input;
using Rhino.Input.Custom;

namespace Rasm.RhinoCommon.Input;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record FileRequest(FileRules Rules) : Request<FilePath> {
    public Option<string> Default { get; init; }

    public override IO<T> Ask<T>(RhinoDoc doc, Prompt<T> prompt, Func<FilePath, IO<T>> answered)
        => new ValueRequest<string>(new Domain<string>.File(Rules)) { Default = Default }.Ask(doc, prompt, path => IO.lift(FilePath.From(path)).Bind(answered));
}

[Description("Asks for a value of a domain: a number with its unit and limits, one of a list, words, a file, a color or a point. Enter takes the default exactly as it is")]
public sealed record ValueRequest<T>(Domain<T> Allowed) : Request<T> where T : notnull {
    public Option<T> Default { get; init; }

    [Description("Takes spaces as part of the words, in place of ending at the first")]
    public bool Literal { get; init; }

    public Option<GetFileNameMode> FileMode { get; init; }

    public override IO<TOut> Ask<TOut>(RhinoDoc doc, Prompt<TOut> prompt, Func<T, IO<TOut>> answered)
        => (Allowed, this, answered) switch {
            (Domain<T>.Measured { Scale: { Notation: Notation.Spatial { Power: 1 } } scale }, _, _) when prompt.Bare
                => ActiveSpace(doc).Bind(space => DocumentUnits.Read(doc, space).Bind(units =>
                   prompt.Run(doc, text => IO.lift(() => (RhinoGet.GetDistance(text,
                           Conversions.Unset(Default.Bind(Domain.Number).Map(based => scale.Notation.Shown(based, units.Length))),
                           out double distance), distance)),
                       distance => Numbered(doc, space, scale.Notation.Based(distance, units.Length)).Bind(answered)))),
            (Domain<T>.Measured { Scale.Notation: Notation.Angle }, _, _) when prompt.Bare
                => ActiveSpace(doc).Bind(space => prompt.Run(doc,
                       text => IO.lift(() => (RhinoGet.GetAngle(text, Point3d.Unset, Point3d.Unset,
                           Conversions.Unset(Default.Bind(static held => Domain.Number(held))), out double radians), radians)),
                       radians => Numbered(doc, space, radians).Bind(answered))),
            (Domain<T>.Measured { Scale: var scale }, _, _) => Counted(doc, prompt, scale, answered),
            (Domain<T>.Offered or Domain<T>.Any, _, _) when PromptOptions.Offered(Allowed) is { IsEmpty: false } items => Offered(doc, prompt, items, answered),
            (Domain<T>.Text or Domain<T>.File or Domain<T>.Any, ValueRequest<string> text, Func<string, IO<TOut>> then) => Text(doc, prompt, text, then),
            (Domain<T>.Any, ValueRequest<System.Drawing.Color> color, Func<System.Drawing.Color, IO<TOut>> then) => Colored(doc, prompt, color, then),
            (Domain<T>.Any, ValueRequest<Point3d> point, Func<Point3d, IO<TOut>> then) => new PointRequest { Default = point.Default }.Ask(doc, prompt, pick => then(pick.Point)),
            (Domain<T>.Any or Domain<T>.Offered or Domain<T>.Text or Domain<T>.File, _, _) => IO.fail<TOut>(Fault.Of(RhinoReason.Mismatched, (typeof(T), Allowed))),
        };

    private IO<T> Numbered(RhinoDoc doc, Space space, double based) => IO.lift(() => Allowed.Entered(Default, based, RhinoQuantities.Of(doc, space)));

    private static IO<Space> ActiveSpace(RhinoDoc doc) => IO.lift(() => Viewports.SpaceIn(Optional(doc.Views.ActiveView).Map(static view => view.ActiveViewport))).OnMainThread;

    private IO<TOut> Counted<TOut>(RhinoDoc doc, Prompt<TOut> prompt, Scale scale, Func<T, IO<TOut>> answered)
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
        RhinoDoc doc, Prompt<TOut> prompt, Scale scale, Func<T, IO<TOut>> answered, Func<TGetter> create,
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
               getter => [(GetResult.Number, Taken(getter, IO.lift(() => getter is GetInteger integer ? integer.Number() : getter.Number())
                   .Bind(number => Numbered(doc, space, scale.Notation.Based(number, units.Length)))).Bind(answered))])
           select answer;

    private IO<T> Taken(GetBaseClass getter, IO<T> entered) => IO.lift(() => Default.Filter(_ => getter.GotDefault())).Bind(held => held.Match(Some: IO.pure, None: () => entered));

    private IO<TOut> Offered<TOut>(RhinoDoc doc, Prompt<TOut> prompt, Seq<T> items, Func<T, IO<TOut>> answered)
        => (from fallback in IO.lift(() => Default.Filter(_ => !prompt.Accepts(GetResult.Nothing)).Traverse(item =>
               from admitted in Allowed.Admitted(item)
               from word in PromptOptions.Worded(admitted)
               select (Item: admitted, Shown: word.Local)).As())
            let asked = fallback.Match(Some: held => prompt.OnEnter(IO.pure(held.Item).Bind(answered), held.Shown), None: () => prompt)
            from answer in (asked with { Routes = asked.Routes.With(PromptOptions.Choices(prompt.Text, items, Default, answered)) })
                .Run(doc, static () => new GetOption(), static (getter, _) => IO.lift(getter.Get), static _ => [])
            select answer).OnMainThread;

    private static IO<TOut> Text<TOut>(RhinoDoc doc, Prompt<TOut> prompt, ValueRequest<string> request, Func<string, IO<TOut>> answered) {
        IO<TOut> Enter(string value) => IO.lift(request.Allowed.Entered(value, prompt.Text)).Bind(answered);
        return request.Allowed is Domain<string>.File file ? Filed(doc, prompt, request, file.Rules, Enter) : Typed(doc, prompt, request, Enter);
    }

    private static IO<TOut> Typed<TOut>(RhinoDoc doc, Prompt<TOut> prompt, ValueRequest<string> request, Func<string, IO<TOut>> answered)
        => prompt.Run(
            doc,
            static () => new GetString(),
            (getter, _) => IO.lift(() => {
                request.Default.Iter(getter.SetDefaultString);
                return request.Literal ? getter.GetLiteralString() : getter.Get();
            }),
            getter => [(GetResult.String, IO.lift(getter.StringResult).Bind(answered))]);

    private static IO<TOut> Filed<TOut>(RhinoDoc doc, Prompt<TOut> prompt, ValueRequest<string> request, FileRules rules, Func<string, IO<TOut>> answered) {
        Fin<string> FileName(GetFileNameMode mode, bool scripted)
            => Conversions.Known(mode).Bind(known => Conversions.Present(scripted
                ? RhinoGet.GetFileNameScripted(known, Conversions.Unset(request.Default))
                : RhinoGet.GetFileName(known, Conversions.Unset(request.Default), prompt.Shown, parent: null)).ToFin(Errors.Cancelled));

        return prompt.Answer(IO.lift(static () => RhinoApp.IsRunningUnattended || Rhino.Commands.Command.InScriptRunnerCommand())
            .Bind(scripted => (request.FileMode || (scripted || rules.Kinds.IsEmpty
            ? rules.Choice.Map(open: Some(GetFileNameMode.Open), save: Some(GetFileNameMode.Save), folder: Option<GetFileNameMode>.None)
            : None)).Match(
                Some: mode => PromptWake.Wait(doc, _ => IO.lift(() => FileName(mode, scripted))).Bind(answered),
                None: () => scripted
                    ? Typed(doc, prompt, request with { Literal = true }, answered)
                    : IO.lift(() => request.Default.Traverse(static held => FilePath.From(held)).As())
                        .Bind(current => StockDialog.File(prompt.Text, rules, doc, current)).Bind(chosen => answered(chosen.To()))))).OnMainThread;
    }

    private static IO<TOut> Colored<TOut>(RhinoDoc doc, Prompt<TOut> prompt, ValueRequest<System.Drawing.Color> request, Func<System.Drawing.Color, IO<TOut>> answered)
        => prompt.Run(
            doc,
            static () => new GetOption(),
            (getter, _) => IO.lift(() => {
                getter.AcceptColor(enable: true);
                request.Default.Iter(getter.SetDefaultColor);
                return getter.Get();
            }),
            getter => [(GetResult.Color, IO.lift(getter.Color).Bind(answered))]);
}

[Description("Waits for long work that Escape ends, with a meter in the status bar where it has a name")]
public sealed record WorkRequest<T>(Func<WorkProgress<T>, IO<T>> Work) : Request<T> where T : notnull {
    public Option<string> Meter { get; init; }
    public long Total { get; init; } = 1;

    public override IO<TOut> Ask<TOut>(RhinoDoc doc, Prompt<TOut> prompt, Func<T, IO<TOut>> answered)
        => Waited(doc, prompt.Shown).Bind(answered).OnMainThread;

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

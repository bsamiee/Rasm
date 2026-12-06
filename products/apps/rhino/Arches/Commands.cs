using Rasm.Rhino;
using Rasm.Rhino.Commands;
using Rasm.Rhino.Document;
using Rasm.Rhino.Document.Units;
using Rasm.Rhino.Widgets;
using Rhino;

namespace Arches;

// --- [MODELS] --------------------------------------------------------------------------

[RegularUnion]
internal abstract partial record ArchStage {
    public sealed record Starting(ArchChoice Choice, bool BothSides) : ArchStage;

    public sealed record Ending(ArchChoice Choice, bool BothSides, Point3d Start, Vector3d Normal, bool Flip) : ArchStage {
        public Line Baseline(Point3d end) => new(BothSides ? Start + (Start - end) : Start, end);

        public Fin<ArchState> Spanned(Point3d end) =>
            Baseline(end) switch {
                var line => ArchSpan.Validated(line.From, line.To, Flip ? -Normal : Normal)
                    .Map(span => new ArchState(Choice, span, line.Length / 2d, ArchForm.Profile, ArchBody.Proportioned(line.Length))),
            };
    }

    public sealed record Rising(ArchState Arch) : ArchStage;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ArchCommand {

    // --- [COMMANDS]

    public static CommandDefinition<CommandInput.Run> Definition { get; } = new(nameof(Arch), new CommandInput.Run(static (doc, _, _) => Run(doc)));

    private static IO<Unit> Run(RhinoDoc doc) =>
        Tolerances.Read(doc, Space.Model).Bind(tolerances =>
            Getters.Stages<ArchStage, Unit>(new ArchStage.Starting(ArchChoice.First(Arch.Items[0]), BothSides: false), (stage, transitions) => Prompt(doc, tolerances, stage, transitions)));

    // --- [STAGES]

    private static IO<StageStep<ArchStage, Unit>> Prompt(RhinoDoc doc, Tolerances tolerances, ArchStage stage, StageTransitions<ArchStage, Unit> transitions) =>
        stage.Switch((Doc: doc, Tolerances: tolerances, Transitions: transitions),
            starting: static (at, start) => Getters.Point(at.Doc, new PointRequest<StageStep<ArchStage, Unit>>(start.BothSides ? "Middle of span" : "Start of span") {
                Accept = at.Transitions.Accept,
                Options = Seq(
                    OptionSpecs.Of(nameof(ArchChoice.Type), OptionType.List(toSeq(Arch.Items), static type => type.Key), start.Choice.Type, type => at.Transitions.Replace(start with { Choice = ArchChoice.First(type) })),
                    Toggle(at.Transitions, nameof(ArchStage.Starting.BothSides), LabelPair.NoYes, start.BothSides, both => start with { BothSides = both })),
            }, pick => Conversions.Required(pick.Pick.View).Match(
                Succ: view => at.Transitions.Advance(new ArchStage.Ending(start.Choice, start.BothSides, pick.Pick.Point, view.ConstructionPlane.Normal, Flip: false)),
                Fail: at.Transitions.Retry)),
            ending: static (at, end) => Previewed(at.Doc, end.Start, cursor => Preview(at.Tolerances, end.Baseline(cursor), end.Spanned(cursor).ToOption().Filter(_ => end.Choice.Construction.RiseRatios.IsSingleton)),
                handlers => Getters.Point(at.Doc, new PointRequest<StageStep<ArchStage, Unit>>("End of span") {
                    Accept = at.Transitions.Accept,
                    Configure = [getter => IO.lift(() => getter.SetBasePoint(end.Start, showDistanceInStatusBar: true))],
                    Options = Seq(
                            Toggle(at.Transitions, nameof(ArchStage.Ending.BothSides), LabelPair.NoYes, end.BothSides, both => end with { BothSides = both }),
                            Toggle(at.Transitions, nameof(ArchStage.Ending.Flip), LabelPair.NoYes, end.Flip, flip => end with { Flip = flip }))
                        + Varied(at.Transitions, end, nameof(ArchChoice.Crown), end.Choice.Type.Crowns, static crowns => OptionType.List(crowns, static crown => crown.Key), static choice => choice.Crown, static (choice, crown) => ArchChoice.Validated(choice.Type, crown, choice.Lobes))
                        + Varied(at.Transitions, end, nameof(ArchChoice.Lobes), end.Choice.Type.Lobes, static counts => OptionType.Integer(counts.Head, counts.Last), static choice => choice.Lobes, static (choice, lobes) => ArchChoice.Validated(choice.Type, choice.Crown, lobes)),
                    Handlers = handlers,
                }, pick => end.Spanned(pick.Pick.Point).Match(
                    Succ: arch => end.Choice.Construction.RiseRatios.IsSingleton ? Finished(at.Doc, at.Transitions, arch) : at.Transitions.Advance(new ArchStage.Rising(arch)),
                    Fail: at.Transitions.Retry))),
            rising: static (at, rise) => Previewed(at.Doc, rise.Arch.Span.Frame.Origin, cursor => Preview(at.Tolerances, rise.Arch.Span.Baseline, Some(rise.Arch with { Rise = rise.Arch.Span.Rise(cursor) })),
                handlers => Getters.Point(at.Doc, new PointRequest<StageStep<ArchStage, Unit>>("Crown of arch or rise") {
                    Accept = at.Transitions.Accept with {
                        Number = new NumberEntry<StageStep<ArchStage, Unit>>.Plain(Zero: false, height => rise.Arch.Risen(at.Tolerances, height).Match(
                            Succ: arch => Finished(at.Doc, at.Transitions, arch),
                            Fail: at.Transitions.Retry)),
                    },
                    Configure = [getter =>
                        from frame in IO.pure(rise.Arch.Span.Frame)
                        from based in IO.lift(() => {
                            getter.SetBasePoint(frame.Origin, showDistanceInStatusBar: true);
                            getter.DrawLineFromPoint(frame.Origin, showDistanceInStatusBar: true);
                        })
                        from constrained in Products.Accepted(() => getter.Constrain(new Line(frame.Origin, frame.YAxis, 1d)))
                        select unit],
                    Handlers = handlers,
                }, pick => Finished(at.Doc, at.Transitions, rise.Arch with { Rise = rise.Arch.Span.Rise(pick.Pick.Point) }))));

    // --- [TRANSITIONS]

    private static OptionSpec<StageStep<ArchStage, Unit>> Toggle(StageTransitions<ArchStage, Unit> transitions, string caption, LabelPair labels, bool initial, Func<bool, ArchStage> next) =>
        OptionSpecs.Of(caption, OptionType.Toggle(labels), initial, value => transitions.Replace(next(value)));

    private static Seq<OptionSpec<StageStep<ArchStage, Unit>>> Varied<T>(
        StageTransitions<ArchStage, Unit> transitions, ArchStage.Ending end, string caption, IterableNE<T> values, Func<Seq<T>, OptionType<T>> type, Func<ArchChoice, T> held, Func<ArchChoice, T, Fin<ArchChoice>> chosen) =>
        toSeq(values) switch {
            { Tail.IsEmpty: true } => [],
            var several => [OptionSpecs.Of(caption, type(several), held(end.Choice), value => chosen(end.Choice, value).Match(Succ: choice => transitions.Replace(end with { Choice = choice }), Fail: transitions.Retry))],
        };

    private static IO<StageStep<ArchStage, Unit>> Finished(RhinoDoc doc, StageTransitions<ArchStage, Unit> transitions, ArchState arch) =>
        Commits.WithinRedraw(doc, new RedrawPolicy.AllViews(Deferred: true), ArchObjects.Definition.Add(doc, arch, None, None))
            .Bracket()
            .Bind(_ => transitions.Done(unit));

    // --- [PREVIEWS]

    private static IO<T> Previewed<T>(RhinoDoc doc, Point3d seed, Func<Point3d, Widget> preview, Func<Seq<PointHandler>, IO<T>> prompt) =>
        (from cursor in atomIO(seed)
         from shown in Hosts.Lower(new WidgetBinding<Point3d>(cursor.ValueIO, static _ => IO.pure(unit)) { Changed = Some(Subscriptions.Changed(cursor).Choose(static _ => Some(unit))) }, state => preview(state.Value), doc)
         from step in prompt(Seq(
             PointHandler.MouseMove(args => writeIO(cursor, args.Point).Map(static _ => unit)),
             PointHandler.DynamicDraw(args => shown.Draw(args.Display))))
         select step).Bracket();

    private static Widget Preview(Tolerances tolerances, Line baseline, Option<ArchState> arch) =>
        new Part(new Primitive.Path(baseline.From, baseline.To)) { Role = WidgetRole.Guide } + arch.Map(held => (Widget)ArchHandles.Built(tolerances, held)).IfNone(Widget.Empty);
}

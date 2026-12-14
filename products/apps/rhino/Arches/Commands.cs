using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Document;
using Rasm.RhinoCommon.Document.Units;
using Rasm.RhinoCommon.Widgets;
using Rhino;

namespace Arches;

// --- [MODELS] --------------------------------------------------------------------------

[RegularUnion]
internal abstract partial record ArchStage {
    public sealed record Starting(ArchChoice Choice, bool BothSides) : ArchStage;

    public sealed record Ending(ArchChoice Choice, bool BothSides, Point3d Start, Vector3d Normal, bool Flip) : ArchStage {
        public Line Baseline(Point3d end) => new(BothSides ? Start + (Start - end) : Start, end);

        public Fin<ArchState> Spanned(Point3d end) {
            Line line = Baseline(end);
            return ArchSpan.Validated(line.From, line.To, Flip ? -Normal : Normal)
                .Map(span => new ArchState(Choice, span, line.Length / 2d, ArchForm.Profile, ArchBody.Proportioned(line.Length)));
        }
    }

    public sealed record Rising(ArchState Arch) : ArchStage;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ArchCommand {

    // --- [COMMANDS]

    public static CommandDefinition<CommandInput.Run> Definition { get; } = new(nameof(Arch), new CommandInput.Run(static (doc, _, _) => Tolerances.Read(doc, Space.Model).Bind(tolerances =>
        Getters.Stages<ArchStage, Unit>(new ArchStage.Starting(ArchChoice.First(Arch.Items[0]), BothSides: false), (stage, transitions) => Prompt(doc, tolerances, stage, transitions)))));

    // --- [STAGES]

    private static IO<StageStep<ArchStage, Unit>> Prompt(RhinoDoc doc, Tolerances tolerances, ArchStage stage, StageTransitions<ArchStage, Unit> transitions)
        => stage.Switch((Doc: doc, Tolerances: tolerances, Transitions: transitions),
            starting: static (at, start) => Getters.Point(at.Doc, new PointRequest<StageStep<ArchStage, Unit>>(start.BothSides ? "Middle of span" : "Start of span") {
                Accept = at.Transitions.Accept,
                Options = Seq(
                    OptionSpec.Of(nameof(ArchChoice.Type), OptionType.List(toSeq(Arch.Items), static type => type.Key), start.Choice.Type, type => at.Transitions.Replace(start with { Choice = ArchChoice.First(type) })),
                    Toggle(at.Transitions, nameof(ArchStage.Starting.BothSides), start.BothSides, both => start with { BothSides = both })),
            }, pick => Conversions.Required(pick.Pick.View).Match(
                Succ: view => at.Transitions.Advance(new ArchStage.Ending(start.Choice, start.BothSides, pick.Pick.Point, view.ConstructionPlane.Normal, Flip: false)),
                Fail: at.Transitions.Retry)),
            ending: static (at, end) => Hosts.Preview(at.Doc, end.Start, cursor => Preview(at.Tolerances, end.Baseline(cursor), end.Spanned(cursor).ToOption().Filter(_ => end.Choice.Construction.RiseRatios.IsSingleton)),
                handlers => Getters.Point(at.Doc, new PointRequest<StageStep<ArchStage, Unit>>("End of span") {
                    Accept = at.Transitions.Accept,
                    Base = end.Start,
                    Options = Seq(
                            Toggle(at.Transitions, nameof(ArchStage.Ending.BothSides), end.BothSides, both => end with { BothSides = both }),
                            Toggle(at.Transitions, nameof(ArchStage.Ending.Flip), end.Flip, flip => end with { Flip = flip }))
                        + Varied(at.Transitions, end, ArchChoice.Crowns, static crowns => OptionType.List(crowns, static crown => crown.Key))
                        + Varied(at.Transitions, end, ArchChoice.LobeCounts, static counts => OptionType.Integer(counts.Head, counts.Last)),
                    Handlers = handlers,
                }, pick => end.Spanned(pick.Pick.Point).Match(
                    Succ: arch => end.Choice.Construction.RiseRatios.IsSingleton ? Finished(at.Doc, at.Transitions, arch) : at.Transitions.Advance(new ArchStage.Rising(arch)),
                    Fail: at.Transitions.Retry))),
            rising: static (at, rise) => Hosts.Preview(at.Doc, rise.Arch.Span.Frame.Origin, cursor => Preview(at.Tolerances, rise.Arch.Span.Baseline, Some(rise.Arch with { Rise = rise.Arch.Span.Rise(cursor) })),
                handlers => Getters.Point(at.Doc, new PointRequest<StageStep<ArchStage, Unit>>("Crown of arch or rise") {
                    Accept = at.Transitions.Accept with {
                        Number = new NumberEntry<StageStep<ArchStage, Unit>>.Plain(Zero: false, height => rise.Arch.Risen(at.Tolerances, height).Match(
                            Succ: arch => Finished(at.Doc, at.Transitions, arch),
                            Fail: at.Transitions.Retry)),
                    },
                    Configure = [getter => IO.lift(() => getter.DrawLineFromPoint(rise.Arch.Span.Frame.Origin, showDistanceInStatusBar: true))
                        >> Products.Accepted(() => getter.Constrain(new Line(rise.Arch.Span.Frame.Origin, rise.Arch.Span.Frame.YAxis, 1d)))],
                    Handlers = handlers,
                }, pick => Finished(at.Doc, at.Transitions, rise.Arch with { Rise = rise.Arch.Span.Rise(pick.Pick.Point) }))));

    // --- [TRANSITIONS]

    private static OptionSpec<StageStep<ArchStage, Unit>> Toggle(StageTransitions<ArchStage, Unit> transitions, string caption, bool initial, Func<bool, ArchStage> next)
        => OptionSpec.Of(caption, OptionType.Toggle(LabelPair.NoYes), initial, value => transitions.Replace(next(value)));

    private static Seq<OptionSpec<StageStep<ArchStage, Unit>>> Varied<T>(StageTransitions<ArchStage, Unit> transitions, ArchStage.Ending end, ArchVariation<T> variation, Func<Seq<T>, OptionType<T>> type)
        => variation.Several(end.Choice).Map(offered => OptionSpec.Of(variation.Caption, type(offered), variation.Held(end.Choice),
            value => variation.Chosen(end.Choice, value).Match(Succ: choice => transitions.Replace(end with { Choice = choice }), Fail: transitions.Retry))).ToSeq();

    private static IO<StageStep<ArchStage, Unit>> Finished(RhinoDoc doc, StageTransitions<ArchStage, Unit> transitions, ArchState arch)
        => Commits.WithinRedraw(doc, new RedrawPolicy.AllViews(Deferred: true), ArchState.Definition.Add(doc, arch, None, None))
            .Bracket()
            .Bind(_ => transitions.Done(unit));

    // --- [PREVIEWS]

    private static Widget Preview(Tolerances tolerances, Line baseline, Option<ArchState> arch)
        => new Part(new Primitive.Path(baseline.From, baseline.To)) { Role = WidgetRole.Guide } + arch.Map(held => (Widget)ArchHandles.Built(tolerances, held)).IfNone(Widget.Empty);
}

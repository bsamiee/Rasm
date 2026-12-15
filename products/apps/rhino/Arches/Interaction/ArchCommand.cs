using Arches.Masonry;
using Arches.Profiles;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Widgets;
using Rasm.UI.Editing.Properties;

namespace Arches.Interaction;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record Placing(ArchShape Shape, ArchProportions Proportions) {
    public bool BothSides { get; init; }
    public bool Flip { get; init; }
    public Option<(Point3d Start, Vector3d Normal)> From { get; init; }
    public Option<Point3d> End { get; init; }

    public Option<Line> Baseline(Point3d end) => From.Map(start => new Line(BothSides ? start.Start + (start.Start - end) : start.Start, end));

    public Fin<Arch> Spanned(Point3d end)
        => (from line in Baseline(end)
            from start in From
            select (Line: line, Normal: Flip ? -start.Normal : start.Normal))
            .ToFin(Fault.Of(RhinoReason.Missing, nameof(From)))
            .Bind(placed => ArchSpan.Validated(placed.Line.From, placed.Line.To, placed.Normal)
                .Map(span => new Arch(Shape, span, placed.Line.Length / 2d, ArchForm.Profile, ArchBody.Proportioned(placed.Line.Length, Proportions))));
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class ArchCommand {

    // --- [OPTIONS]

    public static Property<Placing, ArchType> Type { get; } = Property.Of(static (Placing stage) => stage.Shape.Type, static (stage, type) => stage with { Shape = stage.Shape.Following(type) });

    public static Property<Placing, bool> BothSides { get; } = Property.Of(static (Placing stage) => stage.BothSides);

    public static Seq<Property<Placing>> Options { get; } = [
        Type,
        Property.Of(static (Placing stage) => stage.Shape.Crown),
        Property.Of(static (Placing stage) => stage.Shape.Lobes),
        BothSides,
        Property.Of(static (Placing stage) => stage.Flip),
    ];

    // --- [COMMAND]

    public static CommandDefinition Definition { get; } = new(nameof(Arch), new CommandInput.Document(static run =>
        from tolerances in Tolerances.Read(run.Document, Space.Model)
        from proportions in ArchProportions.Stored.Read
        from placed in new Stages<Placing, Arch>(new Placing(ArchShape.First(ArchType.Semicircular), proportions), stage => Next(tolerances, stage)) { Properties = Options }.Ask(run.Document)
        from edited in ArchesPanel.Interface.Edit(run.Document, placed)
        from added in Commits.Commit(run.Document, nameof(Arch), edited.Traverse(arch => Arch.Definition.Add(run.Document, arch)).As(), Some<Redraw>(new Redraw.AllViews(Deferred: true)))
        select unit) {
        Properties = CommandProperties.Of(Some(new Placing(ArchShape.First(ArchType.Semicircular), new ArchProportions())), Options),
    });

    // --- [STAGES]

    private static Prompt<StageStep<Placing, Arch>> Next(Tolerances tolerances, Placing stage)
        => stage.From.Match(
            None: () => Prompt.Of(stage.BothSides ? "Middle of span" : "Start of span", new PointRequest(), pick =>
                IO.lift(pick.View.ToFin(Fault.Of(RhinoReason.Missing, nameof(PointPick.View))))
                    .Map(StageStep<Placing, Arch> (view) => new StageStep<Placing, Arch>.Next(stage with { From = (pick.Point, view.ConstructionPlane.Normal) }))),
            Some: start => stage.End.Bind(end => stage.Spanned(end).ToOption()).Match(
                None: () => Prompt.Of("End of span", new PointRequest {
                    Base = start.Start,
                    Preview = Some<Func<PointMove, Widget>>(move =>
                        stage.Baseline(move.At).Map(static line => (Widget)new WidgetPart(new Primitive.Path(line.From, line.To)) { Role = WidgetRole.Guide }).IfNone(Widget.Empty)
                        + stage.Spanned(move.At).Map(ArchInterface.Preview).IfFail(Widget.Empty)),
                }, pick => IO.lift(stage.Spanned(pick.Point)).Map(StageStep<Placing, Arch> (arch) => arch.Shape.Profile.RiseRatios.IsSingleton
                    ? new StageStep<Placing, Arch>.Done(arch)
                    : new StageStep<Placing, Arch>.Next(stage with { End = pick.Point }))),
                Some: arch => Prompt.Of("Crown of arch or rise", new PointRequest {
                    Base = arch.Span.Frame.Origin,
                    Guide = new Guide { Constraint = new GuideConstraint.OnLine(new Line(arch.Upright.Position, arch.Upright.Direction)) },
                    Preview = Some<Func<PointMove, Widget>>(move => ArchInterface.Preview(arch with { Rise = arch.Span.Rise(move.At) })),
                }, pick => IO.pure<StageStep<Placing, Arch>>(new StageStep<Placing, Arch>.Done(arch with { Rise = arch.Span.Rise(pick.Point) }))) with {
                    Accepts = new() {
                        Values = [AcceptedValue<StageStep<Placing, Arch>>.Of(Property.Of(static (Arch held) => held.Rise).Domain(arch), rise =>
                            IO.lift(arch.Risen(tolerances, rise)).Map(static StageStep<Placing, Arch> (risen) => new StageStep<Placing, Arch>.Done(risen)))],
                    },
                }));
}

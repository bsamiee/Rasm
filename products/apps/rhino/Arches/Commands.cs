using Rasm.Rhino;
using Rasm.Rhino.Commands;
using Rasm.Rhino.Document;
using Rasm.Rhino.Document.Units;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.Display;

namespace Arches;

// --- [MODELS] --------------------------------------------------------------------------

[Union]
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

internal static class ArchPrompts {

    // --- [OPTIONS]

    public const string Type = "Type";
    public const string BothSides = "BothSides";

    // --- [COMMANDS]

    public static IO<Unit> Run(RhinoDoc doc, ArchFamily family) =>
        Tolerances.Read(doc, Space.Model).Bind(tolerances =>
            Getters.Stages<ArchStage, Unit>(new ArchStage.Starting(ArchChoice.First(family.Choices[0]), BothSides: false), (stage, kit) => Prompt(doc, family, tolerances, stage, kit)));

    // --- [STAGES]

    private static IO<StageStep<ArchStage, Unit>> Prompt(RhinoDoc doc, ArchFamily family, Tolerances tolerances, ArchStage stage, StageKit<ArchStage, Unit> kit) =>
        stage.Switch((Doc: doc, Family: family, Tolerances: tolerances, Kit: kit),
            starting: static (at, start) => Getters.Point(at.Doc, new PointRequest<StageStep<ArchStage, Unit>>(start.BothSides ? "Middle of span" : "Start of span") {
                Accept = at.Kit.Accept,
                Options = Seq(
                    OptionSpecs.Of(Type, OptionType.List(at.Family.Choices, static arch => arch.Key), start.Choice.Arch, arch => at.Kit.Replace(start with { Choice = ArchChoice.First(arch) })),
                    Toggle(at.Kit, BothSides, LabelPair.NoYes, start.BothSides, both => start with { BothSides = both })),
            }, pick => Conversions.Required(pick.Pick.View).Match(
                Succ: view => at.Kit.Advance(new ArchStage.Ending(start.Choice, start.BothSides, pick.Pick.Point, view.ConstructionPlane.Normal, Flip: false)),
                Fail: at.Kit.Retry)),
            ending: static (at, end) => Getters.Point(at.Doc, new PointRequest<StageStep<ArchStage, Unit>>("End of span") {
                Accept = at.Kit.Accept,
                Configure = [getter => IO.lift(() => getter.SetBasePoint(end.Start, showDistanceInStatusBar: true))],
                Options = Seq(
                        Toggle(at.Kit, BothSides, LabelPair.NoYes, end.BothSides, both => end with { BothSides = both }),
                        Toggle(at.Kit, "Flip", LabelPair.NoYes, end.Flip, flip => end with { Flip = flip }))
                    + Varied(at.Kit, end, "Shape", end.Choice.Arch.Crowns, static crowns => OptionType.List(crowns, static crown => crown.Key), static choice => choice.Crown, static (choice, crown) => ArchChoice.Validated(choice.Arch, crown, choice.Lobes))
                    + Varied(at.Kit, end, nameof(ArchChoice.Lobes), end.Choice.Arch.Lobes, static counts => OptionType.Integer(counts.Head, counts.Last), static choice => choice.Lobes, static (choice, lobes) => ArchChoice.Validated(choice.Arch, choice.Crown, lobes)),
                Handlers = [PointHandler.DynamicDraw(args => end.Spanned(args.CurrentPoint).Match(
                    Succ: arch => Drawn(args.Display, at.Tolerances, arch, shown: end.Choice.Construction.Ratios.IsSingleton),
                    Fail: _ => IO.lift(() => Ends(args.Display, end.Baseline(args.CurrentPoint)))))],
            }, pick => end.Spanned(pick.Pick.Point).Match(
                Succ: arch => end.Choice.Construction.Ratios.IsSingleton ? Finished(at.Doc, at.Tolerances, at.Kit, arch) : at.Kit.Advance(new ArchStage.Rising(arch)),
                Fail: at.Kit.Retry)),
            rising: static (at, rise) => Getters.Point(at.Doc, new PointRequest<StageStep<ArchStage, Unit>>("Apex point or rise") {
                Accept = at.Kit.Accept with {
                    Number = new NumberEntry<StageStep<ArchStage, Unit>>.Plain(Zero: false, height => rise.Arch.Risen(at.Tolerances, height).Match(
                        Succ: arch => Finished(at.Doc, at.Tolerances, at.Kit, arch),
                        Fail: at.Kit.Retry)),
                },
                Configure = [getter =>
                    from frame in IO.pure(rise.Arch.Span.Frame)
                    from based in IO.lift(() => {
                        getter.SetBasePoint(frame.Origin, showDistanceInStatusBar: true);
                        getter.DrawLineFromPoint(frame.Origin, showDistanceInStatusBar: true);
                    })
                    from constrained in Products.Accepted(() => getter.Constrain(new Line(frame.Origin, frame.YAxis, 1d)))
                    select unit],
                Handlers = [PointHandler.DynamicDraw(args => Drawn(args.Display, at.Tolerances, rise.Arch with { Rise = rise.Arch.Span.Rise(args.CurrentPoint) }, shown: true))],
            }, pick => Finished(at.Doc, at.Tolerances, at.Kit, rise.Arch with { Rise = rise.Arch.Span.Rise(pick.Pick.Point) })));

    // --- [TRANSITIONS]

    private static OptionSpec<StageStep<ArchStage, Unit>> Toggle(StageKit<ArchStage, Unit> kit, string caption, LabelPair labels, bool initial, Func<bool, ArchStage> next) =>
        OptionSpecs.Of(caption, OptionType.Toggle(labels), initial, value => kit.Replace(next(value)));

    private static Seq<OptionSpec<StageStep<ArchStage, Unit>>> Varied<T>(
        StageKit<ArchStage, Unit> kit, ArchStage.Ending end, string caption, IterableNE<T> values, Func<Seq<T>, OptionType<T>> type, Func<ArchChoice, T> held, Func<ArchChoice, T, Fin<ArchChoice>> chosen) =>
        toSeq(values) switch {
            { Tail.IsEmpty: true } => [],
            var several => [OptionSpecs.Of(caption, type(several), held(end.Choice), value => chosen(end.Choice, value).Match(Succ: choice => kit.Replace(end with { Choice = choice }), Fail: kit.Retry))],
        };

    private static IO<StageStep<ArchStage, Unit>> Finished(RhinoDoc doc, Tolerances tolerances, StageKit<ArchStage, Unit> kit, ArchState arch) =>
        Commits.WithinRedraw(doc, new RedrawPolicy.AllViews(Deferred: true),
                from profile in ArchGeometry.Profile(tolerances, arch)
                from added in IO.lift(Conversions.Required(Conversions.Present(doc.Objects.AddCurve(profile))))
                select unit)
            .Bracket()
            .Bind(kit.Done);

    // --- [FEEDBACK]

    private static IO<Unit> Drawn(DisplayPipeline display, Tolerances tolerances, ArchState arch, bool shown) =>
        (from profile in (shown ? Some(ArchGeometry.Profile(tolerances, arch)) : None).Traverse(static held => held).As() | @catch(Getters.Retried, static _ => IO.pure(Option<Curve>.None))
         from drawn in IO.lift(() => {
             Plane frame = arch.Span.Frame;
             Vector3d reach = arch.Span.Baseline.Length * frame.YAxis;
             Ends(display, arch.Span.Baseline);
             display.DrawDottedLine(frame.Origin - reach, frame.Origin + reach, AppearanceSettings.TrackingColor);
             display.DrawPoint(frame.Origin, AppearanceSettings.FeedbackColor);
             foreach (Curve segment in profile.ToSeq().Bind(static curve => curve is PolyCurve chain ? toSeq(chain.Explode()) : Seq(curve)))
                 Figure(display, segment);
         })
         select drawn).Bracket();

    private static void Figure(DisplayPipeline display, Curve curve) {
        display.DrawCurve(curve, AppearanceSettings.FeedbackColor);
        if (curve is not ArcCurve { Arc: var arc }) return;
        display.DrawPoint(arc.Center, AppearanceSettings.FeedbackColor);
        display.DrawPoint(arc.MidPoint, AppearanceSettings.FeedbackColor);
        Ends(display, new Line(arc.StartPoint, arc.EndPoint));
    }

    private static void Ends(DisplayPipeline display, Line chord) {
        display.DrawLine(chord, AppearanceSettings.TrackingColor);
        display.DrawPoint(chord.From, AppearanceSettings.TrackingColor);
        display.DrawPoint(chord.To, AppearanceSettings.TrackingColor);
    }
}

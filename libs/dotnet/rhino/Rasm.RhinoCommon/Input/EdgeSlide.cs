using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Deformation;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rhino;

namespace Rasm.RhinoCommon.Input;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record EdgeSlideRequest<TGeometry>(TGeometry Geometry, Seq<ComponentIndex> Components) : Request<(TGeometry Geometry, EdgeSlide Slide)>
    where TGeometry : GeometryBase {
    public EdgeSlide Slide { get; init; } = new();
    public Option<double> MinimumEdgeLength { get; init; }

    public IO<T> Within<T>(RhinoDoc doc, Func<EdgeSlider<TGeometry>, IO<T>> useSlider)
        => (from supported in IO.lift(() => Fault.Unless(Geometry is Mesh or SubD, RhinoReason.Mismatched, Geometry.ObjectType))
            from minimum in MinimumEdgeLength.Match(
                Some: static length => IO.pure(length),
                None: () => Tolerances.Read(doc, Space.Model).Map(static tolerances => tolerances.Absolute))
            from slider in EdgeSlider<TGeometry>.Open(Geometry, Components, minimum)
            from result in useSlider(slider)
            select result).Bracket().OnMainThread;

    public override IO<T> Ask<T>(RhinoDoc doc, Prompt<T> prompt, Func<(TGeometry Geometry, EdgeSlide Slide), IO<T>> answered)
        => Within(doc, slider => IO.lift(() => Conversions.Present(Geometry.GetBoundingBox(accurate: true)))
            .Bind(bounds => new Stages<EdgeSlide, T>(Slide, slide => Staged(prompt.Bind(static value => Done(value)), slider, bounds, slide, answered)) {
                Properties = Property.Derived<EdgeSlide>(),
            }.Ask(doc)));

    private Prompt<StageStep<EdgeSlide, T>> Staged<T>(
        Prompt<StageStep<EdgeSlide, T>> prompt, EdgeSlider<TGeometry> slider, Option<BoundingBox> bounds, EdgeSlide slide, Func<(TGeometry Geometry, EdgeSlide Slide), IO<T>> answered)
        => Prompt.Of(prompt.Text, new PointRequest {
            Guide = new Guide { Constraint = new GuideConstraint.OnGeometry(Geometry) { PicksOffGeometry = true }, DrawBounds = bounds },
        }.Previewed(move => new Widget(new WidgetPart(new Primitive.Built((move.At, slide), _ =>
            slider.Track(slide, move.At).Map(static tracked => tracked.Map<GeometryBase>(static sample => sample.Geometry).ToSeq()))))), pick => slider.Track(slide, pick.Point)
            .Bind(tracked => IO.lift(tracked.ToFin(Fault.Of(RhinoReason.Declined, pick.Point))))
            .Bind(tracked => answered((tracked.Geometry, tracked.Slide))).Bind(static value => Done(value))) with {
            Options = prompt.Options,
            Accepts = prompt.Accepts with {
                Nothing = prompt.Accepts.Nothing
                    || Some(new NothingEntry<StageStep<EdgeSlide, T>>(Some(string.Create(LocalText.Culture, $"{slide.Amount}")), Applied(slider, slide, answered))),
                Values = prompt.Accepts.Values.Add(AcceptedValue.Of(new Domain<double>.Measured(Scale.Free), amount => Applied(slider, slide with { Amount = amount }, answered))),
            },
            TransparentCommands = prompt.TransparentCommands,
        };

    private static IO<StageStep<EdgeSlide, T>> Applied<T>(EdgeSlider<TGeometry> slider, EdgeSlide slide, Func<(TGeometry Geometry, EdgeSlide Slide), IO<T>> answered)
        => slider.Apply(slide).Bind(geometry => answered((geometry, slide))).Bind(static value => Done(value));

    private static IO<StageStep<EdgeSlide, T>> Done<T>(T value) => IO.pure<StageStep<EdgeSlide, T>>(new StageStep<EdgeSlide, T>.Done(value));
}

using Rasm.RhinoCommon.Modeling.Meshes;
using Rasm.RhinoCommon.Units;

namespace Rasm.RhinoCommon.Modeling.Analysis;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record DeviationSample(Line Line, bool HasCounterpart,
    (ComponentIndex Component, Option<double> U, Option<double> V) Source, (ComponentIndex Component, Option<double> U, Option<double> V) Target) {
    public double Distance => Line.Length;

    internal static Option<DeviationSample> Of(BrepDeviationSample sample) {
        static (ComponentIndex, Option<double>, Option<double>) Location(ComponentIndex component, Point2d at)
            => (component, Conversions.Present(at.X), Conversions.Present(at.Y));

        return double.IsFinite(sample.Deviation)
            ? Some(new DeviationSample(sample.Line, sample.HasCounterpart, Location(sample.Component, sample.Parameters),
                Location(sample.CounterpartComponent, sample.CounterpartParameters)))
            : None;
    }
}

public sealed record DeviationMeasure(
    Option<DeviationSample> Maximum, Option<double> Mean, int OverlapCount, int OutsideCount, Option<DeviationSample> MaximumOutside,
    Seq<DeviationSample> Samples, Option<MeshField> Field) {
    internal static Fin<DeviationMeasure> Of(BrepDeviationMeasure direction)
        => Optional(direction.Mesh).Traverse(mesh => MeshField.Validated(mesh, MeshVertexSpace.Vertex, toSeq(direction.VertexDeviations).Map(Conversions.Present).Strict())).As()
            .Map(field => new DeviationMeasure(DeviationSample.Of(direction.Maximum), Conversions.Present(direction.MeanDeviation), direction.OverlapCount, direction.OutsideCount,
                DeviationSample.Of(direction.MaximumOutside), toSeq(direction.Samples).Choose(DeviationSample.Of).Strict(), field));
}

public sealed record SurfaceDeviation(DeviationMeasure Forward, Option<DeviationMeasure> Reverse) : Shapes {
    public Option<(DeviationSample Sample, bool Reversed)> Maximum
        => Reverse.Bind(static row => row.Maximum).Filter(sample => Forward.Maximum.ForAll(first => sample.Distance > first.Distance))
            .Map(static sample => (sample, true)) || Forward.Maximum.Map(static sample => (sample, false));

    public override Seq<GeometryBase> Geometry => [.. Forward.Cons(Reverse.ToSeq()).Choose(static row => row.Field).Map(static mesh => mesh.Source)];

    public static IO<SurfaceDeviation> Between(Conditions conditions, Brep first, Brep second, bool bothDirections = true,
        Option<int> sampleCount = default, bool keepSamples = false, bool sampleMesh = false)
        => Operations.Detached(Seq(first, second), held => (
            from token in cancelToken
            from count in IO.lift(Fault.Unless(sampleCount.ForAll(static value => value > 0), RhinoReason.OutOfRange, sampleCount))
            from result in Scopes.Captured(() => {
                BrepDeviationOptions options = new() {
                    BothDirections = bothDirections, KeepSamples = keepSamples, SampleMesh = sampleMesh,
                    CancellationToken = token, ProgressReporter = conditions.Progress.ValueUnsafe(),
                };
                sampleCount.Iter(value => options.SampleCount = value);
                return Brep.ComputeDeviation(held[0], held[1], conditions.Tolerances.Absolute, options);
            }, static answer => [answer?.AToB.Mesh, answer?.BToA?.Mesh])
            from active in token.Active
            from answer in IO.lift(Conversions.Required(result))
            from forward in IO.lift(DeviationMeasure.Of(answer.AToB))
            from reverse in IO.lift(Optional(answer.BToA).Traverse(DeviationMeasure.Of).As())
            select new SurfaceDeviation(forward, reverse)).BracketFail());
}

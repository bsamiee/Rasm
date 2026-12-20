namespace Rasm.Geometry.Fields;

// --- [SERVICES] --------------------------------------------------------------------------

internal closed record FieldTree(Bounds Extent, double Steepness) {
    private sealed record Leaf(ScalarField Field, Bounds Box) : FieldTree(Box, Field.Steepness);
    private sealed record Branch(FieldTree Left, FieldTree Right, Bounds Box)
        : FieldTree(Box, double.Min(Left.Steepness, Right.Steepness));

    private static readonly ImmutableArray<Func<Vector3D<double>, double>> s_axes = [static at => at.X, static at => at.Y, static at => at.Z];

    internal static FieldTree Build(Seq<(ScalarField Field, Bounds Extent)> items)
        => Split([.. items.Map(static item => (item.Field, item.Extent, item.Extent.Center))]);

    internal (double Distance, Option<ScalarField> Field) Nearest(Vector3D<double> point, (double Distance, Option<ScalarField> Field) held, bool identify)
        => Floor(point, held.Distance) >= held.Distance ? held : Traverse(point, held, identify);

    private double Floor(Vector3D<double> point, double held) {
        Vector3D<double> reach = Extent.Reach(point).Upper(default);
        double peak = reach.Extent;
        return peak switch {
            0d => double.NegativeInfinity,
            _ when Steepness * peak >= held => double.PositiveInfinity,
            > 0d and < double.PositiveInfinity => Steepness * reach.Norm,
            _ => double.PositiveInfinity,
        };
    }

    private (double Distance, Option<ScalarField> Field) Traverse(Vector3D<double> point, (double Distance, Option<ScalarField> Field) held, bool identify) {
        return this switch {
            Leaf(var field, _) => Measured(field),
            Branch(var left, var right, _) => Closest(left, right),
        };

        (double Distance, Option<ScalarField> Field) Measured(ScalarField field) {
            double measured = field.Distance(point);
            return (double.Min(held.Distance, measured), identify && measured < held.Distance ? Some(field) : held.Field);
        }

        (double Distance, Option<ScalarField> Field) Closest(FieldTree left, FieldTree right) {
            double leftFloor = left.Floor(point, held.Distance);
            double rightFloor = right.Floor(point, held.Distance);
            (FieldTree near, double nearFloor, FieldTree far, double farFloor) = leftFloor <= rightFloor
                ? (left, leftFloor, right, rightFloor)
                : (right, rightFloor, left, leftFloor);
            (double Distance, Option<ScalarField> Field) closer = nearFloor >= held.Distance ? held : near.Traverse(point, held, identify);
            return farFloor >= closer.Distance ? closer : far.Traverse(point, closer, identify);
        }
    }

    private static FieldTree Split(ImmutableArray<(ScalarField Field, Bounds Extent, Vector3D<double> Center)> parts)
        => parts switch {
            [var only] => new Leaf(only.Field, only.Extent),
            _ => parts.Select(static part => part.Extent).Aggregate(static (held, next) => held.Union(next)) switch {
                var extent when parts.Length <= 8 || !double.IsFinite(extent.SurfaceArea) => MedianSplit(parts, extent),
                var extent => SahSplit(parts, extent),
            },
        };

    private static Branch MedianSplit(ImmutableArray<(ScalarField Field, Bounds Extent, Vector3D<double> Center)> parts, Bounds extent) {
        Vector3D<double> half = extent.HalfSize;
        Func<Vector3D<double>, double> axis = s_axes.Select(along => (Along: along, Length: along(half))).MaxBy(static row => row.Length).Along;
        ImmutableArray<(ScalarField Field, Bounds Extent, Vector3D<double> Center)> sorted = parts.Sort((left, right) => axis(left.Center).CompareTo(axis(right.Center)));
        int middle = sorted.Length / 2;
        return new Branch(Split(sorted[..middle]), Split(sorted[middle..]), extent);
    }

    private static Branch SahSplit(ImmutableArray<(ScalarField Field, Bounds Extent, Vector3D<double> Center)> parts, Bounds extent) {
        (ImmutableArray<(ScalarField Field, Bounds Extent, Vector3D<double> Center)> Sorted, int Index, double Cost) best = s_axes
            .Select(axis => {
                ImmutableArray<(ScalarField Field, Bounds Extent, Vector3D<double> Center)> sorted = parts.Sort((left, right) => axis(left.Center).CompareTo(axis(right.Center)));
                Seq<Bounds> boxes = toSeq(sorted.Select(static item => item.Extent)).Strict();
                Seq<Bounds> leftBoxes = boxes.Tail.Scan(boxes[0], static (held, next) => held.Union(next)).Strict();
                Seq<Bounds> rightBoxes = boxes.Rev().Tail.Scan(boxes[^1], static (held, next) => held.Union(next)).Rev().Strict();
                (int Index, double Cost) cut = Enumerable.Range(1, boxes.Count - 1)
                    .Select(index => {
                        double portion = index / (double)boxes.Count;
                        return (Index: index, Cost: portion * leftBoxes[index - 1].SurfaceArea + (1d - portion) * rightBoxes[index].SurfaceArea);
                    })
                    .MinBy(candidate => (candidate.Cost, int.Abs(candidate.Index - boxes.Count / 2)));
                return (Sorted: sorted, cut.Index, cut.Cost);
            })
            .MinBy(static candidate => candidate.Cost);
        return new Branch(Split(best.Sorted[..best.Index]), Split(best.Sorted[best.Index..]), extent);
    }
}

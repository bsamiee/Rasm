using System.Collections.Generic;
using System.ComponentModel;
using System.Numerics;
using Rasm.Geometry.Curves;

namespace Rasm.Imaging;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Paths one after another as native code reads them. Arcs of an ellipse are conics of a quarter turn at most, each with its weight")]
public sealed class VectorOutlines {
    private readonly List<vector_path> _paths = [];
    private readonly List<vector_verb> _verbs = [];
    private readonly List<Vector2> _points = [];
    private readonly List<float> _weights = [];

    public IReadOnlyList<vector_path> Paths => _paths;
    public IReadOnlyList<vector_verb> Verbs => _verbs;
    public IReadOnlyList<Vector2> Points => _points;
    public IReadOnlyList<float> Weights => _weights;

    [Description("Adds a path and answers its place among them")]
    public uint Add(VectorPath path) {
        int first = _verbs.Count;
        ignore(path.Subpaths.Iter(subpath => {
            ignore(Followed(vector_verb.move, subpath.Start));
            ignore(subpath.Segments.Fold(subpath.Start, Passed));
            ignore(subpath.Closed ? Followed(vector_verb.close) : unit);
        }));
        _paths.Add(new vector_path { verb_count = (uint)(_verbs.Count - first) });
        return (uint)_paths.Count - 1u;
    }

    private Unit Followed(vector_verb verb, params ReadOnlySpan<Complex> points) {
        _verbs.Add(verb);
        foreach (Complex point in points)
            _points.Add(new Vector2((float)point.Real, (float)point.Imaginary));
        return unit;
    }

    private Complex Passed(Complex start, VectorSegment segment) {
        ignore(segment switch {
            VectorSegment.Line => Followed(vector_verb.line, segment.End),
            VectorSegment.Quadratic quadratic => Followed(vector_verb.quadratic, quadratic.Control, segment.End),
            VectorSegment.Cubic cubic => Followed(vector_verb.cubic, cubic.StartControl, cubic.EndControl, segment.End),
            VectorSegment.Arc arc => arc.Centered(start).Match(Some: held => Turned(held, segment.End), None: () => Followed(vector_verb.line, segment.End)),
        });
        return segment.End;
    }

    private Unit Turned(EllipticalArc arc, Complex end) {
        int count = int.Max(1, (int)double.Ceiling(double.Abs(arc.Sweep) / (double.Pi / 2d) - 1e-9d));
        double weight = double.Cos(arc.Sweep / count / 2d);
        return toSeq(Range(0, count)).Iter(index => {
            _weights.Add((float)weight);
            ignore(Followed(vector_verb.conic, arc.Center + (arc.At((index + 0.5d) / count) - arc.Center) / weight, index == count - 1 ? end : arc.At((index + 1d) / count)));
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class VectorFillRules {
    extension(VectorFillRule rule) {
        public vector_fill_rule Code
            => rule switch {
                VectorFillRule.NonZero => vector_fill_rule.nonzero,
                VectorFillRule.EvenOdd => vector_fill_rule.evenodd,
                VectorFillRule.NonOverlapping => vector_fill_rule.nonoverlapping,
            };
    }
}

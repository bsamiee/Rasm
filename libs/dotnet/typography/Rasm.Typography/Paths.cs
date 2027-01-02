using System.Numerics;
using Rasm.Geometry.Curves;
using SkiaSharp;

namespace Rasm.Typography;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Paths {
    extension(VectorPath path) {
        public SKPath Drawn() {
            using SKPathBuilder builder = new();
            foreach (VectorSubpath contour in path.Subpaths) {
                builder.MoveTo(Point(contour.Start));
                foreach (VectorSegment segment in contour.Segments) {
                    SKPoint end = Point(segment.End);
                    switch (segment) {
                        case VectorSegment.Line:
                            builder.LineTo(end);
                            break;
                        case VectorSegment.Quadratic curve:
                            builder.ConicTo(Point(curve.Control), end, (float)curve.Weight);
                            break;
                        case VectorSegment.Cubic curve:
                            builder.CubicTo(Point(curve.StartControl), Point(curve.EndControl), end);
                            break;
                        case VectorSegment.Arc arc:
                            builder.ArcTo(new SKPoint((float)double.Abs(arc.RadiusX), (float)double.Abs(arc.RadiusY)), (float)arc.RotationDegrees,
                                arc.Large ? SKPathArcSize.Large : SKPathArcSize.Small, arc.Sweep ? SKPathDirection.Clockwise : SKPathDirection.CounterClockwise, end);
                            break;
                    }
                }

                if (contour.Closed) builder.Close();
            }

            return builder.Detach();

            static SKPoint Point(Complex at) => new((float)at.Real, (float)at.Imaginary);
        }
    }

    extension(SKPath path) {
        public VectorPath Outline() {
            using SKPath.RawIterator cursor = path.CreateRawIterator();
            Span<SKPoint> points = stackalloc SKPoint[4];
            Seq<VectorSubpath> contours = [];
            while (cursor.Next(points) is SKPathVerb.Move) {
                Complex start = At(points[0]);
                Seq<VectorSegment> segments = [];
                while (cursor.Peek() is not (SKPathVerb.Move or SKPathVerb.Close or SKPathVerb.Done))
                    segments = segments.Add(cursor.Next(points) switch {
                        SKPathVerb.Line => new VectorSegment.Line(At(points[1])),
                        SKPathVerb.Quad => new VectorSegment.Quadratic(At(points[1]), At(points[2])),
                        SKPathVerb.Conic => new VectorSegment.Quadratic(At(points[1]), At(points[2])) { Weight = cursor.ConicWeight() },
                        SKPathVerb.Cubic => new VectorSegment.Cubic(At(points[1]), At(points[2]), At(points[3])),
                        var verb => throw new InvalidOperationException(verb.ToString()),
                    });
                bool closed = cursor.Peek() is SKPathVerb.Close && cursor.Next(points) is SKPathVerb.Close;
                contours = contours.Add(new VectorSubpath(start, segments, closed));
            }

            return new VectorPath(contours);

            static Complex At(SKPoint point) => new(point.X, point.Y);
        }
    }
}

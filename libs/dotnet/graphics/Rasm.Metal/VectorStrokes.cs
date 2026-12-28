using System.ComponentModel;
using System.Numerics;
using System.Runtime.InteropServices;
using Rasm.ClangSharp;
using Rasm.Editing.Values;
using Rasm.Geometry.Curves;
using Rasm.Imaging;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Shading;
using Rasm.Metal.Commands;
using Rasm.Metal.Pipelines;
using UnitsNet;

namespace Rasm.Metal;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("A pen reading with its place and distance along the path in path units and the time since the pen came down")]
public readonly record struct VectorSample(Vector2 Place, float Distance) {
    public Fraction Pressure { get; init; } = Fraction.MaxValue;
    public Angle Altitude { get; init; } = Angle.FromDegrees(90);
    public Angle Azimuth { get; init; }
    public Angle Roll { get; init; }
    public NodaTime.Duration Time { get; init; }
    [Description("Four other readings at this place, such as tone or paper height")] public Vector4 Values { get; init; }

    internal vector_pen_sample Parameters() => new() {
        place = Place, distance = Distance, pressure = Pressure, altitude = (float)Altitude.Radians, azimuth = (float)Azimuth.Radians,
        roll = (float)Roll.Radians, time = (float)Time.TotalSeconds, values = Values,
    };
}

[Description("How a reading sets one part of a stroke. Widths are factors on the half width, angles in radians and lengths in millimeters. Answers for the same part multiply")]
public sealed record VectorControl(VectorDriver Driver, VectorTarget Target) {
    [Description("Curve from the reading to the answer. Without knots the answer is the reading itself")] public Response<float> Response { get; init; } = new();
    [Description("Which of the four other readings a values driver follows")] public FieldLane Lane { get; init; }
    [Description("Number of the draw for noise or a random choice. Equal numbers share a draw")] public uint Draw { get; init; }
    [Description("Apply a change of the left half width to the right as well")] public bool BothSides { get; init; }

    public static VectorControl Width(VectorDriver driver) => new(driver, VectorTarget.Left) { BothSides = true };

    internal unsafe field_control Parameters(PinnedMemory pins) {
        int lanes = Target is VectorTarget.Left && BothSides ? 2 : 1;
        FieldPart.Following following = new((int)Target, ((Field)0f).Through(Response), typeof(float), lanes, Once: false);
        (field_control control, field_knot[] knots) = following.Control();
        return control with {
            field = (uint)Driver,
            row = Draw,
            lane = Lane,
            reach = FieldReach.Strand,
            response = control.response with { knots = control.response.knots with { first = pins.Of<field_knot>(knots) } },
        };
    }
}

public readonly record struct VectorMark(Vector2 Place, Vector2 Tangent, float Distance, uint Contour) {
    public Vector2 Normal => new(Tangent.Y, -Tangent.X);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class VectorStrokes {
    extension(VectorPath path) {
        [Description("Stop and resume at a clearance in pixels from a signed distance image, negative inside and stored in red")]
        public unsafe Fin<Seq<VectorPath>> Clearing(ReadOnlyMemory<Vector4> distances, uint width, float gap, Matrix3x2 frame) {
            using PinnedMemory pins = new();
            vector_paths source = Outlines([path], pins);
            vector_clearance clearance = new() { pixels = pins.Of<Vector4>(distances.ToArray()), count = (nuint)distances.Length, width = width, frame = frame, gap = gap };
            return Made((storage, size, refusal) => {
                vector_paths held = source;
                return NativeMethods.vector_paths_clear(&held, clearance, storage, size, refusal);
            });
        }

        [Description("Intermediates along matching contours, with a power above one crowding the first path. Starts are fractions of the contour lengths")]
        public unsafe Fin<Seq<VectorPath>> Blended(VectorPath other, uint steps, float spacing, Vector2 starts = default, float exponent = 1f) {
            using PinnedMemory pins = new();
            vector_paths first = Outlines([path], pins);
            vector_paths last = Outlines([other], pins);
            vector_path_blend blend = new() { starts = starts, steps = steps, spacing = spacing, exponent = exponent };
            return Made((storage, size, refusal) => {
                (vector_paths from, vector_paths to) = (first, last);
                return NativeMethods.vector_paths_blend(&from, &to, blend, storage, size, refusal);
            });
        }

        public unsafe Seq<VectorMark> Placements(float spacing) {
            using PinnedMemory pins = new();
            vector_paths source = Outlines([path], pins);
            vector_pattern pattern = new() { spacing = spacing };
            vector_mark[] marks = new vector_mark[(int)NativeMethods.vector_marks(source, pattern, null)];
            fixed (vector_mark* first = marks) {
                int count = (int)NativeMethods.vector_marks(source, pattern, first);
                return toSeq(marks).Take(count).Map(static row => new VectorMark(row.place, row.tangent, row.distance, row.contour));
            }
        }
    }

    extension(VectorLoad tool) {
        [Description("Width under a load in newtons for a dip nib or millimeters of press for a round brush")]
        public UnitsNet.Length Width(float load) => UnitsNet.Length.FromMillimeters(NativeMethods.vector_load_width(tool.Parameters(), load));
    }

    extension(VectorStroke stroke) {
        [Description("Set the stations from pen readings, including each place a reading crosses a knot. Without samples the line runs from zero to one under full pressure")]
        public unsafe VectorStroke Following(Seq<VectorSample> samples, params Seq<VectorControl> controls) {
            using PinnedMemory pins = new();
            vector_pen_sample* hand = pins.Of<vector_pen_sample>(samples.Map(static sample => sample.Parameters()).ToArray());
            field_control* changes = pins.Of<field_control>(controls.Map(control => control.Parameters(pins)).ToArray());
            vector_tip tip = stroke.Tip.Parameters(static length => (float)length.Millimeters);
            vector_station[] stations = new vector_station[(int)NativeMethods.vector_controls(tip, hand, (nuint)samples.Count, changes, (nuint)controls.Count, null)];
            fixed (vector_station* first = stations) {
                int count = (int)NativeMethods.vector_controls(tip, hand, (nuint)samples.Count, changes, (nuint)controls.Count, first);
                return stroke with {
                    Stations = toSeq(stations).Take(count).Map(static row => new VectorStation(Fraction.Clamped(row.position), row.left, row.right) { Tip = Some(Tip(row.tip)) }),
                };
            }
        }
    }

    extension(VectorTip tip) {
        internal vector_tip Parameters(Func<UnitsNet.Length, float> length) => new() {
            offset = length(tip.Offset), nib = new vector_nib { flattening = tip.Flattening, angle = (float)tip.Angle.Radians },
            taper = new Vector2(length(tip.StartTaper), length(tip.EndTaper)), bristles = new Vector2(length(tip.Bristles.Width), length(tip.Bristles.Reach)),
        };
    }

    private unsafe delegate nuint Write(void* storage, nuint size, scheduling_refusal* refusal);

    private static unsafe Fin<Seq<VectorPath>> Made(Write write) {
        scheduling_refusal refusal = default;
        nuint size = write(null, 0, &refusal);
        void* storage = NativeMemory.AlignedAlloc(size, alignment: 16);
        try {
            return size is not 0 && write(storage, size, &refusal) is not 0 ? Read(*(vector_paths*)storage) : PlannedOperation.Refused(refusal);
        } finally {
            NativeMemory.AlignedFree(storage);
        }

        static Seq<VectorPath> Read(vector_paths result)
            => Joined(new ReadOnlySpan<vector_path>(result.paths, (int)result.path_count).ToArray(), new ReadOnlySpan<VectorVerb>(result.verbs, (int)result.verb_count).ToArray(),
                new ReadOnlySpan<Vector2>(result.points, (int)result.point_count).ToArray());
    }

    private static unsafe vector_paths Outlines(Seq<VectorPath> figures, PinnedMemory pins) {
        (vector_path[] paths, VectorVerb[] verbs, Vector2[] points, float[] weights) = VectorDrawing.Outlines(figures);
        return new vector_paths {
            paths = pins.Of<vector_path>(paths), path_count = (nuint)paths.Length, verbs = pins.Of<VectorVerb>(verbs), verb_count = (nuint)verbs.Length,
            points = pins.Of<Vector2>(points), point_count = (nuint)points.Length, weights = pins.Of<float>(weights), weight_count = (nuint)weights.Length,
        };
    }

    internal static Seq<VectorPath> Joined(ReadOnlyMemory<vector_path> paths, ReadOnlyMemory<VectorVerb> verbs, ReadOnlyMemory<Vector2> points) {
        int[] firsts = [.. toSeq(paths.ToArray()).Scan(0, static (sum, path) => sum + (int)path.verb_count)];
        int[] places = [.. toSeq(verbs.ToArray()).Scan(0, static (sum, verb) => sum + verb switch { VectorVerb.Close => 0, VectorVerb.Cubic => 3, VectorVerb.Quadratic or VectorVerb.Conic => 2, VectorVerb.Move or VectorVerb.Line => 1 })];
        int[] moves = [.. Enumerable.Range(0, verbs.Length).Where(step => verbs.Span[step] is VectorVerb.Move), verbs.Length];
        return toSeq(firsts.Zip(firsts.Skip(1))).Map(row => {
            int start = Array.BinarySearch(moves, row.First);
            int end = Array.BinarySearch(moves, row.Second);
            return new VectorPath(toSeq(Enumerable.Range(start, end - start)).Map(index => new VectorSubpath(At(places[moves[index]]),
                toSeq(Enumerable.Range(moves[index] + 1, moves[index + 1] - moves[index] - 1)).Choose(Segment).Strict(), Closed: verbs.Span[moves[index + 1] - 1] is VectorVerb.Close)).Strict());
        }).Strict();

        Complex At(int place) => new(points.Span[place].X, points.Span[place].Y);

        Option<VectorSegment> Segment(int step)
            => verbs.Span[step] switch {
                VectorVerb.Line => new VectorSegment.Line(At(places[step])),
                VectorVerb.Quadratic => new VectorSegment.Quadratic(At(places[step]), At(places[step] + 1)),
                VectorVerb.Cubic => new VectorSegment.Cubic(At(places[step]), At(places[step] + 1), At(places[step] + 2)),
                VectorVerb.Move or VectorVerb.Conic or VectorVerb.Close => None,
            };
    }

    private static VectorTip Tip(vector_tip tip) => new() {
        Offset = UnitsNet.Length.FromMillimeters(tip.offset), Flattening = Fraction.Clamped(tip.nib.flattening), Angle = Angle.FromRadians(tip.nib.angle),
        StartTaper = UnitsNet.Length.FromMillimeters(tip.taper.X), EndTaper = UnitsNet.Length.FromMillimeters(tip.taper.Y),
        Bristles = (UnitsNet.Length.FromMillimeters(tip.bristles.X), UnitsNet.Length.FromMillimeters(tip.bristles.Y)),
    };
}

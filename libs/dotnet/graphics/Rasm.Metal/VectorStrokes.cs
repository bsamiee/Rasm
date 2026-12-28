using System.ComponentModel;
using System.Numerics;
using System.Runtime.InteropServices;
using Rasm.ClangSharp;
using Rasm.Editing.Values;
using Rasm.Geometry.Curves;
using Rasm.Imaging;
using Rasm.Imaging.Color;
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

[Description("Field readings by fraction of contour length. Scatter is to the right, turn is clockwise")]
public readonly record struct VectorPatternStation(Fraction Position) {
    public float Size { get; init; } = 1f;
    public float Spacing { get; init; } = 1f;
    public float Scatter { get; init; }
    public Angle Turn { get; init; }
    public bool Branch { get; init; }

    internal vector_pattern_station Parameters() => new() {
        position = Position, size = Size, spacing = Spacing, scatter = Scatter, turn = (float)Turn.Radians, branch = Branch ? 1u : 0u,
    };
}

[Description("A row of artwork in units of the strand width, x along it and y to the right. Alternatives differ in length over width")]
public sealed record VectorPattern(float Width, float Spacing) {
    public VectorMarkSite Site { get; init; }
    public VectorMarkForm Form { get; init; }
    public VectorMarkFit Fit { get; init; }
    public VectorMarkOrigin Origin { get; init; }
    public VectorMarkCrossing Crossing { get; init; }
    public VectorJoin Join { get; init; }
    public float Scatter { get; init; }
    public Angle Turn { get; init; }
    public Angle AngleStep { get; init; }
    public Vector2 Stretch { get; init; }
    public Vector2 Up { get; init; }
    public float Flatness { get; init; }
    public bool Restart { get; init; }
    public bool Alternate { get; init; }
    public bool Mirror { get; init; }
    public bool Whole { get; init; }
    public bool Separate { get; init; }
    public Seq<VectorPatternStation> Stations { get; init; }

    internal vector_pattern Parameters() => new() {
        width = Width, spacing = Spacing, site = Site, form = Form, fit = Fit, origin = Origin, crossing = Crossing, join = Join,
        scatter = Scatter, turn = (float)Turn.Radians, angle = (float)AngleStep.Radians, stretch = Stretch, up = Up, flatness = Flatness,
        restart = Restart ? (ushort)1 : (ushort)0, alternate = Alternate ? 1u : 0u, mirror = Mirror ? 1u : 0u, whole = Whole ? 1u : 0u, separate = Separate ? 1u : 0u,
    };

    internal vector_pattern_station[] Readings() => [.. Stations.Map(static station => station.Parameters())];

    public Fin<VectorDrawing> Drawn(VectorPath path, Seq<VectorPath> figures, params Seq<VectorInk> inks) {
        BlendingMode blend = Crossing switch {
            VectorMarkCrossing.Higher => Separate ? BlendingMode.Lighten : BlendingMode.Normal,
            VectorMarkCrossing.Sum => BlendingMode.Add,
            VectorMarkCrossing.Top => BlendingMode.Normal,
        };
        return path.Marked(figures, this).Map<VectorDrawing>(paths => new VectorDrawing.Group(
            paths.Map<VectorDrawing>(mark => new VectorDrawing.Shape(mark, inks) { Blend = blend })) { Isolated = true });
    }
}

[Description("Stems grown in an even-odd boundary or along a guide, with leaf drawings repeated by rank")]
public sealed record VectorScrollPlan(VectorScroll Design) {
    public Seq<VectorPath> Region { get; init; }
    public Seq<VectorPath> Guide { get; init; }
    [Description("Each drawing is based at the origin in a unit disk centered at (1, 0)")]
    public Seq<Seq<VectorPath>> Leaves { get; init; }
    [Description("Pressure by fraction of stem length, interpolated smoothly between knots")]
    public Seq<Knot<float>> Widths { get; init; }
    public UnitsNet.Length Unit { get; init; } = UnitsNet.Length.FromMillimeters(1d);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class VectorStrokes {
    extension(VectorScrollPlan plan) {
        public unsafe Fin<VectorDrawing> Drawn(VectorPaint paint) => plan.Grown<VectorDrawing>(paths => {
            int[] offsets = [.. toSeq(new ReadOnlySpan<vector_path>(paths.paths, (int)paths.path_count).ToArray())
                .Scan(0, static (start, path) => start + (int)path.sample_count)];
            VectorStroke stroke = new(paint, plan.Unit * (double)plan.Design.Width) { Unit = VectorUnit.User };
            return new VectorDrawing.Group(Read(paths).Map((path, index) => {
                ReadOnlySpan<vector_pen_sample> samples = new(paths.samples + offsets[index], offsets[index + 1] - offsets[index]);
                float length = samples.IsEmpty ? 0f : samples[^1].distance;
                Seq<VectorStation> stations = toSeq(samples.ToArray()).Map(sample => new VectorStation(
                    Fraction.Clamped(length > 0f ? sample.distance / length : 0f), sample.pressure, sample.pressure)).Strict();
                return (VectorDrawing)new VectorDrawing.Shape(path, stroke with { Stations = stations });
            }).Strict()) { Unit = plan.Unit };
        });

        public unsafe Fin<Seq<field_waypoint>> Waypoints() => plan.Grown(paths => {
            field_waypoint[] rows = new field_waypoint[(int)paths.sample_count];
            fixed (field_waypoint* first = rows) {
                if (first is not null)
                    NativeMethods.vector_scroll_waypoints(&paths, (float)plan.Unit.Meters, first);
            }

            return toSeq(rows);
        });

        private unsafe Fin<T> Grown<T>(Func<vector_paths, T> read) where T : notnull {
            using PinnedMemory pins = new();
            vector_paths boundary = Outlines(plan.Region, pins);
            vector_paths stem = Outlines(plan.Guide, pins);
            vector_paths* leaves = pins.Of<vector_paths>(plan.Leaves.Map(leaf => Outlines(leaf, pins)).ToArray());
            field_knot* widths = pins.Of<field_knot>(plan.Widths.Map(static knot => new field_knot { at = (float)knot.At, value = new Vector4(knot.Value) }).ToArray());
            return Made((storage, size, refusal) => {
                vector_scroll scroll = plan.Design.Parameters();
                (vector_paths region, vector_paths guide) = (boundary, stem);
                return NativeMethods.vector_paths_scroll(&scroll, &region, &guide, leaves, (nuint)plan.Leaves.Count, widths, (nuint)plan.Widths.Count, storage, size, refusal);
            }, read);
        }
    }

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

        public unsafe Fin<Seq<VectorPath>> Marked(Seq<VectorPath> figures, VectorPattern pattern) {
            using PinnedMemory pins = new();
            vector_paths source = Outlines([path], pins);
            vector_paths art = Outlines(figures, pins);
            vector_pattern_station* stations = pins.Of<vector_pattern_station>(pattern.Readings());
            return Made((storage, size, refusal) => {
                (vector_paths held, vector_paths artwork) = (source, art);
                vector_pattern row = pattern.Parameters();
                return NativeMethods.vector_paths_pattern(&held, &artwork, &row, stations, (nuint)pattern.Stations.Count, storage, size, refusal);
            });
        }

        public Seq<VectorMark> Placements(float spacing) => path.Placements(new VectorPattern(1f, spacing));

        public unsafe Seq<VectorMark> Placements(VectorPattern brush) {
            using PinnedMemory pins = new();
            vector_paths source = Outlines([path], pins);
            vector_pattern pattern = brush.Parameters();
            vector_pattern_station* stations = pins.Of<vector_pattern_station>(brush.Readings());
            vector_mark[] marks = new vector_mark[(int)NativeMethods.vector_marks(source, pattern, stations, (nuint)brush.Stations.Count, marks: null)];
            fixed (vector_mark* first = marks) {
                int count = (int)NativeMethods.vector_marks(source, pattern, stations, (nuint)brush.Stations.Count, first);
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
            vector_station[] stations = new vector_station[(int)NativeMethods.vector_controls(tip, hand, (nuint)samples.Count, changes, (nuint)controls.Count, stations: null)];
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

    private delegate nuint Write(void* storage, nuint size, scheduling_refusal* refusal);

    private static Fin<Seq<VectorPath>> Made(Write write) => Made(write, Read);

    private static unsafe Fin<T> Made<T>(Write write, Func<vector_paths, T> read) where T : notnull {
        scheduling_refusal refusal = default;
        nuint size = write(storage: null, 0, &refusal);
        void* storage = NativeMemory.AlignedAlloc(size, alignment: 16);
        try {
            return size is not 0 && write(storage, size, &refusal) is not 0 ? read(*(vector_paths*)storage) : refusal.Refused(nameof(vector_paths));
        } finally {
            NativeMemory.AlignedFree(storage);
        }
    }

    private static unsafe Seq<VectorPath> Read(vector_paths result)
        => Joined(new ReadOnlySpan<vector_path>(result.paths, (int)result.path_count).ToArray(), new ReadOnlySpan<VectorVerb>(result.verbs, (int)result.verb_count).ToArray(),
            new ReadOnlySpan<Vector2>(result.points, (int)result.point_count).ToArray(), new ReadOnlySpan<float>(result.weights, (int)result.weight_count).ToArray());

    private static unsafe vector_paths Outlines(Seq<VectorPath> figures, PinnedMemory pins) {
        (vector_path[] paths, VectorVerb[] verbs, Vector2[] points, float[] weights) = VectorDrawing.Outlines(figures);
        return new vector_paths {
            paths = pins.Of<vector_path>(paths), path_count = (nuint)paths.Length, verbs = pins.Of<VectorVerb>(verbs), verb_count = (nuint)verbs.Length,
            points = pins.Of<Vector2>(points), point_count = (nuint)points.Length, weights = pins.Of<float>(weights), weight_count = (nuint)weights.Length,
        };
    }

    internal static Seq<VectorPath> Joined(ReadOnlyMemory<vector_path> paths, ReadOnlyMemory<VectorVerb> verbs, ReadOnlyMemory<Vector2> points, ReadOnlyMemory<float> weights = default) {
        int[] firsts = [.. toSeq(paths.ToArray()).Scan(0, static (sum, path) => sum + (int)path.verb_count)];
        (int Point, int Weight)[] places = [.. toSeq(verbs.ToArray()).Scan((Point: 0, Weight: 0), static (at, verb) => verb switch {
            VectorVerb.Move or VectorVerb.Line => (at.Point + 1, at.Weight),
            VectorVerb.Quadratic => (at.Point + 2, at.Weight),
            VectorVerb.Conic => (at.Point + 2, at.Weight + 1),
            VectorVerb.Cubic => (at.Point + 3, at.Weight),
            VectorVerb.Close => at,
        })];
        int[] moves = [.. Enumerable.Range(0, verbs.Length).Where(step => verbs.Span[step] is VectorVerb.Move), verbs.Length];
        return toSeq(firsts.Zip(firsts.Skip(1))).Map(row => {
            int start = System.Array.BinarySearch(moves, row.First);
            int end = System.Array.BinarySearch(moves, row.Second);
            return new VectorPath(toSeq(Enumerable.Range(start, end - start)).Map(index => new VectorSubpath(At(places[moves[index]].Point),
                toSeq(Enumerable.Range(moves[index] + 1, moves[index + 1] - moves[index] - 1)).Choose(Segment).Strict(), Closed: verbs.Span[moves[index + 1] - 1] is VectorVerb.Close)).Strict());
        }).Strict();

        Complex At(int place) => new(points.Span[place].X, points.Span[place].Y);

        Option<VectorSegment> Segment(int step) {
            (int point, int weight) = places[step];
            return verbs.Span[step] switch {
                VectorVerb.Line => new VectorSegment.Line(At(point)),
                VectorVerb.Quadratic or VectorVerb.Conic => new VectorSegment.Quadratic(At(point), At(point + 1)) { Weight = verbs.Span[step] is VectorVerb.Conic ? weights.Span[weight] : 1d },
                VectorVerb.Cubic => new VectorSegment.Cubic(At(point), At(point + 1), At(point + 2)),
                VectorVerb.Move or VectorVerb.Close => None,
            };
        }
    }

    private static VectorTip Tip(vector_tip tip) => new() {
        Offset = UnitsNet.Length.FromMillimeters(tip.offset), Flattening = Fraction.Clamped(tip.nib.flattening), Angle = Angle.FromRadians(tip.nib.angle),
        StartTaper = UnitsNet.Length.FromMillimeters(tip.taper.X), EndTaper = UnitsNet.Length.FromMillimeters(tip.taper.Y),
        Bristles = (UnitsNet.Length.FromMillimeters(tip.bristles.X), UnitsNet.Length.FromMillimeters(tip.bristles.Y)),
    };
}

using System.IO.Hashing;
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
using Rasm.Storage.Digests;
using Rasm.Traversals;
using SuperLinq;
using UnitsNet;

namespace Rasm.Metal;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly record struct VectorSample(Vector2 Place, float Distance) {
    public Fraction Pressure { get; init; } = Fraction.MaxValue;
    public Angle Altitude { get; init; } = Angle.FromDegrees(90);
    public Angle Azimuth { get; init; }
    public Angle Roll { get; init; }
    public NodaTime.Duration Time { get; init; }
    public Vector4 Values { get; init; }

    internal vector_pen_sample Parameters() => new() {
        place = Place, distance = Distance, pressure = Pressure, altitude = (float)Altitude.Radians, azimuth = (float)Azimuth.Radians,
        roll = (float)Roll.Radians, time = (float)Time.TotalSeconds, values = Values,
    };
}

public sealed record VectorControl(VectorDriver Driver, VectorTarget Target) {
    public Response<float> Response { get; init; } = new();
    public FieldLane Lane { get; init; }
    public uint Draw { get; init; }
    public bool BothSides { get; init; }

    public static VectorControl Width(VectorDriver driver) => new(driver, VectorTarget.Left) { BothSides = true };

    internal field_control Parameters(PinnedMemory pins) {
        int lanes = Target is VectorTarget.Left && BothSides ? 2 : 1;
        FieldPart.Following following = new((int)Target, ((Field)0f).Through(Response), lanes, Reach: FieldReach.Strand);
        return pins.Control(following, _ => (uint)Driver) with { row = Draw, lane = Lane };
    }
}

public readonly record struct VectorMark(Vector2 Place, Vector2 Tangent, float Distance, uint Contour) {
    public Vector2 Normal => new(Tangent.Y, -Tangent.X);
}

public readonly record struct VectorPatternStation(Fraction Position) {
    public float Size { get; init; } = 1f;
    public float Spacing { get; init; } = 1f;
    public float Scatter { get; init; }
    public Angle Turn { get; init; }
    public bool Branch { get; init; }

    internal vector_pattern_station Parameters() => new() {
        position = Position, size = Size, spacing = Spacing, scatter = Scatter, turn = (float)Turn.Radians, branch = Branch.Flag,
    };
}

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

    public Fin<VectorDrawing> Drawn(VectorPath path, Seq<VectorPath> figures, params Seq<VectorInk> inks) {
        BlendingMode blend = Crossing switch {
            VectorMarkCrossing.Higher => Separate ? BlendingMode.Lighten : BlendingMode.Normal,
            VectorMarkCrossing.Sum => BlendingMode.Add,
            VectorMarkCrossing.Top => BlendingMode.Normal,
        };
        return path.Marked(figures, this).Map<VectorDrawing>(paths => new VectorDrawing.Group(
            paths.Map<VectorDrawing>(mark => new VectorDrawing.Shape(mark, inks) { Blend = blend })) { Isolated = true });
    }

    internal vector_pattern Parameters() => new() {
        width = Width, spacing = Spacing, site = Site, form = Form, fit = Fit, origin = Origin, crossing = Crossing, join = Join,
        scatter = Scatter, turn = (float)Turn.Radians, angle = (float)AngleStep.Radians, stretch = Stretch, up = Up, flatness = Flatness,
        restart = (ushort)Restart.Flag, alternate = Alternate.Flag, mirror = Mirror.Flag, whole = Whole.Flag, separate = Separate.Flag,
    };

    internal vector_pattern_station[] Readings() => [.. Stations.Map(static station => station.Parameters())];
}

public sealed record VectorScrollPlan(VectorScroll Design) {
    public Seq<VectorPath> Region { get; init; }
    public Seq<VectorPath> Guide { get; init; }
    public Seq<Seq<VectorPath>> Leaves { get; init; }
    public Seq<Knot<float>> Widths { get; init; }
    public UnitsNet.Length Unit { get; init; } = UnitsNet.Length.FromMillimeters(1d);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class VectorStrokes {

    // --- [SCROLLS]

    extension(VectorScrollPlan plan) {
        public unsafe Fin<VectorDrawing> Drawn(VectorPaint paint) => plan.Grown<VectorDrawing>(paths => {
            Seq<int> offsets = Seq(new ReadOnlySpan<vector_path>(paths.paths, (int)paths.path_count)).Scan(0, static (start, path) => start + (int)path.sample_count).Strict();
            VectorStroke stroke = new(paint, plan.Unit * (double)plan.Design.Width) { Unit = VectorUnit.User };
            return new VectorDrawing.Group(Read(paths).Map((path, index) => {
                ReadOnlySpan<vector_pen_sample> samples = new(paths.samples + offsets[index], offsets[index + 1] - offsets[index]);
                float length = samples.IsEmpty ? 0f : samples[^1].distance;
                Seq<VectorStation> stations = Seq(samples).Map(sample => new VectorStation(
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
            return SchedulingOutcome.Written(nameof(vector_paths), (storage, size, refusal) => {
                vector_scroll scroll = plan.Design.Parameters();
                (vector_paths region, vector_paths guide) = (boundary, stem);
                return NativeMethods.vector_paths_scroll(&scroll, &region, &guide, leaves, (nuint)plan.Leaves.Count, widths, (nuint)plan.Widths.Count, storage, size, refusal);
            }, read);
        }
    }

    // --- [PATHS]

    extension(VectorPath path) {
        public unsafe Fin<Seq<VectorPath>> Clearing(ReadOnlyMemory<Vector4> distances, uint width, float gap, Matrix3x2 frame) {
            using PinnedMemory pins = new();
            vector_paths source = Outlines([path], pins);
            fixed (Vector4* pixels = distances.Span) {
                vector_clearance clearance = new() { pixels = pixels, count = (nuint)distances.Length, width = width, frame = frame, gap = gap };
                return Made((storage, size, refusal) => {
                    vector_paths held = source;
                    return NativeMethods.vector_paths_clear(&held, clearance, storage, size, refusal);
                });
            }
        }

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
            return Listed<vector_mark>(marks => NativeMethods.vector_marks(source, pattern, stations, (nuint)brush.Stations.Count, marks))
                .Map(static row => new VectorMark(row.place, row.tangent, row.distance, row.contour));
        }
    }

    // --- [TOOLS]

    extension(VectorLoad tool) {
        public UnitsNet.Length Width(float load) => UnitsNet.Length.FromMillimeters(NativeMethods.vector_load_width(tool.Parameters(), load));
    }

    extension(VectorStroke stroke) {
        public unsafe VectorStroke Following(Seq<VectorSample> samples, params Seq<VectorControl> controls) {
            using PinnedMemory pins = new();
            vector_pen_sample* hand = pins.Of<vector_pen_sample>(samples.Map(static sample => sample.Parameters()).ToArray());
            field_control* changes = pins.Of<field_control>(controls.Map(control => control.Parameters(pins)).ToArray());
            vector_tip tip = stroke.Tip.Parameters(static length => (float)length.Millimeters);
            return stroke with {
                Stations = Listed<vector_station>(stations => NativeMethods.vector_controls(tip, hand, (nuint)samples.Count, changes, (nuint)controls.Count, stations))
                    .Map(static row => new VectorStation(Fraction.Clamped(row.position), row.left, row.right) { Tip = Some(Tip(row.tip)) }),
            };
        }
    }

    extension(VectorTip tip) {
        internal vector_tip Parameters(Func<UnitsNet.Length, float> length) => new() {
            offset = length(tip.Offset), nib = new vector_nib { flattening = tip.Flattening, angle = (float)tip.Angle.Radians },
            taper = new Vector2(length(tip.StartTaper), length(tip.EndTaper)), bristles = new Vector2(length(tip.Bristles.Width), length(tip.Bristles.Reach)),
        };
    }

    private static VectorTip Tip(vector_tip tip) => new() {
        Offset = UnitsNet.Length.FromMillimeters(tip.offset), Flattening = Fraction.Clamped(tip.nib.flattening), Angle = Angle.FromRadians(tip.nib.angle),
        StartTaper = UnitsNet.Length.FromMillimeters(tip.taper.X), EndTaper = UnitsNet.Length.FromMillimeters(tip.taper.Y),
        Bristles = (UnitsNet.Length.FromMillimeters(tip.bristles.X), UnitsNet.Length.FromMillimeters(tip.bristles.Y)),
    };

    // --- [OUTLINES]

    private delegate nuint ListRows<T>(T* rows) where T : unmanaged;

    private static unsafe Seq<T> Listed<T>(ListRows<T> write) where T : unmanaged {
        T[] rows = new T[(int)write(rows: null)];
        fixed (T* first = rows)
            return first is null ? [] : Seq(rows.AsSpan(0, (int)write(first)));
    }

    private static Fin<Seq<VectorPath>> Made(SchedulingOutcome.Write write) => SchedulingOutcome.Written<vector_paths, Seq<VectorPath>>(nameof(vector_paths), write, Read);

    private static unsafe Seq<VectorPath> Read(vector_paths result)
        => Joined(new ReadOnlySpan<vector_path>(result.paths, (int)result.path_count).ToArray(), new ReadOnlySpan<VectorVerb>(result.verbs, (int)result.verb_count).ToArray(),
            new ReadOnlySpan<Vector2>(result.points, (int)result.point_count).ToArray(), new ReadOnlySpan<float>(result.weights, (int)result.weight_count).ToArray());

    private static vector_paths Outlines(Seq<VectorPath> figures, PinnedMemory pins) => VectorDrawing.Outlines(figures).Pinned(pins);

    internal static unsafe vector_paths Pinned(this (vector_path[] Paths, VectorVerb[] Verbs, Vector2[] Points, float[] Weights) outlines, PinnedMemory? pins, XxHash128? digest = null)
        => new() {
            paths = outlines.Paths.Pinned(pins, digest), path_count = (nuint)outlines.Paths.Length, verbs = outlines.Verbs.Pinned(pins, digest), verb_count = (nuint)outlines.Verbs.Length,
            points = outlines.Points.Pinned(pins, digest), point_count = (nuint)outlines.Points.Length, weights = outlines.Weights.Pinned(pins, digest), weight_count = (nuint)outlines.Weights.Length,
        };

    internal static unsafe T* Pinned<T>(this T[] rows, PinnedMemory? pins, XxHash128? digest) where T : unmanaged {
        _ = digest?.Bytes(MemoryMarshal.AsBytes(rows.AsSpan()));
        return pins is null ? null : pins.Of<T>(rows);
    }

    internal static Seq<VectorPath> Joined(ReadOnlyMemory<vector_path> paths, ReadOnlyMemory<VectorVerb> verbs, ReadOnlyMemory<Vector2> points, ReadOnlyMemory<float> weights = default) {
        Seq<(int Point, int Weight)> places = toSeq(MemoryMarshal.ToEnumerable(verbs)).Scan((Point: 0, Weight: 0), static (at, verb) => verb switch {
            VectorVerb.Move or VectorVerb.Line => (at.Point + 1, at.Weight),
            VectorVerb.Quadratic => (at.Point + 2, at.Weight),
            VectorVerb.Conic => (at.Point + 2, at.Weight + 1),
            VectorVerb.Cubic => (at.Point + 3, at.Weight),
            VectorVerb.Close => at,
        }).Strict();
        return toSeq(MemoryMarshal.ToEnumerable(paths)).Offsets(0, static (first, path) => first + (int)path.verb_count, (path, first) =>
            new VectorPath(toSeq(Enumerable.Range(first, (int)path.verb_count).Where(step => verbs.Span[step] is VectorVerb.Move)
                .Lead(1, first + (int)path.verb_count, (start, end) => new VectorSubpath(At(places[start].Point),
                    toSeq(Enumerable.Range(start + 1, end - start - 1)).Choose(Segment).Strict(), Closed: verbs.Span[end - 1] is VectorVerb.Close))).Strict())).Strict();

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
}

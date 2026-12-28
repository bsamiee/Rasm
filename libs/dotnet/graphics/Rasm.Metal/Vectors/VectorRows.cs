using System.Collections.Generic;
using System.ComponentModel;
using System.IO.Hashing;
using System.Numerics;
using System.Runtime.InteropServices;
using MathNet.Numerics;
using Metal;
using Rasm.ClangSharp;
using Rasm.Editing.Values;
using Rasm.Geometry.Curves;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Metal.Commands;
using Rasm.Metal.Pipelines;
using Rasm.Storage.Digests;
using Wacton.Unicolour;
using Wacton.Unicolour.Datasets;

namespace Rasm.Metal.Vectors;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class VectorRows {
    private readonly record struct Space(UnitsNet.Length Unit, double Scale) {
        internal Space Within(Matrix3x2 placement, UnitsNet.Length unit) => new(unit, Scale * double.Sqrt(double.Abs(placement.GetDeterminant())));
    }

    private const int LevelSteps = 1 << 8;

    private static readonly vector_node s_plain = new() { transform = Matrix3x2.Identity, opacity = 1f };
    private static readonly vector_group s_open = new() { clip = NativeMethods.vector_none, mask_backdrop = Vector4.UnitW };

    private static readonly VectorPaint s_solid = Css.Black;

    private readonly VectorView _view;
    private readonly ColorEncoding _page;
    private readonly Func<Vector4, Vector4> _encode;
    private readonly Dictionary<VectorPath, uint> _outlined = [with(ReferenceEqualityComparer.Instance)];
    private readonly Dictionary<uint, Picture> _images = [];

    private readonly List<vector_path> _paths = [];
    private readonly List<vector_verb> _verbs = [];
    private readonly List<Vector2> _points = [];
    private readonly List<float> _weights = [];
    private readonly List<vector_node> _nodes = [];
    private readonly List<vector_shape> _shapes = [];
    private readonly List<vector_group> _groups = [];
    private readonly List<vector_instances> _instances = [];
    private readonly List<vector_placement> _placements = [];
    private readonly List<vector_stroke> _strokes = [];
    private readonly List<float> _dashes = [];
    private readonly List<vector_width> _widths = [];
    private readonly List<vector_paint> _paints = [];
    private readonly List<vector_stop> _stops = [];
    private readonly List<vector_mesh_point> _meshPoints = [];
    private readonly List<float> _levels = [];
    private uint _numbered;

    internal DrawnVectors Source { get; }

    [Description("Pictures the paints read, each with the one in the colors of the page")]
    internal Seq<(Picture Paint, Picture Stored)> Paints
        => toSeq(_images.Values.Distinct<Picture>(ReferenceEqualityComparer.Instance))
            .Map(paint => (paint, paint.Converted(paint.Content.Encoding.IfNone(Source.Working), _page))).Strict();

    private VectorRows(DrawnVectors source)
        => (Source, _view, _page, _encode) = (source, source.View, source.Page, ColorEncoding.Linear(source.Page.Gamut).Transform(source.Page));

    internal static Fin<VectorRows> Of(DrawnVectors source) {
        VectorRows rows = new(source);
        return rows.Drawn(source.Drawing, new Space(VectorDrawing.UserUnit, 1d)).Map(_ => rows);
    }

    // --- [RECORDS]

    internal unsafe (vector_drawing Drawing, vector_view View, UInt128 Digest) Stated(PinnedMemory pins, Seq<(Picture Paint, IMTLTexture Texture)> textures) {
        Matrix4x4 placement = _view.Placement(VectorDrawing.UserUnit);
        vector_view view = new() {
            transform = new metal_packed_float3x3 {
                c0 = new Vector3(placement.M11, placement.M12, placement.M14), c1 = new Vector3(placement.M21, placement.M22, placement.M24),
                c2 = new Vector3(placement.M41, placement.M42, placement.M44),
            },
            flatness = _view.Flatness, spread = Source.Reading is VectorReading.Distance or VectorReading.MultichannelDistance ? _view.Reach : 0f, dither = _view.Dither,
        };
        (view.extent[0], view.extent[1]) = ((uint)_view.Extent.Width, (uint)_view.Extent.Height);
        shading_color_encoding encoding = _page.Stored;
        XxHash128 digest = new XxHash128().Bytes(MemoryMarshal.AsBytes(new ReadOnlySpan<vector_view>(in view))).Integer((uint)encoding.primaries).Integer((uint)encoding.transfer);
        vector_drawing drawing = new() {
            paths = new vector_paths {
                paths = Held(_paths), path_count = (nuint)_paths.Count, verbs = Held(_verbs), verb_count = (nuint)_verbs.Count,
                points = Held(_points), point_count = (nuint)_points.Count, weights = Held(_weights), weight_count = (nuint)_weights.Count,
            },
            nodes = Held(_nodes), node_count = (nuint)_nodes.Count, shapes = Held(_shapes), shape_count = (nuint)_shapes.Count,
            groups = Held(_groups), group_count = (nuint)_groups.Count, instances = Held(_instances), instances_count = (nuint)_instances.Count,
            placements = Held(_placements), placement_count = (nuint)_placements.Count, strokes = Held(_strokes), stroke_count = (nuint)_strokes.Count,
            dashes = Held(_dashes), dash_count = (nuint)_dashes.Count, widths = Held(_widths), width_count = (nuint)_widths.Count,
            paints = Held(_paints.Select((paint, row) => paint with { image = new metal_table_texture { handle = Handle((uint)row) } })), paint_count = (nuint)_paints.Count,
            stops = Held(_stops), stop_count = (nuint)_stops.Count, mesh_points = Held(_meshPoints), mesh_point_count = (nuint)_meshPoints.Count,
            levels = Held(_levels), level_count = (nuint)_levels.Count, images = (void**)Held(textures.Map(static row => (nint)row.Texture.Handle)), image_count = (nuint)textures.Count,
            encoding = encoding,
        };
        return (drawing, view, digest.GetCurrentHashAsUInt128());

        ulong Handle(uint row)
            => _images.TryGetValue(row, out Picture? paint) ? textures.Find(held => ReferenceEquals(held.Paint, paint)).Map(static held => held.Texture.GpuResourceId.Impl).IfNone(0ul) : 0ul;

        T* Held<T>(IEnumerable<T> rows) where T : unmanaged {
            T[] held = [.. rows];
            ignore(digest.Bytes(MemoryMarshal.AsBytes(held.AsSpan())));
            return pins.Of<T>(held);
        }
    }

    private static uint Added<T>(List<T> rows, T row) {
        rows.Add(row);
        return (uint)rows.Count - 1u;
    }

    // --- [NODES]

    private static Fin<Unit> Each<T>(Seq<T> items, Func<T, Fin<Unit>> step) => items.FoldM(unit, (_, item) => step(item)).As();

    private Seq<(VectorInk Ink, uint Number)> Numbered(VectorDrawing.Shape shape) {
        uint place = ++_numbered;
        return shape.Inks.Map(ink => (Ink: ink with { Paint = s_solid }, Number: shape.Number.IfNone(ink is VectorInk.Fill ? place : 0u))).Strict();
    }

    private Fin<Unit> Drawn(VectorDrawing drawing, Space around, bool masks = false) {
        (Matrix3x2 placement, UnitsNet.Length one) = drawing.Placed(around.Unit);
        Space inside = around.Within(placement, one);
        vector_node node = new() { transform = placement, opacity = drawing.Opacity, blend_mode = drawing.Blend.Code() };
        bool plain = drawing.Opacity == Fraction.MaxValue && drawing.Blend == BlendingMode.Normal;
        Seq<(VectorInk Ink, uint Number)> inks = drawing switch {
            VectorDrawing.Shape counted when !masks && Source.Reading is VectorReading.Shape => Numbered(counted),
            VectorDrawing.Shape shape => shape.Inks.Map(static ink => (Ink: ink, Number: 0u)),
            VectorDrawing.Group => [],
        };
        return drawing switch {
            VectorDrawing.Shape shape when shape.Mask.IsNone && (plain || shape.Inks.Count is 1) => Each(inks, row => Inked(node with { id = row.Number }, shape.Path, row.Ink, inside)),
            VectorDrawing.Shape shape => Grouped(node, s_open with { isolated = 1 }, shape.Mask, inside, () => Each(inks, row => Inked(s_plain with { id = row.Number }, shape.Path, row.Ink, inside))),
            VectorDrawing.Group group => Grouped(node, s_open with { isolated = (ushort)group.Isolated.Flag }, group.Mask, inside, () => Each(group.Drawings, inner => Drawn(inner, inside, masks))),
        };
    }

    private Fin<Unit> Grouped(vector_node node, vector_group unmasked, Option<VectorMask> mask, Space inside, Func<Fin<Unit>> content) {
        int row = (int)Added(_groups, unmasked);
        return Enclosed(node with { kind = vector_node_kind.group, item = (uint)row }, first =>
            from masked in mask.Traverse(held => from keyed in Keyed(unmasked, held)
                                                 from drawn in Drawn(held.Drawing, inside, masks: true)
                                                 select keyed with { mask_count = (uint)(_nodes.Count - first) }).As()
            let settled = _groups[row] = masked.IfNone(unmasked)
            from drawn in content()
            select drawn);
    }

    private Fin<Unit> Enclosed(vector_node node, Func<int, Fin<Unit>> content) {
        int row = (int)Added(_nodes, node);
        return content(row + 1).Map(_ => {
            _nodes[row] = node with { count = (uint)(_nodes.Count - row - 1) };
            return unit;
        });
    }

    // --- [MASKS]

    private Fin<vector_group> Keyed(vector_group group, VectorMask mask) {
        Option<vector_mask_source> read = mask.Key switch {
            { Or.IsNone: true, Measure: imaging_measure.coverage } => vector_mask_source.opacity,
            { Or.IsNone: true, Measure: imaging_measure.light, Covering: true } => vector_mask_source.luminosity,
            _ => None,
        };
        uint first = (uint)_levels.Count;
        _levels.AddRange(mask.Key.Levels.ToSeq().Bind(levels => toSeq(Range(0, LevelSteps + 1)).Map(step => Share(mask.Key, levels, (float)step / LevelSteps))));
        return read.ToFin(Fault.Of(ImagingReason.Unsupported, mask.Key)).Map(source => group with {
            mask_source = source,
            mask_inverted = (ushort)mask.Inverted.Flag,
            first_level = first,
            level_count = (uint)_levels.Count - first,
        });
    }

    private static float Share(MaskKey key, LevelRange levels, float value) {
        float read = key.Stops ? float.Log2(float.Max(value, float.ScaleB(1f, -24))) : value;
        float within = Risen(read - levels.Low) * Risen(levels.High - read);
        return key.Outside ? 1f - within : within;

        float Risen(float inside) {
            float share = key.Softness > 0f ? float.Clamp((inside / key.Softness + 1f) / 2f, 0f, 1f) : inside >= 0f ? 1f : 0f;
            return share * share * share * (share * (share * 6f - 15f) + 10f);
        }
    }

    // --- [INKS]

    private Fin<Unit> Inked(vector_node node, VectorPath path, VectorInk ink, Space inside)
        => (ink, ink.Paint) switch {
            (VectorInk.Fill fill, VectorPaint.Repeated pattern) => Repeated(node, s_open with { clip = Outlined(path), clip_rule = Code(fill.Rule) }, None, pattern, inside),
            (VectorInk.Stroke stroke, VectorPaint.Repeated pattern) => Repeated(node, s_open with { clip = Outlined(Around(path, Reach(stroke, inside))) },
                new VectorMask(new VectorDrawing.Shape(path, stroke with { Paint = Css.White })), pattern, inside),
            (VectorInk.Fill fill, var paint) => Shaped(node, new vector_shape { stroke = NativeMethods.vector_none, fill_rule = Code(fill.Rule) }, path, paint),
            (VectorInk.Stroke stroke, var paint) => Shaped(node, new vector_shape { stroke = Stroked(stroke, inside) }, path, paint),
        };

    private Fin<Unit> Shaped(vector_node node, vector_shape shape, VectorPath path, VectorPaint paint)
        => Painted(paint).Map(row => ignore(Added(_nodes, node with { kind = vector_node_kind.shape, item = Added(_shapes, shape with { path = Outlined(path), paint = row }) })));

    private Fin<Unit> Repeated(vector_node node, vector_group group, Option<VectorMask> mask, VectorPaint.Repeated pattern, Space inside)
        => Grouped(node, group with { isolated = 1 }, mask, inside, () => {
            uint placed = Added(_placements, new vector_placement { transform = Matrix3x2.Identity, tint = Straight(pattern.Tint) });
            uint item = Added(_instances, new vector_instances {
                first_placement = placed, placement_count = 1, step = Matrix3x2.Identity, column = Point(pattern.Across), row = Point(pattern.Down),
            });
            return Enclosed(s_plain with { transform = pattern.Transform, kind = vector_node_kind.instances, item = item }, _ => Drawn(pattern.Cell, inside.Within(pattern.Transform, inside.Unit)));
        });

    private static VectorPath Around(VectorPath path, double reach)
        => path.Bounds.Map(box => {
            (Complex low, Complex high) = (new Complex(box.Min.X - reach, box.Min.Y - reach), new Complex(box.Max.X + reach, box.Max.Y + reach));
            return new VectorPath(new VectorSubpath(low, [
                new VectorSegment.Line(new Complex(high.Real, low.Imaginary)), new VectorSegment.Line(high), new VectorSegment.Line(new Complex(low.Real, high.Imaginary)),
            ], Closed: true));
        }).IfNone(static () => new VectorPath());

    private static vector_fill_rule Code(VectorFillRule rule)
        => rule switch {
            VectorFillRule.NonZero => vector_fill_rule.nonzero,
            VectorFillRule.EvenOdd => vector_fill_rule.evenodd,
            VectorFillRule.NonOverlapping => vector_fill_rule.nonoverlapping,
        };

    // --- [OUTLINES]

    private static Vector2 Point(Complex at) => new((float)at.Real, (float)at.Imaginary);

    private uint Outlined(VectorPath path) {
        return _outlined.TryGetValue(path, out uint held) ? held : _outlined[path] = Traced();

        uint Traced() {
            int first = _verbs.Count;
            ignore(path.Subpaths.Iter(subpath => {
                ignore(Followed(vector_verb.move, subpath.Start));
                ignore(subpath.Segments.Fold(subpath.Start, Passed));
                ignore(subpath.Closed ? Followed(vector_verb.close) : unit);
            }));
            return Added(_paths, new vector_path { verb_count = (uint)(_verbs.Count - first) });
        }
    }

    private Unit Followed(vector_verb verb, params ReadOnlySpan<Complex> points) {
        _verbs.Add(verb);
        foreach (Complex point in points)
            _points.Add(Point(point));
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

    // --- [STROKES]

    private float Pixels(UnitsNet.Length length) {
        Matrix4x4 shown = _view.Projection;
        return (float)(_view.Pixels(length, VectorMeasure.Sheet) * double.Sqrt(double.Abs((double)shown.M11 * shown.M22 - (double)shown.M12 * shown.M21)));
    }

    private double Reach(VectorInk.Stroke stroke, Space inside) {
        double corner = double.Max(stroke.Join is VectorJoin.Miter ? stroke.MiterLimit : 0d, double.Sqrt(2d));
        (UnitsNet.Length one, double scale) = stroke.Measure is VectorMeasure.Drawing ? (inside.Unit, 1d) : (VectorDrawing.UserUnit, _view.Scale * inside.Scale);
        return ((double.Abs((stroke.Offset / one).ToDouble()) + (stroke.Width / one).ToDouble() / 2d) * corner + (stroke.Bristles.Reach / one).ToDouble()) / scale;
    }

    private uint Stroked(VectorInk.Stroke stroke, Space inside) {
        Func<UnitsNet.Length, float> length = stroke.Measure is VectorMeasure.Drawing ? drawn => (float)(drawn / inside.Unit).ToDouble() : Pixels;
        (Seq<double> dashes, double phase) = Dashed(stroke.Dashes.Map(dash => (double)length(dash)).Strict(), length(stroke.DashPhase));
        (uint dash, uint width) = ((uint)_dashes.Count, (uint)_widths.Count);
        _dashes.AddRange(dashes.Map(static run => (float)double.Abs(run)));
        _widths.AddRange(stroke.Profile.Map(static at => new vector_width { position = at.At, left = at.Left, right = at.Right }));
        return Added(_strokes, new vector_stroke {
            width = length(stroke.Width), offset = length(stroke.Offset), miter_limit = float.Max(1f, stroke.MiterLimit),
            start = new vector_end { cap = Code(stroke.StartCap), taper = length(stroke.StartTaper) }, end = new vector_end { cap = Code(stroke.EndCap), taper = length(stroke.EndTaper) },
            bristle_width = length(stroke.Bristles.Width), bristle_length = length(stroke.Bristles.Reach), dash_phase = (float)phase,
            first_dash = dash, dash_count = (uint)dashes.Count, first_width = width, width_count = (uint)stroke.Profile.Count,
            join = stroke.Join switch { VectorJoin.Miter => vector_join.miter, VectorJoin.Round => vector_join.round, VectorJoin.Bevel => vector_join.bevel },
            space = stroke.Measure is VectorMeasure.Drawing ? vector_width_space.path : vector_width_space.pixels,
        });

        static vector_cap Code(VectorCap cap)
            => cap switch { VectorCap.Butt => vector_cap.butt, VectorCap.Square => vector_cap.square, VectorCap.Round => vector_cap.round, VectorCap.Brushed => vector_cap.brushed };
    }

    private static (Seq<double> Runs, double Phase) Dashed(Seq<double> lengths, double phase) {
        Seq<double> runs = lengths.Fold(Seq<double>(), static (held, next) => held.Last.Filter(last => (last < 0d) == (next < 0d))
            .Match(Some: last => held.Init.Add(last + next), None: () => held.Add(next))).Strict();
        (Seq<double> whole, double joined) = runs is [var first, _, .., var last] && int.IsOddInteger(runs.Count) ? ((first + last).Cons(runs.Tail.Init).Strict(), phase + double.Abs(last)) : (runs, phase);
        (Seq<double> turned, double start) = whole switch {
            [< 0d and var gap] => (Seq(0d, gap), joined),
            [< 0d and var gap, ..] => (whole.Tail.Add(gap).Strict(), joined + gap),
            _ => (whole, joined),
        };
        double total = turned.Fold(0d, static (sum, run) => sum + double.Abs(run));
        return turned.Count < 2 || total is 0d ? ([], 0d) : (turned, Euclid.Modulus(start, total));
    }

    // --- [PAINTS]

    private Vector4 Straight(Unicolour color) => _encode(_page.Gamut.Linear(color));

    private Fin<uint> Painted(VectorPaint paint)
        => paint switch {
            VectorPaint.Solid solid => Plain(solid.Color),
            VectorPaint.Gradient gradient => Ramped(gradient),
            VectorPaint.Mesh mesh => Mixed(mesh.Space).ToFin(Fault.Of(ImagingReason.Unsupported, mesh.Space)).Map(space => {
                uint first = (uint)_meshPoints.Count;
                _meshPoints.AddRange(mesh.Points.Map(point => new vector_mesh_point {
                    position = Point(point.Position), leading = Point(point.Leading), top = Point(point.Top), trailing = Point(point.Trailing), bottom = Point(point.Bottom), color = Straight(point.Color),
                }));
                return Placed(mesh, Matrix3x2.Identity, new vector_paint {
                    kind = vector_paint_kind.mesh, first = first, count = (uint)mesh.Points.Count, columns = (uint)mesh.Columns, smoothness = mesh.Smoothness, interpolation = space,
                }).IfNone(() => Added(_paints, new vector_paint()));
            }),
            VectorPaint.Image image => Placed(image, Matrix3x2.Identity, new vector_paint { kind = vector_paint_kind.image, across = image.Across.Code, down = image.Down.Code }).Map(row => {
                _images[row] = image.Picture;
                return row;
            }).IfNone(() => Added(_paints, new vector_paint())),
            VectorPaint.Repeated => Fault.Of(ImagingReason.Unsupported, nameof(VectorPaint.Repeated)),
        };

    private uint Plain(Unicolour color) => Added(_paints, new vector_paint { kind = vector_paint_kind.solid, tint = Straight(color) });

    private Option<uint> Placed(VectorPaint.Pattern pattern, Matrix3x2 frame, vector_paint paint)
        => Matrix3x2.Invert(frame * pattern.Transform, out Matrix3x2 inverse) ? Some(Added(_paints, paint with { frame = inverse, tint = Straight(pattern.Tint) })) : None;

    private Option<vector_interpolation> Mixed(ColourSpace space)
        => space switch {
            ColourSpace.Oklab => vector_interpolation.oklab,
            ColourSpace.Oklch => vector_interpolation.oklch,
            ColourSpace.Rgb when _page == ColorEncoding.Srgb => vector_interpolation.encoded,
            ColourSpace.RgbLinear when _page.Transfer is Transfer.Linear => vector_interpolation.encoded,
            _ => None,
        };

    private Fin<uint> Ramped(VectorPaint.Gradient gradient) {
        ColorRamp ramp = gradient.Ramp;
        (ColourSpace space, vector_interpolation mixed) = (ramp is ColorRamp.Smooth smooth ? Mixed(smooth.Space).Map(found => (smooth.Space, found)) : None)
            .IfNone((ColourSpace.Oklab, vector_interpolation.oklab));
        (Matrix3x2 frame, vector_paint paint) = gradient switch {
            VectorPaint.Linear line => (Framed(line.Start, line.End - line.Start), new vector_paint { kind = vector_paint_kind.linear }),
            VectorPaint.Radial disc => (Framed(disc.Center, disc.Radius), new vector_paint {
                kind = vector_paint_kind.radial, focus = Point((disc.FocalPoint.IfNone(disc.Center) - disc.Center) / disc.Radius), focus_radius = (float)(disc.FocalRadius / disc.Radius),
            }),
            VectorPaint.Conic turn => (Matrix3x2.CreateScale(1f, turn.Sweep.Radians < 0d ? -1f : 1f) * Framed(turn.Center, Complex.FromPolarCoordinates(1d, (double)turn.Start.Radians)),
                new vector_paint { kind = vector_paint_kind.conic, sweep = float.Clamp(float.Abs((float)turn.Sweep.Revolutions), float.ScaleB(1f, -20), 1f) }),
        };
        return ramp.Dense(space).Filter(static stops => !stops.IsEmpty).ToFin(Fault.Of(ImagingReason.NoSamples, ramp)).Map(stops => {
            uint first = (uint)_stops.Count;
            _stops.AddRange((Beyond(ramp.Under, Fraction.MinValue) + stops + Beyond(ramp.Over, Fraction.MaxValue)).Map(stop => new vector_stop { position = stop.At, color = Straight(stop.Color) }));
            return Placed(gradient, frame, paint with {
                first = first,
                count = (uint)_stops.Count - first,
                across = gradient.Wrap.Code,
                down = gradient.Wrap.Code,
                interpolation = mixed,
            }).IfNone(() => Plain(stops[^1].Color));
        });

        Seq<(Fraction At, Unicolour Color)> Beyond(Option<Unicolour> color, Fraction at) => color.Filter(_ => gradient.Wrap == WrapMode.Clamp).Map(held => (At: at, Color: held)).ToSeq();

        static Matrix3x2 Framed(Complex origin, Complex axis)
            => new((float)axis.Real, (float)axis.Imaginary, -(float)axis.Imaginary, (float)axis.Real, (float)origin.Real, (float)origin.Imaginary);
    }
}

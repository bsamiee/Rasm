using Rasm.RhinoCommon.Widgets.Drawing;
using System.Numerics;
using Rasm.RhinoCommon.Settings;
using Rasm.Skia;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Plotting;
using Rasm.Skia.Styling;
using Rasm.Skia.Typography;
using SkiaSharp;
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.Widgets.Details;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record DetailSheet(double Radius, Option<LensOutline> Outline, SolvedTheme Theme, TextFace Face, Func<ColorBinding, Fin<Unicolour>> Color,
    Func<Readout, string> Written) {
    private readonly record struct OrientedBox(Point2d Center, Vector2d Along, Vector2d Normal, double HalfWidth, double HalfHeight) {
        internal double Overlap(OrientedBox other) {
            Vector2d delta = other.Center - Center;
            (double aX, double aY) = (AxisOverlap(delta, other, Along), AxisOverlap(delta, other, Normal));
            (double bX, double bY) = (AxisOverlap(delta, other, other.Along), AxisOverlap(delta, other, other.Normal));
            return aX > 0d && aY > 0d && bX > 0d && bY > 0d ? double.Min(aX * aY, bX * bY) : 0d;
        }

        private double AxisOverlap(Vector2d delta, OrientedBox other, Vector2d axis)
            => Extent(axis) + other.Extent(axis) - double.Abs(delta * axis);

        private double Extent(Vector2d axis)
            => HalfWidth * double.Abs(Along * axis) + HalfHeight * double.Abs(Normal * axis);
    }

    private static readonly StyleRole s_paper = new();
    private static readonly StyleRole s_traced = new();
    private static readonly StyleRole s_lettered = new();

    // --- [DRAWING]

    internal Fin<View> Drawn(ColorBinding paper, Seq<DetailMark> marks, bool groundShown)
        => from ground in Color(paper)
           from range in AxisRange.Validated(-(float)Radius, (float)Radius)
           from side in Metric.Points.Validated((float)(2d * Radius))
           let drafted = marks.Strict()
           from pins in drafted.Filter(static mark => mark is not DetailMark.Label).Traverse(Pin).As()
           from labels in toSeq(drafted.Choose(static mark => mark is DetailMark.Label label ? Some(label) : None)
                   .OrderByDescending(static label => label.Priority))
               .FoldM(Seq<(Pinned Pin, OrientedBox Bounds)>(),
                   (held, label) => Color(label.Ink).Map(ink => Lettered(label, ink, ground, held).Fold(held, static (all, placed) => all.Add(placed)))).As()
           select (View)new View.Plotted(new PlotPlane.Cartesian(new Axis.Linear(range), new Axis.Linear(range)), pins.Somes() + labels.Map(static label => label.Pin)) {
               BoxSizing = new BoxSizing(new Sizing.Fixed(side), new Sizing.Fixed(side)),
               Style = Styled(s_paper, groundShown ? ViewStyle.Unpainted with { Fills = Seq<Material>(new Material.Solid(new ColorValue.Fixed(ground))) } : ViewStyle.Unpainted),
           };

    private Fin<Option<Pinned>> Pin(DetailMark mark)
        => mark switch {
            DetailMark.Path path when !path.Through.IsEmpty && path.Through.ForAll(static point => point.IsValid)
                && path.Width is >= 0d and < double.PositiveInfinity
                => from stroke in path.Width > 0d ? Color(path.Stroke).Map(Some) : Option<Unicolour>.None
                   from fill in path.Fill.Traverse(Color).As()
                   from hatch in path.Hatch
                       .Filter(held => held.Pitch is > 0d and < double.PositiveInfinity && held.Width is > 0d and < double.PositiveInfinity && double.IsFinite(path.HatchAngle))
                       .Traverse(held => Color(held.Ink).Map(ink => (held.Pitch, held.Width, Ink: ink))).As()
                   from dash in path.Dash
                       .Filter(held => path.Width > 0d && !held.Lengths.IsEmpty)
                       .Traverse(held => PathEffect.Dash.Validated(held.Cycle.Map(length => (float)(length / path.Width)))).As()
                   from width in Metric.Points.Validated((float)path.Width)
                   let holes = path.Holes.Filter(static hole => !hole.IsEmpty && hole.ForAll(static point => point.IsValid))
                   select stroke.IsSome || fill.IsSome || hatch.IsSome
                       ? Some(Traced(new Figure.Path(path.Through.Map(At)) {
                           Closed = path.Closed || fill.IsSome || hatch.IsSome || !holes.IsEmpty,
                           Holes = holes.Map(static hole => hole.Map(At)),
                       }, ViewStyle.Unpainted with {
                           Strokes = stroke.Map(color => new Stroke(new ColorValue.Fixed(color)) {
                               Cap = path.Cap,
                               Join = path.Join,
                               Patterns = dash.Map(static held => Seq<PathEffect>(held)).ToSeq(),
                           }).ToSeq(),
                           Fills = fill.Map(static color => (Material)new Material.Solid(new ColorValue.Fixed(color))).ToSeq()
                               + hatch.Map(held => (Material)new Material.Hatch(
                                   new ColorValue.Fixed(held.Ink), (float)double.RadiansToDegrees(path.HatchAngle), (float)(held.Pitch / double.Sqrt(2d)), (float)held.Width)).ToSeq(),
                           Lengths = [(StyleLength.Stroke, width)],
                       }))
                       : None,
            DetailMark.Dot dot when dot.Center.IsValid && dot.Radius is > 0d and < double.PositiveInfinity
                => from color in Color(dot.Color)
                   from diameter in Metric.Points.Validated((float)(2d * dot.Radius))
                   select Some(Traced(new Figure.Points([At(dot.Center)]), ViewStyle.Unpainted with {
                       Strokes = Seq(new Stroke(new ColorValue.Fixed(color))),
                       Lengths = [(StyleLength.Stroke, diameter)],
                   })),
            DetailMark.Path or DetailMark.Dot or DetailMark.Label or DetailMark.Dimension or DetailMark.Angular or DetailMark.Graduated or DetailMark.Grid => Option<Pinned>.None,
        };

    // --- [LETTERING]

    private Option<(Pinned Pin, OrientedBox Bounds)> Lettered(DetailMark.Label mark, Unicolour ink, Unicolour paper, Seq<(Pinned Pin, OrientedBox Bounds)> occupied) {
        string text = Written(mark.Text);
        SolvedType type = Theme.Typed(TypeRole.Note);
        TextFace face = TextFace.Tabular.Combine(type.Face).Combine(Face).Combine(mark.Face);
        float size = face.Size.IfNone((float)mark.Size);
        return mark.Center.IsValid && double.IsFinite(mark.Angle) && size is > 0f and < float.PositiveInfinity && !string.IsNullOrWhiteSpace(text)
            ? Placed()
            : None;

        Option<(Pinned Pin, OrientedBox Bounds)> Placed() {
            float stem = Theme.Stem;
            TextFace measured = face with { Size = size, LetterSpacing = face.LetterSpacing.IfNone(0f) + type.Tracking * size };
            TextMetrics metrics = Theme.Host.Shaping.Measure(text, measured, size, Theme.Host.Format.Culture);
            double width = double.Max(metrics.Advance.Width, metrics.InkBounds.Width) / 2d + stem;
            double height = double.Max(metrics.Advance.Height, metrics.InkBounds.Height) / 2d + stem;
            double corner = double.Hypot(width, height);
            (double sine, double cosine) = double.SinCos(mark.Angle);
            Vector2d along = new(cosine, sine);
            Vector2d normal = new(-sine, cosine);
            Seq<Vector2d> offsets = mark.Offsets.IsEmpty
                ? [
                    Vector2d.Zero,
                    normal * (2d * height), -normal * (2d * height),
                    along * width, -along * width,
                    along * width + normal * (2d * height), along * width - normal * (2d * height),
                    -along * width + normal * (2d * height), -along * width - normal * (2d * height),
                ]
                : mark.Offsets;
            return Ranked.First(offsets.Filter(static offset => offset.IsValid).Choose(offset => Fitted(mark.Center + offset)),
                held => (occupied.Sum(other => held.Bounds.Overlap(other.Bounds)), -held.Scale, (held.At - mark.Center).SquareLength))
                .Map(held => (Built(held.At, held.Scale), held.Bounds));

            Option<(Point2d At, float Scale, OrientedBox Bounds)> Fitted(Point2d requested) {
                (Point2d at, float scale) = Outline.Map(outline => FittedOutline(outline, requested)).IfNone(() => FittedDisc(requested));
                return scale > 0f && at.IsValid ? Some((at, scale, new OrientedBox(at, along, normal, scale * width, scale * height))) : None;
            }

            (Point2d At, float Scale) FittedDisc(Point2d requested) {
                double room = double.Max(0d, Radius - stem);
                float scale = (float)double.Min(1d, room / corner);
                Vector2d offset = requested - Point2d.Origin;
                double bias = scale * (width * double.Abs(offset * along) + height * double.Abs(offset * normal));
                double free = double.Max(0d, double.Pow(room, 2d) - double.Pow(scale * width, 2d) - double.Pow(scale * height, 2d));
                double edge = bias + double.Sqrt(bias * bias + offset.SquareLength * free);
                double fit = offset.IsTiny() ? 1d : edge > 0d ? double.Min(1d, free / edge) : 0d;
                return (Point2d.Origin + offset * fit, scale);
            }

            (Point2d At, float Scale) FittedOutline(LensOutline outline, Point2d requested) {
                Vector2d offset = requested - Point2d.Origin;
                Vector2d direction = offset.IsTiny() ? Vector2d.Zero : offset / offset.Length;
                Point2d at = Point2d.Origin + direction * double.Min(offset.Length,
                    double.Max(0d, Radius * outline.Reach(direction) - (width * double.Abs(direction * along) + height * double.Abs(direction * normal)) - stem));
                double clearance = double.Max(0d, Radius * outline.Signed((at - Point2d.Origin) / Radius));
                Point2d anchor = clearance > stem ? at : Point2d.Origin;
                return (anchor, OutlineScale(outline, anchor));
            }

            float OutlineScale(LensOutline outline, Point2d anchor) {
                Vector2d origin = (anchor - Point2d.Origin) / Radius;
                Vector2d across = along * width;
                Vector2d up = normal * height;
                Seq<Vector2d> corners = [across + up, -across + up, -across - up, across - up];
                double rayScale = corners.Map(delta => double.Max(0d, Radius * outline.ReachFrom(origin, delta / corner) - stem) / corner)
                    .Min(1d);
                Seq<Vector2d> perimeter = [corners[0], up, corners[1], -across, corners[2], -up, corners[3], across];
                bool clear = rayScale > 0d && outline.Contains(perimeter.Map(delta => origin + delta * (rayScale / Radius)).Strict(), stem / Radius);
                double fallback = double.Min(1d, double.Max(0d, Radius * outline.Signed(origin) - stem) / corner);
                return (float)(clear ? rayScale : double.Min(rayScale, fallback));
            }

            Pinned Built(Point2d center, float scale) => new(At(center), new View.Text(text) {
                Role = TypeRole.Note,
                MaxLines = 1,
                Style = Styled(s_lettered, ViewStyle.Unpainted with {
                    Text = new ColorValue.Fixed(ink),
                    Face = TextFace.Tabular.Combine(Face).Combine(mark.Face) with {
                        Size = size,
                        Halo = face.Halo | Some(new Halo(new ColorValue.Fixed(new Unicolour(paper.Configuration, ColourSpace.Rgb, paper.Rgb.Tuple, 0.75d)), stem, 0f)),
                    },
                }) with { Transform = SKMatrix.CreateRotation((float)(cosine < 0d ? double.Pi - mark.Angle : -mark.Angle)).PostConcat(SKMatrix.CreateScale(scale, scale)) },
            }) { Align = UnitPoint.Center };
        }
    }

    private static Pinned Traced(Figure figure, ViewStyle style) => new(Vector2.Zero, new View.Mark(figure) { Style = Styled(s_traced, style) });

    private static Look Styled(StyleRole role, ViewStyle style) => new(role) { Rules = new StyleSheet(HashMap((role, style))) };

    private static Vector2 At(Point2d point) => new((float)point.X, (float)point.Y);
}

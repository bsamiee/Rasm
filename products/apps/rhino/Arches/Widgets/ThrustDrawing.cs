using System.Numerics;
using Arches.Masonry;
using Rasm.Geometry;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.Widgets;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Media;
using Rasm.UI.Styling;
using Rhino.Display;
using Rhino.DocObjects;
using Wacton.Unicolour;

namespace Arches.Widgets;

internal static class ThrustDrawing {
    private static readonly Key s_joint = new Key.Named(nameof(JointAt));
    private static readonly Key s_sweep = new Key.Named(nameof(Swept));
    private static readonly MotionCycle s_arrival = MotionCycle.Validated(NodaTime.Duration.FromMilliseconds(880d), repetitions: 1).ThrowIfFail();

    private static readonly ColorBinding s_ink = GuideDrawing.Ink;
    private static readonly ColorBinding s_paper = GuideDrawing.Ground;
    private static readonly ColorBinding s_compression = Tone((23d, 83d, 144d), (115d, 190d, 250d));
    private static readonly ColorBinding s_eccentric = Tone((139d, 78d, 15d), (245d, 183d, 83d));
    private static readonly ColorBinding s_departure = Tone((151d, 44d, 33d), (255d, 120d, 102d));

    private static ColorBinding Tone((double R, double G, double B) light, (double R, double G, double B) dark)
        => GuideDrawing.Visible(new ColorBinding.Pair(Paint(light), Paint(dark)), 4.5d);

    private static ColorBinding.Set Paint((double R, double G, double B) rgb) => new(new Unicolour(ColourSpace.Rgb255, rgb.R, rgb.G, rgb.B));

    private static ColorBinding Fade(ColorBinding color, double alpha) => color.With(new ColorModifier.Adjust(ColorChannel.Alpha, alpha));

    internal static ColorBinding Ink(BedPressure pressure) => pressure switch {
        BedPressure.Central => s_compression,
        BedPressure.Eccentric or BedPressure.Edge => s_eccentric,
        BedPressure.Departure => s_departure,
    };

    private static readonly WidgetStyle s_section = new() {
        Stroke = Some<WidgetPaint>(s_compression), Halo = Some<WidgetPaint>(Fade(s_paper, 0.86d)), HaloWidth = 0.85d,
        Width = Some<Scalar>(2.45d), Depth = WidgetDepth.XRay, OccludedOpacity = 0.38d, OccludedDash = (2.5d, 3.5d), Reveal = WidgetReveal.Always,
    };

    private static readonly WidgetStyle s_chart = s_section with { Depth = WidgetDepth.Overlay, HaloWidth = 0d, OccludedOpacity = 1d, OccludedDash = None };

    internal static Option<(int Bay, int Bed)> JointAt(WidgetState<ArchState> state) => state.Hovered.Bind(static key => key switch {
        Key.Path { Segments: [.., var scope, Key.Ordinal { Index: <= int.MaxValue and var bay }, Key.Ordinal { Index: <= int.MaxValue and var bed }] }
            when scope == s_joint => Some(((int)bay, (int)bed)),
        _ => None,
    });

    private static Key BedKey(int bay, int bed) => new Key.Ordinal((uint)bed).Under(new Key.Ordinal((uint)bay).Under(s_joint));

    private static WidgetPart Stroke(Primitive path, WidgetStyle style) => new(path) { Role = WidgetRole.Trace, Style = style };

    private static Primitive.Path Path(Arch arch, Seq<Complex> points) => new(points.Map(at => (ScalarPoint)arch.At(at)).Strict());

    internal static string Status(Standing standing) => standing.Limiting switch {
        BedPressure.Central => "Compression in the middle third",
        BedPressure.Eccentric => "Compression outside the middle third",
        BedPressure.Edge => "Resultant near a bed edge",
        BedPressure.Departure when standing.Line.Joints.Exists(static joint => joint.Normal < 0d) => "Trial needs tension across a bed",
        BedPressure.Departure when standing.Line.Joints.Exists(static joint => joint.Normal == 0d) => "Trial has no compression across a bed",
        BedPressure.Departure => "Trial crosses outside a bed",
    };

    private static string Basis(Standing standing, bool row) => (standing.IncludesFill, row) switch {
        (true, true) => "ring and fill weight per bay",
        (true, false) => "ring and fill weight",
        (false, true) => "ring weight per bay",
        (false, false) => "ring weight",
    };

    private static string Push(Standing standing, QuantityFormat format) => $"Span thrust {Percent(standing.Push, format)}";

    private static string Percent(double share, QuantityFormat format) => format.Write(Scale.Percent.Notation, share);

    private static Readout Summary(Standing standing, QuantityFormat format, Arch bay, bool row, Option<Standing> previous = default) {
        string status = Status(standing);
        if (!standing.Stands)
            return $"Failed planar trial\n{status}";

        string force = Push(standing, format);
        string scope = Standing.HasOutOfPlaneGravity(bay) ? $"{Basis(standing, row)} · In-plane load" : Basis(standing, row);
        return previous.Filter(old => old.Stands && double.IsFinite(old.Push) && Push(old, format) != force)
            .Map<Readout>(old => $"{force} of {scope}\nWas {Percent(old.Push, format)} · {status}")
            .IfNone(() => $"{force} of {scope}\n{status}");
    }

    internal static Widget Unavailable(Arch arch, Error error) => Notice(arch, Standing.Unavailable(arch, error), s_departure);

    internal static Widget Preview(Arch arch) => Monoid.combine(arch.Stood.Map((bay, index) => Standing.Solve(bay).Match(
        Succ: held => Section(held, bay, index, None, pickable: false)
            + (held.Stands ? Widget.Empty : Notice(bay, Status(held), s_departure)),
        Fail: error => Unavailable(bay, error))));

    internal static Widget Draw(ArchState arch, WidgetState<ArchState> state, bool chart, bool comparing) {
        Seq<Arch> bays = arch.Arch.Stood;
        Seq<Arch> before = comparing && arch.Arch != arch.Placed ? arch.Placed.Stood : [];
        Option<(int Bay, int Bed)> selected = JointAt(state);
        int selectedBay = selected.Map(static held => held.Bay).Filter(index => index < bays.Count).IfNone(0);
        Option<int> selectedBed = selected.Map(static held => held.Bed) | ArchParts.HoveredBed(state);
        return Monoid.combine(bays.Map((bay, index) => Standing.Solve(bay).Match(
            Succ: held => DrawBay(bay, index, held),
            Fail: error => Unavailable(bay, error))));

        Widget DrawBay(Arch bay, int index, Standing standing) {
            Option<Arch> oldBay = before.At(index);
            Option<Standing> previous = oldBay.Bind(Standing.Of).Filter(static held => held.Stands);
            Widget past = (from old in oldBay from result in previous select Stroke(Path(old, result.Line.Polygon.Vertices), s_section with {
                Stroke = Some<WidgetPaint>(s_ink), Width = Some<Scalar>(1d), Dash = (3d, 4d), Opacity = Some<Scalar>(0.48d), HaloWidth = 0d,
            })).Map(static part => (Widget)part).IfNone(Widget.Empty);
            Widget line = Section(standing, bay, index, index == selectedBay ? selectedBed : None, pickable: arch.Thrust);
            Widget swept = arch.Thrust && arch.Relatives.IsNone && !state.Held && standing.Limiting is BedPressure.Central
                ? state.Sampled(s_sweep, s_arrival).Map(phase => Swept(standing, bay, (float)phase)).IfNone(Widget.Empty)
                : Widget.Empty;
            Widget graphics = index == selectedBay ? state.Theme.Map(theme => {
                Readout summary = Summary(standing, theme.Host.Format, bay, bays.Count > 1, previous);
                return chart ? Diagram(standing, bay, index, state, theme, summary) : Notice(bay, summary, Ink(standing.Limiting));
            }).IfNone(() => Notice(bay, Status(standing), Ink(standing.Limiting)))
                : standing.Stands ? Widget.Empty : Notice(bay, Status(standing), s_departure);
            return past + line + swept + graphics;
        }
    }

    private static Widget Section(Standing standing, Arch arch, int bay, Option<int> current, bool pickable) {
        (Seq<Complex> inside, Seq<Complex> outside) = standing.Band;
        WidgetPart ribbon = Stroke(Path(arch, inside + outside.Rev()) with { Closed = true }, s_section with {
            Width = Some<Scalar>(0d), HaloWidth = 0d, Fill = WidgetStyleSheet.Tint(s_compression, 0.17d),
        });
        WidgetPart edges = new(Path(arch, inside), Path(arch, outside)) {
            Role = WidgetRole.Trace,
            Style = s_section with { Width = Some<Scalar>(0.8d), Dash = (2d, 3d), Opacity = Some<Scalar>(0.78d), HaloWidth = 0d },
        };
        WidgetPart shell = new(new Primitive.Path(arch.Contour.Map(static point => (ScalarPoint)point)) { Closed = true }) {
            Role = WidgetRole.Trace,
            Style = s_section with { Stroke = Some<WidgetPaint>(s_ink), Width = Some<Scalar>(1.05d), Opacity = Some<Scalar>(0.58d), HaloWidth = 0d },
        };
        WidgetPart scale = WidgetPart.Anchored(arch.Top);
        Scalar depth = new Scalar.PointAt(scale);
        Scalar weight = (arch.Section.Map(section => Complex.Abs(section.Across(1d).Span) * arch.Length).IfNone(0d) / (9d * depth))
            .Min(2.55d).Max(1.45d);
        Seq<WidgetPart> trace = standing.Traces.Map(span => Stroke(Path(arch, span.Points), s_section with {
            Stroke = Some<WidgetPaint>(Ink(span.Pressure)), Width = Some(weight), Dash = Broken(span.Pressure),
        }));
        Seq<WidgetPart> marks = standing.Line.Joints.Map((joint, bed) => {
            BedPressure pressure = standing.Pressures[bed];
            bool bearing = bed == 0 || bed == standing.Line.Joints.Count - 1;
            bool visible = bearing || pressure is BedPressure.Edge or BedPressure.Departure || current == Some(bed);
            WidgetPart point = Marker(arch.At(Contact(joint)), pressure, bearing, 0d, s_section);
            return visible || pickable ? Some(point with {
                Rank = 12,
                HoverInstance = pickable ? Some(BedKey(bay, bed)) : None,
                Style = point.Style with { Opacity = Some<Scalar>(visible ? 1d : 0.72d), Extent = Some<Scalar>(visible ? 5.4d : 2.6d) },
                Tooltip = pickable ? Some("Hold D for bed detail") : None,
            }) : None;
        }).Choose(static mark => mark);
        Widget selected = current.Bind(index => standing.Line.Joints.At(index).Map(joint => Witness(arch, joint, standing.Pressures[index], 1d)))
            .IfNone(Widget.Empty);
        return new Widget(Seq(shell, ribbon, edges, scale) + trace + marks) + selected;
    }

    private static Option<(double On, double Off)> Broken(BedPressure pressure) => pressure is BedPressure.Departure ? Some((4d, 3d)) : None;

    private static Complex Contact(JointThrust joint) => joint.Joint.At(double.IsFinite(joint.Eccentricity) ? double.Clamp(joint.Eccentricity, -1d, 1d) : 0d);

    private static PointStyle Symbol(BedPressure pressure, bool bearing) => (pressure, bearing) switch {
        (BedPressure.Departure, _) => PointStyle.X,
        (_, true) => PointStyle.Diamond,
        (BedPressure.Central, _) => PointStyle.RoundDot,
        _ => PointStyle.Circle,
    };

    private static WidgetPart Marker(ScalarPoint at, BedPressure pressure, bool bearing, Scalar strength, WidgetStyle style) => new(new Primitive.Path(at)) {
        Role = WidgetRole.Modified,
        Style = style with {
            Point = Symbol(pressure, bearing), Stroke = Some<WidgetPaint>(Ink(pressure)),
            Fill = WidgetStyleSheet.Tint(Ink(pressure), pressure is BedPressure.Central ? 1d : 0d),
            Extent = Some((bearing ? 5.8d : 3.8d) + 3d * strength), Width = Some(1.25d + 0.45d * strength), PickboxRadius = 6d,
        },
    };

    private static Widget Witness(Arch arch, JointThrust joint, BedPressure pressure, Scalar strength) {
        Joint bed = joint.Joint;
        double third = (double)ThrustBand.MiddleThird;
        return Stroke(new Primitive.Path(arch.At(bed.Intrados), arch.At(bed.Extrados)), s_section with {
            Stroke = Some<WidgetPaint>(s_ink), Width = Some<Scalar>(1d), Opacity = Some(0.55d + 0.45d * strength),
        }) + Stroke(new Primitive.Path(arch.At(bed.At(-third)), arch.At(bed.At(third))), s_section with {
            Width = Some<Scalar>(2.7d), Opacity = Some(0.60d + 0.40d * strength), HaloWidth = 0d,
        }) + Marker(arch.At(Contact(joint)), pressure, bearing: false, strength, s_section);
    }

    private static Widget Swept(Standing standing, Arch bay, double phase) {
        ColorBinding sheen = s_compression.With(new ColorModifier.Mix(s_ink, 0.5d));
        return new(standing.Sweep(phase, 0.095d).Map(path => Stroke(Path(bay, path), s_section with {
            Stroke = Some<WidgetPaint>(sheen), Width = Some<Scalar>(2.7d), HaloWidth = 0d, Opacity = Some<Scalar>(0.58d * double.SinPi(phase)),
        })));
    }

    private static WidgetPart Notice(Arch arch, Readout words, ColorBinding ink) => new(new Primitive.Label(words, arch.Top) {
        Places = [new(new Vector2d(0d, 46d)) { Vertical = TextVerticalAlignment.Bottom }, .. LabelPlace.Beside], Priority = 35,
    }) {
        Role = WidgetRole.Label,
        Style = new WidgetStyle { Ink = Some<WidgetPaint>(ink), Reveal = WidgetReveal.Always },
    };

    private static Widget Diagram(Standing standing, Arch arch, int bay, WidgetState<ArchState> state, SolvedTheme theme, Readout summary) {
        Seq<JointThrust> joints = standing.Line.Joints;
        Seq<Complex> forces = joints.Map(joint => joint.Force / standing.Weight).Strict();
        double lowX = double.Min(0d, forces.Min(static value => value.Real));
        double highX = double.Max(0d, forces.Max(static value => value.Real));
        double lowY = double.Min(0d, forces.Min(static value => value.Imaginary));
        double highY = double.Max(0d, forces.Max(static value => value.Imaginary));
        double reach = double.Max(highX - lowX, highY - lowY);
        double font = theme.Typed(TypeRole.Note).Size;
        double gap = theme.Points(new Metric.Gaps(Gap.Cell));
        double plotSize = 7.25d * font;
        if (!(reach > 0d && double.IsFinite(reach)) || state.Document.Views.ActiveView is not { ActiveViewport: { } viewport })
            return Notice(arch, summary, Ink(standing.Limiting));

        double scale = plotSize / reach;
        double plotWidth = (highX - lowX) * scale;
        double plotHeight = (highY - lowY) * scale;
        double dataHeight = double.Max(plotHeight, 2d * font);
        double height = dataHeight + 5d * font + 4d * gap;
        Seq<Readout> captions = joints.Map<Readout>((_, index) => standing.JointCaption(index, arch, theme.Host.Format)).Strict();
        WidgetStyle text = new() { FontSize = Some<Scalar>(font), Weight = Font.FontWeight.Normal, Fill = WidgetStyleSheet.Tint(s_paper, 0d) };
        double width = double.Max(plotWidth, captions.Cons(summary).SelectMany(words => words.Written(theme.Host.Format, ScalarScope.Still).Split('\n'))
            .Max(line => state.Width(line, font, text))) + 4d * gap;
        return GraphAnchor(viewport, arch, width, height, gap).Map(origin => Plot(origin).In(viewport) + Bearings(standing, arch, scale))
            .IfNone(() => Notice(arch, summary, Ink(standing.Limiting)) + Bearings(standing, arch, plotSize / forces.Max(Complex.Abs)));

        Widget Plot(Point3d origin) {
            PartFrame frame = new PartFrame.Facing(origin);
            double center = (dataHeight - plotHeight) / 2d;
            double baseY = height / 2d - 2d * font - 2d * gap - plotHeight - center;
            ScalarPoint Graph(Complex value) => new((value.Real - lowX) * scale - plotWidth / 2d, baseY + (value.Imaginary - lowY) * scale, 0d);
            ScalarPoint pole = Graph(Complex.Zero);
            ColorBinding datum = s_ink.With(new ColorModifier.Mix(s_paper, 0.44d));
            Seq<WidgetPart> targets = joints.Map(joint => WidgetPart.Anchored(arch.At(Contact(joint)))).Strict();
            HashMap<WidgetPart, int> linked = toHashMap(targets.Map(static (part, index) => (part, index)));
            Option<(int Bay, int Bed)> inspected = JointAt(state);
            ViewportPlot plot = new(frame, forces.Map((force, index) => new PlotPoint(Graph(force), (targets[index], captions[index]))).Strict()) {
                HoverRadius = 0.52d * theme.Control,
                Trace = s_chart with { Stroke = Some<WidgetPaint>(datum), Width = Some<Scalar>(1.25d), Opacity = Some<Scalar>(0.82d) },
                Marker = Some<Func<WidgetPart, Scalar, WidgetPart>>((target, lit) => {
                    int index = linked[target];
                    JointThrust joint = joints[index];
                    return Marker(arch.At(Contact(joint)), standing.Pressures[index], bearing: false, lit, s_section) with {
                        Primitives = [new Primitive.Path(arch.At(joint.Joint.Intrados), arch.At(joint.Joint.Extrados)), new Primitive.Path(ScalarPoint.Of(target))],
                        Shown = Some<Scalar>(inspected == Some((bay, index)) ? 0d : 1d),
                    };
                }),
                Caption = Some<(Readout, Func<Readout, WidgetPart>)>((summary, words => Words(words, -height / 2d + 1.25d * font + gap, text))),
            };
            Widget diagram = plot.Draw((point, index, lit) => {
                BedPressure pressure = standing.Pressures[index];
                bool bearing = index is 0 || index == joints.Count - 1;
                Scalar quiet = bearing ? 0.76d + 0.24d * lit : 0.22d + 0.78d * lit;
                return [
                    Stroke(new Primitive.Path(pole, point.At), s_chart with {
                        Stroke = Some<WidgetPaint>(bearing ? Ink(pressure) : datum), Width = Some((bearing ? 1.3d : 0.7d) + 1d * lit),
                        Opacity = Some(quiet), Dash = Broken(pressure),
                    }),
                    Marker(point.At, pressure, bearing, lit, s_chart) with {
                        HoverInstance = Some(BedKey(bay, index)), Rank = 0, Tooltip = "Hold D for bed detail",
                    },
                ];
            });
            WidgetPart plate = Handles.Plate(origin, Vector2d.Zero, new Vector2d(width, height)) with {
                Style = s_chart with {
                    Stroke = Some<WidgetPaint>(Fade(s_ink, 0.22d)), Width = Some<Scalar>(0.75d),
                    Fill = WidgetStyleSheet.Tint(s_paper.With(new ColorModifier.Mix(s_ink, 0.045d)), 0.96d),
                    Corners = Corners.Round(5f).ThrowIfFail(),
                },
            };
            WidgetPart baseline = Stroke(new Primitive.Path(Graph(new Complex(lowX, 0d)), Graph(new Complex(highX, 0d))), s_chart with {
                Stroke = Some<WidgetPaint>(datum), Width = Some<Scalar>(0.8d), Dash = (2d, 3d), Opacity = Some<Scalar>(0.58d),
            }) with { Frame = frame };
            WidgetPart hub = Marker(pole, BedPressure.Central, bearing: false, 0d, s_chart) with {
                Style = s_chart with { Point = PointStyle.Circle, Stroke = Some<WidgetPaint>(datum), Extent = Some<Scalar>(4.7d) }, Frame = frame,
            };
            return new Widget(Seq(plate, baseline, hub) + targets) + diagram
                + (Words("Thrust polygon", height / 2d - gap - 0.6d * font, text with { Weight = Font.FontWeight.Semibold }) with { Frame = frame });
        }
    }

    private static WidgetPart Words(Readout words, double y, WidgetStyle style)
        => new(new Primitive.Label(words, new ScalarPoint(0d, y, 0d)) { Priority = 42 }) { Role = WidgetRole.Content, Style = style };

    private static Option<Point3d> GraphAnchor(RhinoViewport viewport, Arch arch, double width, double height, double breathingRoom) {
        double dpi = viewport.ParentView?.DisplayPipeline.DpiScale ?? 1d;
        Point2d Project(Point3d at) => viewport.WorldToClient(at) / dpi;
        Seq<Point2d> contour = arch.Contour.Map(Project).Strict();
        if (contour.IsEmpty || !contour.ForAll(static at => at.IsValid))
            return None;

        Point2d crown = Project(arch.Top);
        double left = contour.Min(static point => point.X);
        double right = contour.Max(static point => point.X);
        double top = contour.Min(static point => point.Y);
        double bottom = contour.Max(static point => point.Y);
        double w = width / 2d + breathingRoom;
        double h = height / 2d + breathingRoom;
        Seq<Point2d> intrados = arch.Shape.Profile.Line.Sampled().Map(point => Project(arch.At(point))).Strict();
        Seq<(Point2d First, Point2d Second)> edges = intrados.Zip(intrados.Tail.Add(intrados[0])).Strict();
        bool Inside(Point2d at) => int.IsOddInteger(edges.Count(edge => (edge.First.Y > at.Y) != (edge.Second.Y > at.Y)
            && at.X < double.Lerp(edge.First.X, edge.Second.X, (at.Y - edge.First.Y) / (edge.Second.Y - edge.First.Y))));
        bool Fits(Point2d at) => at.X >= w && at.X <= viewport.Size.Width / dpi - w && at.Y >= h + 24d && at.Y <= viewport.Size.Height / dpi - h;
        Point2d opening = Project(arch.At(new Complex(0d, 0.4d * arch.Shape.Profile.Rise)));
        Seq<Point2d> sites = Seq(opening).Filter(at => Seq(new Point2d(-w, -h), new Point2d(w, -h), new Point2d(w, h), new Point2d(-w, h))
            .ForAll(corner => Inside(at + new Vector2d(corner.X, corner.Y))))
            + Seq(new Point2d(right + w, double.Lerp(top, bottom, 0.55d)), new Point2d(left - w, double.Lerp(top, bottom, 0.55d)),
                new Point2d(crown.X, top - h - 27d), new Point2d(crown.X, bottom + h));
        Rhino.Geometry.Plane depth = new(arch.Top, viewport.CameraDirection);
        return sites.Filter(Fits).Choose(at => viewport.GetFrustumLine(at.X * dpi, at.Y * dpi, out Line sight)
            && Rhino.Geometry.Intersect.Intersection.LinePlane(sight, depth, out double station) && station is >= 0d and <= 1d
                ? Some(sight.PointAt(station)) : None).Head;
    }

    private static Widget Bearings(Standing standing, Arch arch, double scale) {
        if (!standing.Stands || !(scale > 0d && double.IsFinite(scale)))
            return Widget.Empty;

        Rhino.Geometry.Plane face = arch.Facing;
        Seq<JointThrust> joints = standing.Line.Joints;
        int last = joints.Count - 1;
        return new(Seq((Index: 0, Sign: -1d), (Index: last, Sign: 1d)).Choose(bearing => {
            JointThrust joint = joints[bearing.Index];
            Complex force = bearing.Sign * joint.Force / standing.Weight;
            return Complex.Abs(force) > 0d ? Some(Arrow(joint, force, standing.Pressures[bearing.Index])) : None;
        }));

        WidgetPart Arrow(JointThrust joint, Complex force, BedPressure pressure) {
            Point3d origin = arch.At(joint.At);
            Vector3d axis = force.Real * face.XAxis + force.Imaginary * face.YAxis;
            Rhino.Geometry.Plane bearing = new(origin, axis, Vector3d.CrossProduct(face.ZAxis, axis));
            return Stroke(new Primitive.Path(ScalarPoint.Origin, new ScalarPoint(scale * Complex.Abs(force), 0d, 0d)) {
                End = DimensionStyle.ArrowType.OpenArrow,
            }, s_section with { Stroke = Some<WidgetPaint>(Ink(pressure)), Width = Some<Scalar>(1.8d), Extent = Some<Scalar>(6d) })
                with { Frame = new PartFrame.Sized(bearing) };
        }
    }
}

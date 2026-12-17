using System.Numerics;
using Arches.Profiles;
using Rasm.Geometry;
using Rasm.RhinoCommon.Widgets;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using Rhino.Display;
using Rhino.DocObjects;
using static Arches.Widgets.GuideDrawing;

namespace Arches.Widgets;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Construction {
    private static readonly WidgetStyle s_line = new() {
        Stroke = Some<WidgetPaint>(Ink), Ink = Some<WidgetPaint>(Ink), Width = Some<Scalar>(1.05d), HaloWidth = 0d,
        Reveal = WidgetReveal.Always, InactiveOpacity = 1d, InactiveWidth = 1d,
    };

    private static readonly WidgetStyle s_pull = s_line with {
        Stroke = Some<WidgetPaint>(Mint),
        Width = Some<Scalar>(1.45d),
        PickboxRadius = 11d,
        Point = PointStyle.ControlPoint,
        Extent = Some<Scalar>(8.7d),
    };

    // --- [OPENING]

    public static Seq<Handle> Across(WidgetState<ArchState> state, Bound<double> rise, Handle crown) {
        if (rise.Domain is not Domain<double>.Measured { Scale: var scale })
            return [crown];

        ArchState held = state.Value;
        Arch arch = held.Arch;
        double span = arch.Length;
        double height = arch.Shape.Profile.Rise * span;
        double factor = ArchGuides.CrownRay(arch).Factor;
        Rhino.Geometry.Plane face = arch.Facing;
        WidgetPart center = WidgetPart.Anchored(face.PointAt(0d, height / 2d));
        Scalar unit = new Scalar.PointAt(center);
        Scalar near = new Scalar.Proximity(center) * unit < double.Hypot(0.55d * span, height / 2d + span * 0.2d) + 24d * unit;
        Scalar value = rise.Number().Max(-rise.Number());
        Scalar caught = scale.Landmarks.Fold((Scalar)0d, (any, mark) => any.Max(value.Is(mark.At)));
        double edge = span / 2d + held.Ring;
        double side = state.Document.Views.ActiveView is { } view
            && view.ActiveViewport.WorldToClient(face.PointAt(edge, height)).X + 71d * view.DisplayPipeline.DpiScale > view.ActiveViewport.Size.Width ? -1d : 1d;
        ScalarPoint Baseline(Scalar at) => ScalarPoint.On(arch.Span.Frame with { Origin = face.Origin }, side * (edge + 29d * unit), at * factor);
        Readout follows = held.Reach.IsSome
            ? new Readout(new ReadoutRun.Text($"{held.Type.Title}  ·  "), new ReadoutRun.Value(value / span, Scale.Percent.Notation), new ReadoutRun.Text(" of span"))
            : Readout.Of($"{held.Type.Title}  ·  Span {Readout.Length(span)}");
        Handle placed = crown with {
            Baseline = Some<Func<Scalar, ScalarPoint>>(Baseline),
            Follows = follows,
            Graduations = Graduation.Linear(state.Units),
        };
        Option<Property<ArchState, double>> width = ArchGuides.Feet.Rev().Find(foot => state.Holds(foot.Span) || state.Holds(foot.Heading)).Map(static foot => foot.Span);
        Widget grid = Field(state, state.Of(width.IfNone(ArchGuides.Span)), rise, factor);
        Widget datums = new WidgetPart(new Primitive.Path(face.PointAt(-0.75d * span, 0d), face.PointAt(0.75d * span, 0d)),
                new Primitive.Label(Readout.Length(span), face.Origin) {
                    Places = [new LabelPlace(new Vector2d(0d, -19d))], Priority = 21, Most = 56d,
                }) { Style = s_line with { Opacity = Some<Scalar>(0.68d) } }
            + new WidgetPart(new Primitive.Path(face.PointAt(-0.72d * span, height), face.PointAt(0.72d * span, height))) {
                Style = s_line with {
                    Stroke = Some<WidgetPaint>(new WidgetPaint.Ramp(caught, [new GradientStop(0d, Ink), new GradientStop(1d, Caught)])),
                    Opacity = Some<Scalar>(0.78d),
                },
            }
            + new WidgetPart(new Primitive.Path(face.PointAt(0d, -0.16d * span), face.PointAt(0d, height + 0.23d * span))) {
                Style = s_line with { Width = Some<Scalar>(1.15d), Opacity = Some<Scalar>(0.8d) },
            }
            + new WidgetPart(new Primitive.Path(new Point3d(10d, 0d, 0d), new Point3d(10d, 10d, 0d), new Point3d(0d, 10d, 0d))) {
                Frame = new PartFrame.Sized(face), Style = s_line with { Opacity = Some<Scalar>(0.72d) }, Shown = Some(height > 20d * unit),
            };
        Widget levels = held.Type.Focus.IsNone && state.Document.Views.ActiveView is { } active ? Levels(held, scale, rise, active, factor) : Widget.Empty;
        Widget setting = SettingOutOf(arch);
        Seq<WidgetPart> targets = levels.Parts.Filter(static part => part.Input is PartInput.Choose).Strict();
        Scalar preview = targets.Fold((Scalar)0d, static (any, part) => any.Max(part.In(WidgetStyleState.Hover)));
        Widget drawing = datums + levels + new Widget(setting.Parts.Map(part => part with { Shown = Some((1d - preview) * part.Shown.IfNone(1d)) }));
        Seq<Handle> pulls = held.Reach.IsSome && !arch.Shape.Profile.Foiled && held.Type.Focus.IsNone
            ? Centers(arch, rise, scale, unit).Map(pin => pin with { Follows = follows }) + Radii(state, scale, unit)
            : [];
        Scalar approach = targets.Fold(near.Max(crown.Grip.In(WidgetStyleState.Hover)), static (any, part) => any.Max(new Scalar.Proximity(part) < 96d));
        Scalar reached = pulls.Fold(approach, static (any, pull) => any.Max(new Scalar.Proximity(pull.Grip) < 40d));
        Scalar engaged = state.Holds(ArchGuides.Rise) || held.Draft.IsSome ? 1d : state.Held ? 0d : reached;
        Scalar visible = engaged * (span > 105d * unit);
        Scalar field = width.IsSome || state.Holds(ArchGuides.Stilt) ? 1d : visible;
        return [
            placed with { Beside = placed.Beside.Add(center) + grid.Parts.Map(part => part with { Shown = Some(field) }) + drawing.Parts.Map(part => part with {
                Shown = Some(visible * part.Shown.IfNone(1d)),
            }).Strict() },
            .. pulls.Map(pull => {
                Scalar shown = visible * (span >= 125d * unit) * (1d - preview);
                return pull.While(shown) with { Beside = pull.Beside.Map(part => part with { Shown = Some(shown * part.Shown.IfNone(1d)) }) };
            }),
        ];
    }

    private static Widget Field(WidgetState<ArchState> state, Bound<double> width, Bound<double> rise, double factor) {
        Arch arch = state.Value.Arch;
        double span = arch.Length;
        double margin = 0.2d * span;
        double top = arch.Shape.Profile.Rise * span + arch.Ring.Map(static ring => ring.Crown + ring.KeyProjection).IfNone(0d) + margin;
        double extent = span / 2d + margin;
        Rhino.Geometry.Plane plane = arch.Facing with { Origin = arch.Deep(state.Value.Depth / 2d) * arch.Facing.Origin };
        double sign = double.CopySign(1d, arch.Rise);
        Seq<Graduation> divisions = Graduation.Linear(state.Units);
        Primitive.Ruler Lines(Rail rail, Interval across)
            => new(rail, divisions) {
                Facing = new RulerFacing.In(plane) { Grid = Some((across, 0.75d, 320d, 252d)) },
                Spacing = 56d, TickSpacing = 12d, Labeled = false, Ends = false,
            };
        Primitive.Path horizontal = new(plane.PointAt(-extent, 0d), plane.PointAt(extent, 0d));
        Primitive.Path vertical = new(plane.PointAt(0d, -arch.Stilt), plane.PointAt(0d, top));
        (Bound<double> height, Rail upright) = state.Holds(ArchGuides.Stilt)
            ? (state.Of(ArchGuides.Stilt), new Rail(vertical, 0d, arch.Stilt + top))
            : (rise, new Rail(vertical, -sign * arch.Stilt / factor, sign * top / factor));
        return new WidgetPart(
            Lines(new Rail(horizontal, -margin, span + margin), new Interval(-arch.Stilt, top)) with { SnapTo = Some<Bound>(width) },
            Lines(upright, new Interval(-extent, extent)) with { SnapTo = Some<Bound>(height) }) {
            Style = s_line with {
                Stroke = Wash(Ink, 0.4d, 0.36d),
                Ink = Wash(Ink, 0.14d, 0.12d),
                Width = Some<Scalar>(1.08d),
                Opacity = Some<Scalar>(state.Held ? 1d : 0.9d),
            },
        };
    }

    // --- [LEVELS]

    private static Widget Levels(ArchState held, Scale scale, Bound<double> rise, RhinoView view, double factor) {
        Arch arch = held.Arch;
        double span = arch.Length;
        double current = double.Abs(held.Rise);
        double dpi = view.DisplayPipeline.DpiScale;
        RhinoViewport viewport = view.ActiveViewport;
        Seq<(Landmark Mark, Point3d Left, Point2d Screen)> marks = toSeq(scale.Landmarks
            .Where(mark => mark.Name.Length > 0 && mark.At >= scale.Low && mark.At <= scale.High && (mark.At - current) * factor < 0.55d * span)
            .OrderBy(static mark => mark.Of.IsSome).ThenBy(mark => double.Abs(mark.At - current)))
            .Map(mark => (Mark: mark, Left: arch.Facing.PointAt(-0.68d * span, mark.At * factor)))
            .Map(row => (row.Mark, row.Left, Screen: viewport.WorldToClient(row.Left))).Strict();
        Seq<Landmark> labels = marks.Map((row, index) =>
                row.Screen.Y >= 34d * dpi && row.Screen.Y < viewport.Size.Height - 32d * dpi
                && marks.Take(index).ForAll(prior => prior.Screen.DistanceTo(row.Screen) > 18d * dpi) ? Some(row.Mark) : None)
            .Somes().Take(5).Strict();
        return Monoid.combine(marks.Map((row, index) => {
            Landmark mark = row.Mark;
            bool named = labels.Exists(mark.Equals);
            if (!named && mark.Of.IsNone)
                return Widget.Empty;

            double height = mark.At * factor;
            double signed = double.CopySign(mark.At, held.Rise);
            Point3d left = row.Left;
            Point3d right = arch.Facing.PointAt(0.62d * span, height);
            Point3d apex = arch.Facing.PointAt(0d, height);
            Scalar caught = rise.Is(signed);
            Option<Arch> other = held.Other(mark);
            WidgetStyle style = s_line with {
                PickboxRadius = 5d,
                FontSize = Some<Scalar>(12d),
                Opacity = Some<Scalar>(other.IsSome ? 0.9d : 0.83d),
                States = HashMap(
                    (WidgetStyleState.Hover, new WidgetStyle { Ink = Some<WidgetPaint>(Mint), Opacity = Some<Scalar>(1d), Weight = Font.FontWeight.Semibold }),
                    (WidgetStyleState.Selected, new WidgetStyle { Ink = Some<WidgetPaint>(Caught), Opacity = Some<Scalar>(1d) })),
            };
            Readout difference = current == mark.At ? mark.Title : (current > mark.At ? "Down  " : "Up  ") + Readout.Length(double.Abs(current - mark.At));
            WidgetPart target = new(new Primitive.Label(mark.Title, Point3d.Origin) {
                Places = [new LabelPlace(new Vector2d(-8d, 0d)) { Horizontal = TextHorizontalAlignment.Right }], Priority = 40 - index, Most = 85d,
            }, new Primitive.Path(Point3d.Origin, new Point3d(0.68d * span, 0d, 0d))) {
                Frame = new PartFrame.Model(arch.Facing with { Origin = left }),
                Input = new PartInput.Choose(rise, signed), Rank = 5, Role = WidgetRole.Measure,
                Readout = Some(Readout.Length(mark.At).Sized(17.5d).Weighted(Font.FontWeight.Semibold) + "  Rise\n" + difference),
                Style = style with { Width = Some<Scalar>(0d), Stroke = WidgetStyleSheet.Tint(Ink, 0d) },
            };
            Scalar hot = named ? target.In(WidgetStyleState.Hover) : 0d;
            Widget line = new WidgetPart(new Primitive.Path(left, right)) {
                Style = s_line with {
                    Dash = (7d, 3d),
                    Opacity = Some<Scalar>(other.IsSome ? 0.6d : 0.44d),
                    Width = Some<Scalar>(other.IsSome ? 1.2d : 1d),
                },
                Shown = Some((1d - caught) * (1d - hot)),
            };
            Widget source = other.Map(neighbor => {
                Point3d from = neighbor.Top;
                Point3d toe = from.DistanceTo(left) < from.DistanceTo(right) ? left : right;
                WidgetStyle reached = s_line with {
                    Stroke = Some<WidgetPaint>(new WidgetPaint.Ramp(hot + 2d * caught, [new GradientStop(0d, Ink), new GradientStop(1d, Mint), new GradientStop(2d, Caught)])),
                    Opacity = Some<Scalar>(0.72d + 0.28d * hot.Max(caught)),
                    Width = Some<Scalar>(1.25d),
                };
                return new WidgetPart(new Primitive.Path(from, ((ScalarPoint)toe).Toward(apex, caught))) { Style = reached with { Dash = (7d, 3d) } }
                    + new WidgetPart(new Primitive.Path(from)) {
                        Role = WidgetRole.Handle, Style = reached with { Extent = Some<Scalar>(6.4d) },
                    };
            }).IfNone(Widget.Empty);
            Widget choice = named ? target : Widget.Empty;
            Option<ArchState> preview = named ? held.Risen(signed).ToOption() : None;
            return source + line + choice + preview.Map(next => {
                WidgetStyle trial = s_line with { Stroke = Some<WidgetPaint>(Mint), Width = Some<Scalar>(1.55d) };
                return new WidgetPart(new Primitive.Path(left, right),
                    new Primitive.Path(next.Arch.Shape.Profile.Line.Sampled().Map(at => (ScalarPoint)next.Arch.At(at)).Strict())) {
                    Style = trial, Shown = Some(hot),
                }
                    + new WidgetPart(new Primitive.Path(arch.Contour.Map(static at => (ScalarPoint)at).Strict()) { Closed = arch.Ring.IsSome }) {
                        Style = s_line with { Dash = (3d, 5d), Opacity = Some<Scalar>(0.6d) }, Shown = Some(hot * (1d - caught)),
                    }
                    + new WidgetPart(new Primitive.Path(apex)) {
                        Role = WidgetRole.Handle, Style = trial with { Extent = Some<Scalar>(6.8d), FontSize = Some<Scalar>(12d) }, Shown = Some(hot),
                    };
            }).IfNone(Widget.Empty);
        }));
    }

    // --- [COMPASS]

    private static Seq<Handle> Centers(Arch arch, Bound<double> rise, Scale scale, Scalar unit) {
        Seq<(double Rise, Complex Center)> samples = SettingOut.Centers(arch.Shape, scale.Rescaled(1d / arch.Length));
        if (samples.Count < 2 || !samples.Exists(sample => sample.Rise == double.Abs(arch.Shape.Rise)))
            return [];

        double low = samples[0].Rise;
        double high = samples[^1].Rise;
        double signed = double.CopySign(arch.Length, arch.Rise);
        Complex center = samples.First(sample => sample.Rise == double.Abs(arch.Shape.Rise)).Center;
        return (SettingOut.Axis(center) ? Seq(1d) : Seq(1d, -1d)).Choose(side => {
            Seq<Point3d> points = samples.Map(sample => arch.At(SettingOut.Reflect(sample.Center, side))).Strict();
            return Optional(NurbsCurve.Create(periodic: false, 1, points)).Filter(static path => path.Knots.CreateUniformKnots(1d)).Map(path => {
                Interval domain = new(low, high);
                samples.ToIterable().Iter((sample, index) => path.Knots[index] = domain.NormalizedParameterAt(sample.Rise));
                Rail rail = new(path, low * signed, high * signed) { ByLength = false };
                Vector3d tangent = path.TangentAt(domain.NormalizedParameterAt(double.Abs(arch.Shape.Rise)));
                Scalar separate = side > 0d ? 1d : double.Abs(center.Real) * arch.Length >= 8d * unit;
                Handle pin = Handles.Of(new Motion.Along(rise, rail)).Gripped(grip => grip with {
                    Rank = 1,
                    Style = s_pull,
                    Shown = Some(separate * (arch.At(center).DistanceTo(arch.Top) > 18d * unit)),
                });
                return Marked(pin with {
                    Beside = [new WidgetPart(new Primitive.Path(points.Map(static at => (ScalarPoint)at).Strict())) {
                    Style = s_line with { Width = Some<Scalar>(1.1d), Dash = (1.5d, 4d), Opacity = Some<Scalar>(0.64d) },
                    Shown = Some(separate),
                }],
                }, arch, tangent);
            });
        }).Strict();
    }

    private static Seq<Handle> Radii(WidgetState<ArchState> state, Scale scale, Scalar unit) {
        Arch arch = state.Value.Arch;
        return arch.Shape.Profile.Arcs.Map((arc, index) => (Arc: arc, Index: index)).Bind(row => {
            CircularArc arc = row.Arc;
            Complex offset = arc.End - arc.Center;
            Complex spoke = double.Abs(offset.Real) > 0.02d && double.Abs(offset.Imaginary) > 0.04d ? offset : arc.Start - arc.Center;
            return arc.Radius > 8d || double.Abs(spoke.Real) < 0.02d || double.Abs(spoke.Imaginary) < 0.025d
                ? Seq<Handle>()
                : ArchGuides.Radius(state.Value, scale, row.Index).Map(property => {
                    Bound<double> radius = state.Of(property);
                    return Seq(1d, -1d).Map(side => {
                        Point3d start = arch.At(SettingOut.Reflect(arc.Center, side));
                        Vector3d vector = arch.At(SettingOut.Reflect(arc.Center + spoke, side)) - start;
                        Vector3d along = vector / vector.Length;
                        Point3d origin = start - 0.38d * vector;
                        Rhino.Geometry.Plane plane = new(origin, along, Vector3d.CrossProduct(arch.Facing.ZAxis, along));
                        Handle pull = Handles.Along(radius, new Ray3d(origin, along)).Gripped(grip => grip with {
                            Primitives = [
                                new Primitive.Path(new Point3d(0d, -3.6d, 0d), new Point3d(0d, 3.6d, 0d)),
                                new Primitive.Path(new ScalarPoint(-0.46d * vector.Length / unit, 0d, 0d), new ScalarPoint(0.22d * vector.Length / unit, 0d, 0d)),
                            ],
                            Frame = new PartFrame.Sized(plane),
                            Rank = 2,
                            Style = s_pull with { PickboxRadius = 7d, Opacity = Some((1d - new Scalar.Proximity(grip) / 100d).Max(0.47d)) },
                            Shown = Some(vector.Length >= 54d * unit),
                        });
                        return Marked(pull, arch, along) with {
                            Follows = Readout.Of($"Rise  {Readout.Length(double.Abs(arch.Rise))}"),
                            Baseline = Some<Func<Scalar, ScalarPoint>>(at => ScalarPoint.On(plane, at, 21d * unit)),
                            Graduations = Graduation.Linear(state.Units),
                        };
                    });
                }).IfNone([]);
        }).Strict();
    }

    private static Handle Marked(Handle handle, Arch arch, Vector3d direction) {
        WidgetPart grip = handle.Grip;
        Scalar distance = new Scalar.Proximity(grip);
        bool bar = grip.Frame is PartFrame.Sized;
        Rhino.Geometry.Plane plane = new(Point3d.Origin, direction, Vector3d.CrossProduct(arch.Facing.ZAxis, direction));
        WidgetPart arrows = new(Seq(1d, -1d).Map<Primitive>(static side => new Primitive.Path(
            new Point3d(side * 7d, -2.7d, 0d), new Point3d(side * 11d, 0d, 0d), new Point3d(side * 7d, 2.7d, 0d)))) {
            Frame = new PartFrame.Sized(plane with { Origin = grip.Frame is PartFrame.Sized sized ? sized.Plane.Origin : Point3d.Origin }),
            Motions = grip.Motions, Group = Some(grip),
            Style = s_pull with { Width = Some<Scalar>(1.3d), HaloWidth = 0.9d, Opacity = Some((1d - distance / (bar ? 100d : 120d)).Max(0.53d)) },
            Shown = Some(grip.Shown.IfNone(1d) * (1d - grip.In(WidgetStyleState.Pressed)) * (bar ? distance < 40d : 1d)),
        };
        return handle with { Appearance = new HandlePaint.Paint(Mint), Beside = handle.Beside.Add(arrows) };
    }
}

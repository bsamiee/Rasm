using System.Numerics;
using Arches.Profiles;
using Rasm.Geometry;
using Rasm.RhinoCommon.Settings;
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
        Stroke = None,
        Width = Some<Scalar>(1.45d),
        PickboxRadius = 11d,
        Point = PointStyle.Square,
        Extent = Some<Scalar>(8.7d),
    };

    // --- [OPENING]

    public static Seq<Handle> Across(WidgetState<ArchState> state, Bound<double> rise, Handle crown)
        => rise.Domain switch {
            Domain<double>.Measured { Scale: var scale } => Opened(state, rise, scale, crown),
            Domain<double>.Any or Domain<double>.Offered or Domain<double>.Text or Domain<double>.File => [crown],
        };

    private static Seq<Handle> Opened(WidgetState<ArchState> state, Bound<double> rise, Scale scale, Handle crown) {
        ArchState held = state.Value;
        Arch arch = held.Arch;
        double span = arch.Length;
        double height = arch.Shape.Profile.Rise * span;
        double factor = ArchGuides.CrownRay(arch).Factor;
        Rhino.Geometry.Plane face = arch.Facing;
        Rhino.Geometry.Plane beside = arch.Span.Frame with { Origin = face.Origin };
        WidgetPart center = WidgetPart.Anchored(face.PointAt(0d, height / 2d));
        WidgetPart left = WidgetPart.Anchored(face.PointAt(-span / 2d, 0d));
        WidgetPart right = WidgetPart.Anchored(face.PointAt(span / 2d, 0d));
        WidgetPart foot = WidgetPart.Anchored(face.Origin);
        WidgetPart head = WidgetPart.Anchored(face.PointAt(0d, span));
        Scalar width = ScalarPoint.OnScreen(left).Distance(ScalarPoint.OnScreen(right));
        Scalar upright = ScalarPoint.OnScreen(foot).Distance(ScalarPoint.OnScreen(head));
        Scalar spacious = (width >= 105d) * (upright >= 56d);
        Scalar unit = new Scalar.PointAt(center);
        Scalar near = new Scalar.Proximity(center) < 31d + width * 0.34d + upright * 0.18d;
        Scalar value = rise.Number().Max(-rise.Number());
        Scalar caught = scale.Landmarks.Fold((Scalar)0d, (any, mark) => any.Max(value.Is(mark.At)));
        double edge = span / 2d + held.Ring;
        Seq<WidgetPart> sides = Seq(1d, -1d).Map(sign => new WidgetPart { Frame = new PartFrame.Facing(ScalarPoint.On(beside, sign * (edge + 71d * unit), 0d)) }).Strict();
        Scalar side = new Scalar.Taken(sides[0], sides[1]).Choose(-1d, 1d);
        Readout follows = held.Reach.IsSome
            ? Readout.Of($"{held.Type.Title}  ·  {Readout.Of(value / span, Scale.Percent.Notation)} of span")
            : Readout.Of($"{held.Type.Title}  ·  Span {Readout.Length(span)}");
        Handle placed = crown with {
            Baseline = Some<Func<Scalar, ScalarPoint>>(at => ScalarPoint.On(beside, side * (edge + 29d * unit), at * factor)),
            Follows = follows,
            Graduations = Graduation.Linear(state.Units),
        };
        Option<Property<ArchState, double>> spanEdit = ArchGuides.Feet.Rev().Find(end => state.Holds(end.Span) || state.Holds(end.Heading)).Map(static end => end.Span);
        Widget grid = Field(state, state.Of(spanEdit.IfNone(ArchGuides.Span)), rise, factor);
        Widget datums = new WidgetPart(new Primitive.Path(face.PointAt(-0.75d * span, 0d), face.PointAt(0.75d * span, 0d))) {
            Style = s_line with { Opacity = Some<Scalar>(0.53d) },
        }
            + new WidgetPart(new Primitive.Label(Readout.Length(span), face.Origin) {
                Places = [new LabelPlace(new Vector2d(0d, 19d)), new LabelPlace(new Vector2d(0d, -19d)) { Cost = 3d }], Priority = 21, Most = 56d,
            }) { Role = WidgetRole.Measure, Style = new WidgetStyle { Reveal = WidgetReveal.Always } }
            + new WidgetPart(new Primitive.Path(face.PointAt(-0.72d * span, height), face.PointAt(0.72d * span, height))) {
                Style = s_line with {
                    Stroke = Some<WidgetPaint>(new WidgetPaint.Ramp(caught, [new GradientStop(0d, Ink), new GradientStop(1d, Caught)])),
                    Opacity = Some<Scalar>(0.78d),
                },
            }
            + new WidgetPart(new Primitive.Path(face.PointAt(0d, -0.16d * span), face.PointAt(0d, height + 0.23d * span))) {
                Style = s_line with { Opacity = Some<Scalar>(0.56d) },
            }
            + new WidgetPart(new Primitive.Path(new Point3d(10d, 0d, 0d), new Point3d(10d, 10d, 0d), new Point3d(0d, 10d, 0d))) {
                Frame = new PartFrame.Sized(face), Style = s_line with { Opacity = Some<Scalar>(0.72d) }, Shown = Some(height > 20d * unit),
            };
        Widget levels = held.Type.Focus.IsNone ? Levels(held, scale, rise, factor) : Widget.Empty;
        Seq<WidgetPart> targets = levels.Parts.Filter(static part => part.Input is PartInput.Choose).Strict();
        Scalar preview = targets.Fold((Scalar)0d, static (any, part) => any.Max(part.In(WidgetStyleState.Hover)));
        Widget drawing = datums + levels + SettingOutOf(arch).While(1d - preview);
        Seq<Handle> pulls = held.Reach.IsSome && !arch.Shape.Profile.Foiled && held.Type.Focus.IsNone
            ? CompassPulls(state, rise, scale, unit, follows)
            : [];
        Scalar approach = targets.Fold(near.Max(crown.Grip.In(WidgetStyleState.Hover)), static (any, part) => any.Max(new Scalar.Proximity(part) < 96d));
        Scalar reached = pulls.Fold(approach, static (any, pull) => any.Max(new Scalar.Proximity(pull.Grip) < 40d));
        Scalar engaged = state.Holds(ArchGuides.Rise) || held.Draft.IsSome ? 1d : state.Held ? 0d : reached;
        Scalar visible = engaged * spacious;
        Scalar field = spanEdit.IsSome || state.Holds(ArchGuides.Stilt) ? spacious : visible;
        Scalar settable = visible * (width >= 125d) * (1d - preview);
        return [
            placed with { Beside = placed.Beside + Seq(center, left, right, foot, head) + sides + grid.While(field).Parts + drawing.While(visible).Parts },
            .. pulls.Map(pull => pull.While(settable)),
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
        Primitive.Ruler Lines(Rail rail, Interval across, Bound snap)
            => new(rail, divisions) {
                Facing = new RulerFacing.In(plane) { Grid = Some((across, 0.75d, 320d, 252d)) },
                Spacing = 56d, TickSpacing = 12d, Labeled = false, Ends = false, SnapTo = Some(snap),
            };
        Primitive.Path horizontal = new(plane.PointAt(-extent, 0d), plane.PointAt(extent, 0d));
        Primitive.Path vertical = new(plane.PointAt(0d, -arch.Stilt), plane.PointAt(0d, top));
        (Bound<double> height, Rail upright) = state.Holds(ArchGuides.Stilt)
            ? (state.Of(ArchGuides.Stilt), new Rail(vertical, 0d, arch.Stilt + top))
            : (rise, new Rail(vertical, -sign * arch.Stilt / factor, sign * top / factor));
        return new WidgetPart(
            Lines(new Rail(horizontal, -margin, span + margin), new Interval(-arch.Stilt, top), width),
            Lines(upright, new Interval(-extent, extent), height)) {
            Style = s_line with {
                Stroke = Wash(Ink, 0.36d, 0.30d),
                Ink = Wash(Ink, 0.13d, 0.09d),
                Width = Some<Scalar>(1d),
                Opacity = Some<Scalar>(state.Held ? 1d : 0.82d),
            },
        };
    }

    // --- [LEVELS]

    private static Widget Levels(ArchState held, Scale scale, Bound<double> rise, double factor) {
        double current = double.Abs(held.Rise);
        Seq<Landmark> marks = toSeq(scale.Landmarks
            .Where(mark => mark.Name.Length > 0 && mark.At >= scale.Low && mark.At <= scale.High && (mark.At - current) * factor < 0.55d * held.Span)
            .OrderBy(static mark => mark.Of.IsSome).ThenBy(mark => double.Abs(mark.At - current))).Strict();
        Seq<Landmark> named = marks.Take(5).Strict();
        return Monoid.combine(marks.Map((mark, index) => Level(held, rise, factor, mark, index, named.Exists(mark.Equals))));
    }

    private static Widget Level(ArchState held, Bound<double> rise, double factor, Landmark mark, int index, bool named) {
        Arch arch = held.Arch;
        double span = arch.Length;
        double current = double.Abs(held.Rise);
        double height = mark.At * factor;
        double signed = double.CopySign(mark.At, held.Rise);
        Point3d left = arch.Facing.PointAt(-0.68d * span, height);
        Point3d right = arch.Facing.PointAt(0.62d * span, height);
        Point3d apex = arch.Facing.PointAt(0d, height);
        Scalar caught = rise.Is(signed);
        Option<Arch> other = held.Other(mark);
        WidgetStyle style = s_line with {
            PickboxRadius = 8d,
            FontSize = Some<Scalar>(12d),
            Opacity = Some<Scalar>(other.IsSome ? 0.9d : 0.83d),
            Fill = Wash(new ColorBinding.Inherit(new ThemeKey.Ground(), []), 0.54d, 0.48d),
            Inset = new Vector2d(5d, 2.5d),
            States = HashMap(
                (WidgetStyleState.Hover, new WidgetStyle { Ink = Some<WidgetPaint>(Mint), Opacity = Some<Scalar>(1d), Weight = Font.FontWeight.Medium }),
                (WidgetStyleState.Selected, new WidgetStyle { Ink = Some<WidgetPaint>(Caught), Opacity = Some<Scalar>(1d), Weight = Font.FontWeight.Semibold })),
        };
        Readout difference = current == mark.At ? mark.Title : (current > mark.At ? "Down " : "Up ") + Readout.Length(double.Abs(current - mark.At));
        WidgetPart target = new(new Primitive.Label(mark.Title, Point3d.Origin) {
            Places = [
                new LabelPlace(new Vector2d(-8d, 0d)) { Horizontal = TextHorizontalAlignment.Right },
                new LabelPlace(new Vector2d(-8d, -12d)) { Horizontal = TextHorizontalAlignment.Right, Cost = 13d },
                new LabelPlace(new Vector2d(-8d, 12d)) { Horizontal = TextHorizontalAlignment.Right, Cost = 14d },
            ],
            Priority = 40 - index, Most = 26d,
        }, new Primitive.Path(Point3d.Origin, new Point3d(0.68d * span, 0d, 0d))) {
            Frame = new PartFrame.Model(arch.Facing with { Origin = left }),
            Input = new PartInput.Choose(rise, signed), Rank = 5, Role = WidgetRole.Label,
            Readout = Some(Readout.Of($"Rise {Readout.Length(mark.At).Weighted(Font.FontWeight.Semibold)}\n{difference}")),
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
                Stroke = Some<WidgetPaint>(new WidgetPaint.Ramp(hot.Max(2d * caught), [new GradientStop(0d, Ink), new GradientStop(1d, Mint), new GradientStop(2d, Caught)])),
                Opacity = Some(0.72d + 0.28d * hot.Max(caught)),
                Width = Some<Scalar>(1.25d),
            };
            return new WidgetPart(new Primitive.Path(from, ((ScalarPoint)toe).Toward(apex, caught))) { Style = reached with { Dash = (7d, 3d) } }
                + new WidgetPart(new Primitive.Path(from)) {
                    Role = WidgetRole.Handle, Style = reached with { Point = PointStyle.Circle, Extent = Some<Scalar>(6.4d), Width = Some<Scalar>(1.2d) },
                };
        }).IfNone(Widget.Empty);
        WidgetStyle trial = s_line with { Stroke = Some<WidgetPaint>(Mint), Width = Some<Scalar>(1.55d) };
        Widget preview = (named ? held.Risen(signed).ToOption() : None).Map(next =>
            new WidgetPart(new Primitive.Path(left, right),
                new Primitive.Path(next.Arch.Shape.Profile.Line.Sampled().Map(at => (ScalarPoint)next.Arch.At(at)).Strict())) {
                Style = trial, Shown = Some(hot),
            }
            + new WidgetPart(new Primitive.Path(arch.Contour.Map(static at => (ScalarPoint)at).Strict()) { Closed = arch.Ring.IsSome }) {
                Style = s_line with { Dash = (3d, 5d), Opacity = Some<Scalar>(0.6d) }, Shown = Some(hot * (1d - caught)),
            }
            + new WidgetPart(new Primitive.Path(apex)) {
                Role = WidgetRole.Handle, Style = trial with { Point = PointStyle.Circle, Extent = Some<Scalar>(6.8d) }, Shown = Some(hot),
            }).IfNone(Widget.Empty);
        return named || other.IsSome ? source + line + (named ? (Widget)target : Widget.Empty) + preview : Widget.Empty;
    }

    // --- [COMPASS]

    private static Seq<Handle> CompassPulls(WidgetState<ArchState> state, Bound<double> rise, Scale scale, Scalar unit, Readout follows) {
        HashMap<Complex, ColorBinding> paints = CompassPaints(state.Value.Arch.Shape.Profile.Arcs);
        return Centers(state.Value.Arch, rise, scale, unit, paints).Map(pin => pin with { Follows = follows }) + Radii(state, scale, unit, paints);
    }

    private static Seq<Handle> Centers(Arch arch, Bound<double> rise, Scale scale, Scalar unit, HashMap<Complex, ColorBinding> paints) {
        Seq<(double Rise, Complex Center)> samples = SettingOut.Centers(arch.Shape, scale.Rescaled(1d / arch.Length));
        return samples.Map(static (sample, index) => (Sample: sample, Index: index))
            .Find(row => row.Sample.Rise == double.Abs(arch.Shape.Rise))
            .Filter(_ => samples.Count > 1)
            .ToSeq()
            .Bind(current => (SettingOut.Axis(current.Sample.Center) ? Seq(1d) : Seq(1d, -1d)).Choose(side =>
                Pinned(arch, rise, unit, samples, current, side, paints.Find(current.Sample.Center).IfNone(Mint))))
            .Strict();
    }

    private static Option<Handle> Pinned(Arch arch, Bound<double> rise, Scalar unit, Seq<(double Rise, Complex Center)> samples,
        ((double Rise, Complex Center) Sample, int Index) current, double side, ColorBinding ink) {
        double signed = double.CopySign(arch.Length, arch.Rise);
        Seq<Point3d> points = samples.Map(sample => arch.At(SettingOut.Reflect(sample.Center, side))).Strict();
        Vector3d tangent = points[int.Min(current.Index + 1, points.Count - 1)] - points[int.Max(current.Index - 1, 0)];
        Scalar separate = side > 0d ? 1d : double.Abs(current.Sample.Center.Real) * arch.Length >= 8d * unit;
        return Rail.Through(samples.Zip(points).Map(row => (row.First.Rise * signed, row.Second)).Strict()).Map(rail => Marked(
            Handles.Of(new Motion.Along(rise, rail)).Gripped(grip => grip with {
                Rank = 1,
                Style = s_pull,
                Shown = Some(separate * (arch.At(current.Sample.Center).DistanceTo(arch.Top) > 18d * unit)),
            }) with {
                Beside = [new WidgetPart(new Primitive.Path(points.Map(static at => (ScalarPoint)at).Strict())) {
                    Style = s_line with { Stroke = Some<WidgetPaint>(ink), Width = Some<Scalar>(1.1d), Dash = (1.5d, 4d), Opacity = Some<Scalar>(0.64d) },
                    Shown = Some(separate),
                }],
            }, arch, tangent, ink));
    }

    private static Seq<Handle> Radii(WidgetState<ArchState> state, Scale scale, Scalar unit, HashMap<Complex, ColorBinding> paints) {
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
                        return Marked(pull, arch, along, paints.Find(arc.Center).IfNone(Mint)) with {
                            Follows = Readout.Of($"Rise  {Readout.Length(double.Abs(arch.Rise))}"),
                            Baseline = Some<Func<Scalar, ScalarPoint>>(at => ScalarPoint.On(plane, at, 21d * unit)),
                            Graduations = Graduation.Linear(state.Units),
                        };
                    });
                }).IfNone([]);
        }).Strict();
    }

    private static Handle Marked(Handle handle, Arch arch, Vector3d direction, ColorBinding ink) {
        WidgetPart grip = handle.Grip;
        Scalar distance = new Scalar.Proximity(grip);
        bool bar = grip.Frame is PartFrame.Sized;
        Rhino.Geometry.Plane plane = new(Point3d.Origin, direction, Vector3d.CrossProduct(arch.Facing.ZAxis, direction));
        WidgetPart arrows = new(Seq(1d, -1d).Map<Primitive>(static side => new Primitive.Path(
            new Point3d(side * 7d, -2.7d, 0d), new Point3d(side * 11d, 0d, 0d), new Point3d(side * 7d, 2.7d, 0d)))) {
            Frame = new PartFrame.Sized(plane with { Origin = grip.Frame is PartFrame.Sized sized ? sized.Plane.Origin : Point3d.Origin }),
            Style = s_pull with {
                Stroke = Some<WidgetPaint>(ink),
                Width = Some<Scalar>(1.3d),
                HaloWidth = 0.9d,
                Opacity = Some((1d - distance / (bar ? 100d : 120d)).Max(0.53d)),
            },
            Shown = Some((1d - grip.In(WidgetStyleState.Pressed)) * (bar ? distance < 40d : 1d)),
        };
        return handle.Adorned(arrows) with { Appearance = new HandlePaint.Paint(ink) };
    }
}

using System.Numerics;
using System.Runtime.CompilerServices;
using Arches.Commands;
using Arches.Viewport.Controls;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using Rasm.Geometry.Curves;
using Rasm.Masonry.Arches;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Interaction;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Interfaces;
using Rhino.Display;
using Rhino.DocObjects;
using static Arches.Viewport.Drawing.GuideDrawing;

namespace Arches.Viewport.Drawing;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Construction {
    private static readonly ConditionalWeakTable<Arch, Lazy<(double Extent, double Top)>> s_extents = [];
    private static readonly ConditionalWeakTable<Arch, Widget> s_settingOut = [];
    private static readonly ICache<(ArchShape Shape, Scale Rise), Seq<(double Rise, Complex Center)>> s_centers =
        new ConcurrentLruBuilder<(ArchShape, Scale), Seq<(double, Complex)>>().WithCapacity(64).WithAtomicGetOrAdd().Build();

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

    public static Seq<Handle> Across(WidgetState<ArchState> state, Bound<double> rise, Handle crown, Option<DraftingAids> aids)
        => rise.Domain switch {
            Domain<double>.Measured { Scale: var scale } => Opened(state, rise, scale, crown, aids),
            Domain<double>.Any or Domain<double>.Offered or Domain<double>.Text or Domain<double>.File => [crown],
        };

    private static Seq<Handle> Opened(WidgetState<ArchState> state, Bound<double> rise, Scale scale, Handle crown, Option<DraftingAids> aids) {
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
        ArchIncrements increments = held.Increments;
        Scalar width = ScalarPoint.OnScreen(left).Distance(ScalarPoint.OnScreen(right));
        Scalar upright = ScalarPoint.OnScreen(foot).Distance(ScalarPoint.OnScreen(head));
        Scalar spacious = (width >= 105d) * (upright >= 56d);
        Scalar unit = new Scalar.PointAt(center);
        Scalar near = new Scalar.Proximity(center) < 31d + width * 0.34d + upright * 0.18d;
        Scalar value = rise.Number().Max(-rise.Number());
        Scalar caught = scale.Landmarks.Fold((Scalar)0d, (any, mark) => any.Max(value.Is(mark.At)));
        (double edge, double top) = s_extents.GetValue(arch, static geometry => new(() => Extent(geometry))).Value;
        double margin = 0.18d * span;
        double extent = edge + margin;
        double heightLimit = top + margin;
        Seq<WidgetPart> sides = Seq(1d, -1d).Map(sign => new WidgetPart { Frame = new PartFrame.Facing(ScalarPoint.On(beside, sign * (edge + 71d * unit), 0d)) }).Strict();
        Scalar side = new Scalar.Taken(sides[0], sides[1]).Choose(-1d, 1d);
        Readout profile = ((Readout)(held.Type.Title + "\n")).Weighted(Font.FontWeight.Semibold);
        Readout proportions = held.Reach.IsSome ? Readout.Of($"{Readout.Of(value / span, Scale.Percent.Notation)} of span")
            : Readout.Of($"Span {Readout.Length(span)}");
        Option<Line> plumb = aids.Bind(grid => grid.Lattice(arch.Span.Frame.YAxis));
        Scalar free = Scalar.Held(KeyModifiers.Option).Max(increments.Enabled || plumb.IsSome ? 0d : 1d - Scalar.Held(KeyModifiers.Shift));
        Readout mode = plumb.Map(line => Readout.Of($"Grid {Readout.Length(line.Length)}")).IfNone(() =>
            increments.PartsOfSpan ? "Parts of span" : "Document increments");
        Readout precision = ((Readout)"Free").Shown(free) + mode.Shown(1d - free);
        Readout follows = state.Held ? proportions + " · " + precision
            : crown.Grip.Click.IsSome ? proportions + " · Click for profiles" : proportions;
        Handle placed = crown.Gripped(grip => grip with { Readout = grip.Readout.Map(readout => profile + readout) }) with {
            Baseline = Some<Func<Scalar, ScalarPoint>>(at => ScalarPoint.On(beside, side * (edge + 29d * unit), at * factor)),
            Follows = follows,
        };
        Option<(Property<ArchState, double> Span, double Anchor)> spanEdit = ArchParameters.Feet.Map(static (end, index) => (end.Span, end.Heading, Anchor: 0.5d * index))
            .Rev().Find(end => state.Holds(end.Span) || state.Holds(end.Heading)).Map(static end => (end.Span, end.Anchor));
        (Property<ArchState, double> spanProperty, double anchor) = spanEdit.IfNone(() => held.Draft.Exists(static draft => draft.Centered)
            ? (ArchParameters.BothFeet, 0.5d) : (ArchParameters.Span, 0d));
        Widget grid = Field(state, state.Of(spanProperty), held.Turned ? 1d - anchor : anchor, rise, factor, extent, heightLimit, aids, increments);
        Widget datums = new WidgetPart(new Primitive.Path(face.PointAt(-extent, 0d), face.PointAt(extent, 0d))) {
            Style = s_line with { Opacity = Some<Scalar>(0.53d) },
        }
            + new WidgetPart(new Primitive.Label(Readout.Length(span), face.Origin) {
                Places = [new LabelPlace(new Vector2d(0d, 17d)) { Vertical = TextVerticalAlignment.Bottom }, .. LabelPlace.Beside], Priority = 21, Most = 56d,
            }) { Role = WidgetRole.Measure, Style = new WidgetStyle { Reveal = WidgetReveal.Always } }
            + new WidgetPart(new Primitive.Path(face.PointAt(-extent, height), face.PointAt(extent, height))) {
                Style = s_line with {
                    Stroke = Some<WidgetPaint>(new WidgetPaint.Ramp(caught, [new GradientStop(0d, Ink), new GradientStop(1d, Caught)])),
                    Opacity = Some<Scalar>(0.78d),
                },
            }
            + new WidgetPart(new Primitive.Path(face.PointAt(0d, -arch.Stilt), face.PointAt(0d, heightLimit))) {
                Style = s_line with { Opacity = Some<Scalar>(0.56d) },
            }
            + new WidgetPart(new Primitive.Path(new Point3d(10d, 0d, 0d), new Point3d(10d, 10d, 0d), new Point3d(0d, 10d, 0d))) {
                Frame = new PartFrame.Sized(face), Style = s_line with { Opacity = Some<Scalar>(0.72d) }, Shown = Some(height > 20d * unit),
            };
        Widget levels = !held.Type.HasSkewback ? Levels(held, scale, rise) : Widget.Empty;
        Seq<WidgetPart> targets = levels.Parts.Filter(static part => part.Input is PartInput.Choose).Strict();
        Scalar preview = targets.Fold((Scalar)0d, static (any, part) => any.Max(new Scalar.StateWeight(part, WidgetStyleState.Hover, WidgetStyleState.Focused)));
        Widget drawing = datums + levels + s_settingOut.GetValue(arch, SettingOutOf).While(1d - preview);
        Seq<Handle> pulls = held.Reach.IsSome && !arch.Shape.Profile.Foiled && !held.Type.HasSkewback
            ? CompassPulls(state, rise, scale, unit, follows)
            : [];
        Scalar approach = targets.Fold(near.Max(crown.Grip.In(WidgetStyleState.Hover)), static (any, part) => any.Max(new Scalar.Proximity(part) < 96d));
        Scalar reached = pulls.Fold(approach, static (any, pull) => any.Max(new Scalar.Proximity(pull.Grip) < 40d));
        Scalar engaged = state.Holds(ArchParameters.Rise) || held.Draft.IsSome ? 1d : state.Held ? 0d : reached;
        Scalar visible = engaged * spacious;
        Scalar field = spanEdit.IsSome || state.Holds(ArchParameters.Stilt) ? spacious : visible;
        Scalar settable = visible * (width >= 125d) * (1d - preview);
        return [
            placed with { Beside = placed.Beside + Seq(center, left, right, foot, head) + sides + grid.While(field).Parts + drawing.While(visible).Parts },
            .. pulls.Map(pull => pull.While(settable)),
        ];
    }

    private static (double Extent, double Top) Extent(Arch arch) {
        Rhino.Geometry.Plane face = arch.Facing;
        Transform toElevation = Transform.PlaneToPlane(face, Rhino.Geometry.Plane.WorldXY);
        BoundingBox contour = new(arch.Contour, toElevation);
        return (double.Max(double.Abs(contour.Min.X), double.Abs(contour.Max.X)), contour.Max.Y);
    }

    private static Widget Field(WidgetState<ArchState> state, Bound<double> width, double anchor, Bound<double> rise, double factor, double extent, double top,
        Option<DraftingAids> aids, ArchIncrements increments) {
        Arch arch = state.Value.Arch;
        double span = arch.Length;
        Rhino.Geometry.Plane plane = arch.Facing;
        double sign = double.CopySign(1d, arch.Rise);
        Seq<Graduation> divisions = increments.Lengths(state.Units, span);
        Primitive.Ruler Lines(Primitive.Path path, Point3d start, Point3d zero, Vector3d dir, double pace, double length, Interval across, Bound snap) {
            Option<Line> lattice = aids.Bind(visible => visible.Lattice(dir));
            double offset = lattice.Match(line => line.ClosestParameter(start) * line.Length * pace, () => (start - zero) * dir * pace);
            Rail rail = new(path, offset, offset + pace * length);
            Seq<Graduation> ticks = lattice.Map(line => {
                double step = line.Length * double.Abs(pace);
                double reach = 2d * (extent + top);
                return step > 0d && step <= reach ? ArchIncrements.Dyadic(step, 0, double.ILogB(reach) - double.ILogB(step))
                    .Filter(tick => tick.Step <= reach) : [];
            }).IfNone(divisions);
            return new(rail, ticks) {
                Facing = new RulerFacing.In(plane) { Grid = Some((across, 0.75d, 320d, 252d)) },
                Spacing = 56d, TickSpacing = 12d, Labeled = false, Ends = false, SnapTo = lattice.IsNone ? Some(snap) : None,
            };
        }

        Primitive.Ruler Across(double from, double to, double zero, double pace) {
            bool reverse = from > to;
            Point3d start = plane.PointAt(from, 0d);
            return Lines(new Primitive.Path(start, plane.PointAt(to, 0d)), start, plane.PointAt(zero, 0d), plane.XAxis * (reverse ? -1d : 1d),
                double.Abs(pace), double.Abs(to - from), reverse ? new Interval(-top, arch.Stilt) : new Interval(-arch.Stilt, top), width);
        }

        Seq<Primitive> spanGrid = anchor switch {
            0d => [Across(-extent, extent, -span / 2d, 1d)],
            1d => [Across(extent, -extent, span / 2d, -1d)],
            _ => [Across(0d, extent, 0d, 2d), Across(0d, -extent, 0d, -2d)],
        };
        Point3d floor = plane.PointAt(0d, -arch.Stilt);
        Primitive.Path vertical = new(floor, plane.PointAt(0d, top));
        bool ground = state.Holds(ArchParameters.Stilt);
        Primitive.Ruler upright = Lines(vertical, floor, ground ? floor : plane.Origin, plane.YAxis, ground ? 1d : sign / factor,
            arch.Stilt + top, new Interval(-extent, extent), ground ? state.Of(ArchParameters.Stilt) : rise);
        return new WidgetPart(spanGrid.Add(upright)) {
            Style = s_line with {
                Stroke = Wash(Ink, 0.30d, 0.26d),
                Ink = Wash(Ink, 0.11d, 0.08d),
                Width = Some<Scalar>(1d),
                Opacity = Some<Scalar>(state.Held ? 1d : 0.82d),
            },
        };
    }

    // --- [LEVELS]

    private static Widget Levels(ArchState held, Scale scale, Bound<double> rise) {
        double current = double.Abs(held.Rise);
        double factor = ArchGuides.CrownRay(held.Arch).Factor;
        Seq<(Landmark Mark, int Index)> marks = toSeq(scale.Landmarks
            .Map(static (mark, index) => (Mark: mark, Index: index))
            .Where(row => row.Mark.Name.Length > 0 && double.Abs(row.Mark.At - current) * factor < 0.55d * held.Span)
            .OrderBy(row => double.Abs(row.Mark.At - current)).ThenBy(static row => row.Mark.Of.IsSome).DistinctBy(static row => row.Mark.At)).Strict();
        return Monoid.combine(marks.Map((row, rank) => (row.Mark, row.Index, Rank: rank))
            .Filter(row => row.Rank < 4 || held.Other(row.Mark).IsSome)
            .Map(row => Level(held, rise, row.Mark, row.Index, row.Rank)));
    }

    private static Widget Level(ArchState held, Bound<double> rise, Landmark mark, int index, int rank) {
        Arch arch = held.Arch;
        double span = arch.Length;
        double current = double.Abs(held.Rise);
        double signed = double.CopySign(mark.At, held.Rise);
        bool named = rank < 4;
        Option<Arch> proposed = held.Risen(signed).ToOption().Map(static next => next.Arch);
        return proposed.Map(next => LevelAt(next, (next.Top - arch.Facing.Origin) * arch.Up)).IfNone(Widget.Empty);

        Widget LevelAt(Arch next, double height) {
            Point3d left = arch.Facing.PointAt(-0.68d * span, height);
            Point3d right = arch.Facing.PointAt(0.62d * span, height);
            Point3d apex = next.Top;
            Scalar caught = rise.Is(signed);
            Option<Arch> other = held.Other(mark);
            WidgetStyle style = s_line with {
                PickboxRadius = 8d,
                FontSize = Some<Scalar>(12d),
                Opacity = Some<Scalar>(other.IsSome ? 0.9d : 0.83d),
                Fill = Wash(Ground, 0.54d, 0.48d),
                Inset = new Vector2d(5d, 2.5d),
                States = HashMap(
                    (WidgetStyleState.Hover, new WidgetStyle { Ink = Some<WidgetPaint>(Active), Opacity = Some<Scalar>(1d), Weight = Font.FontWeight.Medium }),
                    (WidgetStyleState.Selected, new WidgetStyle { Ink = Some<WidgetPaint>(Caught), Opacity = Some<Scalar>(1d), Weight = Font.FontWeight.Semibold })),
            };
            Readout difference = current == mark.At ? mark.Title : (current > mark.At ? "Down " : "Up ") + Readout.Length(double.Abs(current - mark.At));
            WidgetPart target = new(new Primitive.Label(mark.Title, Point3d.Origin) {
                Places = [
                    new LabelPlace(new Vector2d(-8d, 0d)) { Horizontal = TextHorizontalAlignment.Right },
                    new LabelPlace(new Vector2d(-8d, -12d)) { Horizontal = TextHorizontalAlignment.Right, Cost = 13d },
                    new LabelPlace(new Vector2d(-8d, 12d)) { Horizontal = TextHorizontalAlignment.Right, Cost = 14d },
                ],
                Priority = 40 - rank, Most = 26d,
            }, new Primitive.Path(Point3d.Origin, new Point3d(0.68d * span, 0d, 0d))) {
                Frame = new PartFrame.Model(arch.Facing with { Origin = left }),
                Input = new PartInput.Choose(rise, signed), Rank = 5, Role = WidgetRole.Label,
                HoverInstance = mark.Of.IfNone(() => new Key.Ordinal((uint)index)).Under(new Key.Named(nameof(Levels))).Under(rise.Key),
                Readout = Some(Readout.Of($"Rise {Readout.Length(mark.At).Weighted(Font.FontWeight.Semibold)}\n{difference}")),
                Style = style with { Width = Some<Scalar>(0d), Stroke = WidgetStyleSheet.Tint(Ink, 0d) },
            };
            Scalar hot = named ? target.In(WidgetStyleState.Hover).Max(target.In(WidgetStyleState.Focused)) : 0d;
            Scalar reveal = named ? new Scalar.StateWeight(target, WidgetStyleState.Hover, WidgetStyleState.Focused) : 0d;
            Widget line = new WidgetPart(new Primitive.Path(left, right)) {
                Style = s_line with {
                    Dash = DashPattern.Of(7d, 3d),
                    Opacity = Some<Scalar>(other.IsSome ? 0.6d : 0.44d),
                    Width = Some<Scalar>(other.IsSome ? 1.2d : 1d),
                },
                Shown = Some((1d - caught) * (1d - hot)),
            };
            Widget source = other.Map(neighbor => {
                Point3d from = neighbor.Top;
                Point3d toe = from.DistanceTo(left) < from.DistanceTo(right) ? left : right;
                WidgetStyle reached = s_line with {
                    Stroke = Some<WidgetPaint>(new WidgetPaint.Ramp(hot + caught * (2d - hot), [new GradientStop(0d, Ink), new GradientStop(1d, Active), new GradientStop(2d, Caught)])),
                    Opacity = Some(0.72d + 0.28d * hot.Max(caught)),
                    Width = Some<Scalar>(1.25d),
                };
                return new WidgetPart(new Primitive.Path(from, ((ScalarPoint)toe).Toward(apex, caught))) { Style = reached with { Dash = DashPattern.Of(7d, 3d) } }
                    + new WidgetPart(new Primitive.Path(from)) {
                        Role = WidgetRole.Handle, Style = reached with { Point = PointStyle.Circle, Extent = Some<Scalar>(6.4d), Width = Some<Scalar>(1.2d) },
                    };
            }).IfNone(Widget.Empty);
            WidgetStyle trial = s_line with { Stroke = Some<WidgetPaint>(Active), Width = Some<Scalar>(1.55d), Opacity = Some(reveal) };
            Widget preview = named ?
                (new WidgetPart(new Primitive.Path(left, right)) { Style = trial } + ArchPreview.Contour(next, trial)).While(reveal)
                + ArchPreview.Contour(arch, s_line with { Dash = DashPattern.Of(3d, 5d), Opacity = Some<Scalar>(0.6d) }).While(hot * (1d - caught))
                + new WidgetPart(new Primitive.Path(apex)) {
                    Role = WidgetRole.Handle, Style = trial with { Point = PointStyle.Circle, Extent = Some<Scalar>(6.8d) }, Shown = Some(reveal),
                } : Widget.Empty;
            return named || other.IsSome ? source + line + (named ? (Widget)target : Widget.Empty) + preview : Widget.Empty;
        }
    }

    // --- [COMPASS]

    private static Seq<Handle> CompassPulls(WidgetState<ArchState> state, Bound<double> rise, Scale scale, Scalar unit, Readout follows) {
        Func<Complex, ColorBinding> paint = CompassPaints(state.Value.Arch.Shape.Profile.Arcs);
        return Centers(state.Value.Arch, rise, scale, unit, paint).Map(pin => pin with { Follows = follows }) + Radii(state, scale, unit, paint);
    }

    private static Seq<Handle> Centers(Arch arch, Bound<double> rise, Scale scale, Scalar unit, Func<Complex, ColorBinding> paint) {
        Seq<(double Rise, Complex Center)> samples = s_centers.GetOrAdd((arch.Shape, scale.Rescaled(1d / arch.Length)),
            static key => SettingOut.Centers(key.Shape, new RiseRange(key.Rise.Low.At, key.Rise.High.At) {
                Proportions = key.Rise.Landmarks.Map(static mark => (mark.At, mark.Name)).Strict(),
            }));
        return samples.Map(static (sample, index) => (Sample: sample, Index: index))
            .Find(row => row.Sample.Rise == double.Abs(arch.Shape.Rise))
            .Filter(_ => samples.Count > 1)
            .ToSeq()
            .Bind(current => (OnAxis(current.Sample.Center) ? Seq(1d) : Seq(1d, -1d)).Choose(side =>
                Pinned(arch, rise, unit, samples, current, side, paint(current.Sample.Center))))
            .Strict();
    }

    private static Option<Handle> Pinned(Arch arch, Bound<double> rise, Scalar unit, Seq<(double Rise, Complex Center)> samples,
        ((double Rise, Complex Center) Sample, int Index) current, double side, ColorBinding ink) {
        double signed = double.CopySign(arch.Length, arch.Rise);
        Seq<Point3d> points = samples.Map(sample => arch.At(Reflect(sample.Center, side))).Strict();
        Vector3d tangent = points[int.Min(current.Index + 1, points.Count - 1)] - points[int.Max(current.Index - 1, 0)];
        Scalar separate = side > 0d ? 1d : double.Abs(current.Sample.Center.Real) * arch.Length >= 8d * unit;
        return Rail.Through(samples.Zip(points).Map(row => (row.First.Rise * signed, row.Second)).Strict()).Map(rail => Marked(
            Handles.Of(new Motion.Along(rise, rail)).Gripped(grip => grip with {
                Rank = 1,
                Style = s_pull,
                Shown = Some(separate * (arch.At(current.Sample.Center).DistanceTo(arch.Top) > 18d * unit)),
            }) with {
                Beside = [new WidgetPart(new Primitive.Path(points.Map(static at => (ScalarPoint)at).Strict())) {
                    Style = s_line with { Stroke = Some<WidgetPaint>(ink), Width = Some<Scalar>(1.1d), Dash = DashPattern.Of(1.5d, 4d), Opacity = Some<Scalar>(0.64d) },
                    Shown = Some(separate),
                }],
            }, arch, tangent, ink));
    }

    private static Seq<Handle> Radii(WidgetState<ArchState> state, Scale scale, Scalar unit, Func<Complex, ColorBinding> paint) {
        Arch arch = state.Value.Arch;
        return arch.Shape.Profile.Arcs.Map((arc, index) => (Arc: arc, Index: index)).Bind(row => {
            CircularArc arc = row.Arc;
            Complex offset = arc.End - arc.Center;
            Complex spoke = double.Abs(offset.Real) > 0.02d && double.Abs(offset.Imaginary) > 0.04d ? offset : arc.Start - arc.Center;
            return arc.Radius > 8d || double.Abs(spoke.Real) < 0.02d || double.Abs(spoke.Imaginary) < 0.025d
                ? Seq<Handle>()
                : ArchParameters.Radius(state.Value, scale, row.Index).Map(property => {
                    Bound<double> radius = state.Of(property);
                    return Seq(1d, -1d).Map(side => {
                        Point3d start = arch.At(Reflect(arc.Center, side));
                        Vector3d vector = arch.At(Reflect(arc.Center + spoke, side)) - start;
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
                        return Marked(pull, arch, along, paint(arc.Center)) with {
                            Follows = Readout.Of($"Rise  {Readout.Length(double.Abs(arch.Rise))}"),
                            Baseline = Some<Func<Scalar, ScalarPoint>>(at => ScalarPoint.On(plane, at, 21d * unit)),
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

using System.Numerics;
using System.Runtime.CompilerServices;
using Arches.Placement;
using Arches.Viewport.Controls;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Geometry.Curves;
using Rasm.Masonry;
using Rasm.RhinoCommon.Documents.Settings;
using Rasm.RhinoCommon.PlugIns.Input;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Interactions;
using Rasm.Skia.Input;
using Rhino.Display;
using Rhino.DocObjects;
using static Arches.Viewport.Drawing.GuideDrawing;

namespace Arches.Viewport.Drawing;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Construction {
    private static readonly ConditionalWeakTable<Arch, Widget> s_settingOut = [];
    private static readonly ICache<(ArchShape Shape, Scale Rise), Seq<(double Rise, Complex Center)>> s_centers =
        new ConcurrentLruBuilder<(ArchShape, Scale), Seq<(double, Complex)>>().WithCapacity(64).WithAtomicGetOrAdd().Build();

    private static readonly WidgetStyle s_line = new WidgetStyle {
        Ink = Some<WidgetPaint>(Ink), HaloWidth = 0d, Reveal = WidgetReveal.Always, InactiveOpacity = 1d, InactiveWidth = 1d,
    }.Stroked(Ink, 1.05d);

    private static readonly WidgetStyle s_pull = s_line with {
        Stroke = None,
        Width = Some<Scalar>(1.45d),
        PickboxRadius = 11d,
        Point = PointStyle.Square,
        Extent = Some<Scalar>(8.7d),
    };

    // --- [OPENING]

    public static Seq<Handle> Across(WidgetState<ArchState> state, Bound<double> rise, Handle crown, Option<DraftingAids> aids)
        => rise.Domain is Domain<double>.Measured { Scale: var scale } ? Opened(state, rise, scale, crown, aids) : [crown];

    private static Seq<Handle> Opened(WidgetState<ArchState> state, Bound<double> rise, Scale scale, Handle crown, Option<DraftingAids> aids) {
        ArchState held = state.Value;
        Arch arch = held.Arch;
        double span = arch.Length;
        double height = arch.Shape.Profile.Rise * span;
        double factor = ArchParts.Climb(arch);
        Rhino.Geometry.Plane face = arch.Facing;
        Rhino.Geometry.Plane beside = arch.Span.Frame with { Origin = face.Origin };
        WidgetPart center = WidgetPart.Anchored(face.PointAt(0d, height / 2d));
        WidgetPart left = WidgetPart.Anchored(arch.Foot(left: true));
        WidgetPart right = WidgetPart.Anchored(arch.Foot(left: false));
        WidgetPart foot = WidgetPart.Anchored(face.Origin);
        WidgetPart head = WidgetPart.Anchored(face.PointAt(0d, span));
        ArchSnap increments = held.Snap;
        Scalar width = ScalarPoint.OnScreen(left).Distance(ScalarPoint.OnScreen(right));
        Scalar upright = ScalarPoint.OnScreen(foot).Distance(ScalarPoint.OnScreen(head));
        Scalar spacious = (width >= 105d) * (upright >= 56d);
        Scalar unit = center.PointLength();
        Scalar near = center.PointerDistance() < 31d + width * 0.34d + upright * 0.18d;
        Scalar value = rise.Number().Max(-rise.Number());
        Scalar caught = scale.Detents.Fold((Scalar)0d, (any, mark) => any.Max(value.Is(mark.At)));
        BoundingBox contour = new(arch.Contour, Transform.PlaneToPlane(face, Rhino.Geometry.Plane.WorldXY));
        double edge = double.Max(double.Abs(contour.Min.X), double.Abs(contour.Max.X));
        (double extent, double heightLimit) = (edge + 0.18d * span, contour.Max.Y + 0.18d * span);
        Seq<WidgetPart> sides = Seq(1d, -1d).Map(sign => new WidgetPart { Frame = new PartFrame.Facing(ScalarPoint.On(beside, sign * (edge + 71d * unit), 0d)) }).Strict();
        Scalar side = sides[0].GivesWayTo(sides[1]).Choose(-1d, 1d);
        Readout profile = ((Readout)(held.Title + "\n")).Weighted(Font.FontWeight.Semibold);
        Readout proportions = held.Reach.IsSome ? Readout.Of($"{Readout.Of(value / span, Scale.Percent.Notation)} of span")
            : Readout.Of($"Span {Readout.Length(span)}");
        Option<Line> plumb = aids.Bind(grid => grid.Lattice(arch.Span.Frame.YAxis));
        Scalar free = Scalar.Held(KeyModifiers.Option).Max(increments.Enabled || plumb.IsSome ? 0d : 1d - Scalar.Held(KeyModifiers.Shift));
        Readout mode = plumb.Map(line => Readout.Of($"Grid {Readout.Length(line.Length)}")).IfNone(() =>
            increments.SnapSize is SnapSize.Span ? "Parts of span" : "Steps of the document");
        Readout precision = ((Readout)"Free").Shown(free) + mode.Shown(1d - free);
        Readout follows = state.Held ? proportions + " · " + precision
            : crown.Grip.Click.IsSome ? proportions + " · " + "Click for shapes" : proportions;
        Handle placed = crown.Gripped(grip => grip with { Readout = grip.Readout.Map(readout => profile + readout) })
            .RuledAlong(at => ScalarPoint.On(beside, side * (edge + 29d * unit), at * factor)) with { Follows = follows };
        Option<(Property<ArchState, double> Span, double Anchor)> spanEdit = ArchParameters.Feet.Map(static (end, index) => (end.Span, end.Heading, Anchor: 0.5d * index))
            .Rev().Find(end => state.Holds(end.Span) || state.Holds(end.Heading)).Map(static end => (end.Span, end.Anchor));
        (Property<ArchState, double> spanProperty, double anchor) = spanEdit.IfNone(() => held.Draft.Exists(static draft => draft.Centered)
            ? (ArchParameters.BothFeet, 0.5d) : (ArchParameters.Span, 0d));
        Widget grid = Field(state, state.Of(spanProperty), held.Turned ? 1d - anchor : anchor, rise, factor, extent, heightLimit, aids, increments);
        Widget datums = new(
            Trace(new Primitive.Path(face.PointAt(-extent, -extent * arch.Shape.Slope), face.PointAt(extent, extent * arch.Shape.Slope)), s_line.Faded(0.53d)),
            new WidgetPart(new Primitive.Label(Readout.Length(span), face.Origin) {
                Places = [new LabelPlace(new Vector2d(0d, 17d)) { Vertical = TextVerticalAlignment.Bottom }, .. LabelPlace.Beside], Priority = 21, Most = 56d,
            }) { Role = WidgetRole.Measure, Style = new WidgetStyle { Reveal = WidgetReveal.Always } },
            Trace(new Primitive.Path(face.PointAt(-extent, height), face.PointAt(extent, height)), s_line.Faded(0.78d) with { Stroke = Between(caught, Ink, Caught) }),
            Trace(new Primitive.Path(face.PointAt(0d, -arch.Springing), face.PointAt(0d, heightLimit)), s_line.Faded(0.56d)),
            Trace(new Primitive.Path(new Point3d(10d, 0d, 0d), new Point3d(10d, 10d, 0d), new Point3d(0d, 10d, 0d)), s_line.Faded(0.72d)) with {
                Frame = new PartFrame.Sized(face),
                Shown = Some(height > 20d * unit),
            });
        Widget levels = !held.Type.HasSkewback ? Levels(held, scale, rise) : Widget.Empty;
        Seq<WidgetPart> targets = levels.Parts.Filter(static part => part.Input is PartInput.Choose).Strict();
        Scalar preview = targets.Fold((Scalar)0d, static (any, part) => any.Max(part.Eased(WidgetStyleState.Hover, WidgetStyleState.Focused)));
        Widget drawing = datums + levels + s_settingOut.GetValue(arch, SettingOutOf).While(1d - preview);
        Seq<Handle> pulls = held.Reach.IsSome && arch.Ramp is 0d && !arch.Shape.Profile.Foiled && !held.Type.HasSkewback
            ? CompassPulls(state, rise, scale, unit, follows)
            : [];
        Scalar approach = targets.Fold(near.Max(crown.Grip.In(WidgetStyleState.Hover)), static (any, part) => any.Max(part.PointerDistance() < 96d));
        Scalar reached = pulls.Fold(approach, static (any, pull) => any.Max(pull.Grip.PointerDistance() < 40d));
        Scalar engaged = state.Holds(ArchParameters.Rise) || held.Draft.IsSome ? 1d : state.Held ? 0d : reached;
        Scalar visible = engaged * spacious;
        Scalar field = spanEdit.IsSome || state.Holds(ArchParameters.Stilt) ? spacious : visible;
        Scalar settable = visible * (width >= 125d) * (1d - preview);
        return [
            placed with { Beside = placed.Beside + Seq(center, left, right, foot, head) + sides + grid.While(field).Parts + drawing.While(visible).Parts },
            .. pulls.Map(pull => pull.While(settable)),
        ];
    }

    internal static Widget Courses(ArchState state) {
        Arch arch = state.Arch;
        Point3d middle = arch.Span.Frame.Origin;
        Vector3d width = 0.65d * arch.Length * arch.Span.Frame.XAxis;
        return Monoid.combine(state.CourseMarks.Filter(height => double.Abs(height - arch.Springing) <= arch.Length + double.Abs(arch.Ramp))
            .Map(height => {
                Point3d at = middle + arch.Up * height;
                bool met = double.Min(double.Abs(height - arch.Stilt), double.Abs(height - arch.Stilt - double.Abs(arch.Ramp))) <= ArchProfile.Tolerance * arch.Length;
                return (Widget)Trace(new Primitive.Path(at - width, at + width), met ? s_line.Stroked(Caught, 1.6d) : s_line.Faded(0.34d) with { Dash = Broken });
            }));
    }

    private static Widget Field(WidgetState<ArchState> state, Bound<double> width, double anchor, Bound<double> rise, double factor, double extent, double top,
        Option<DraftingAids> aids, ArchSnap increments) {
        Arch arch = state.Value.Arch;
        double span = arch.Length;
        Rhino.Geometry.Plane plane = arch.Facing;
        double sign = double.CopySign(1d, arch.Rise);
        Seq<Graduation> divisions = increments.Lengths(state.Units, span);
        Primitive.Ruler Lines(Primitive.Path path, Point3d start, Point3d zero, Vector3d dir, double pace, double length, Interval across, Bound snap) {
            Option<Line> lattice = aids.Bind(visible => visible.Lattice(dir));
            double offset = lattice.Match(line => line.ClosestParameter(start) * line.Length * pace, () => (start - zero) * dir * pace);
            Track track = new(path, offset, offset + pace * length);
            Seq<Graduation> ticks = lattice.Map(line => {
                double step = line.Length * double.Abs(pace);
                double reach = 2d * (extent + top);
                return step > 0d && step <= reach ? Graduation.Dyadic(step, 0, double.ILogB(reach) - double.ILogB(step), Scale.Length.Notation)
                    .Filter(tick => tick.Step <= reach) : [];
            }).IfNone(divisions);
            return new(track, ticks) {
                Facing = RulerFacing.In(plane) with { Grid = Some((across, 0.75d, 320d, 252d)) },
                Spacing = 56d, TickSpacing = 12d, Labeled = false, Ends = false, SnapTo = lattice.IsNone ? Some(snap) : None,
            };
        }

        Primitive.Ruler Across(double from, double to, double zero, double pace) {
            bool reverse = from > to;
            Point3d start = plane.PointAt(from, 0d);
            return Lines(new Primitive.Path(start, plane.PointAt(to, 0d)), start, plane.PointAt(zero, 0d), plane.XAxis * (reverse ? -1d : 1d),
                double.Abs(pace), double.Abs(to - from), reverse ? new Interval(-top, arch.Springing) : new Interval(-arch.Springing, top), width);
        }

        Seq<Primitive> spanGrid = anchor switch {
            0d => [Across(-extent, extent, -span / 2d, 1d)],
            1d => [Across(extent, -extent, span / 2d, -1d)],
            _ => [Across(0d, extent, 0d, 2d), Across(0d, -extent, 0d, -2d)],
        };
        Point3d floor = plane.PointAt(0d, -arch.Springing);
        Primitive.Path vertical = new(floor, plane.PointAt(0d, top));
        bool ground = state.Holds(ArchParameters.Stilt);
        Primitive.Ruler upright = Lines(vertical, floor, ground ? floor : plane.Origin, plane.YAxis, ground ? 1d : sign / factor,
            arch.Springing + top, new Interval(-extent, extent), ground ? state.Of(ArchParameters.Stilt) : rise);
        return new WidgetPart(spanGrid.Add(upright)) {
            Style = s_line.Faded(state.Held ? 1d : 0.82d) with { Stroke = Wash(Ink, 0.30d, 0.26d), Ink = Wash(Ink, 0.11d, 0.08d), Width = Some<Scalar>(1d) },
        };
    }

    // --- [LEVELS]

    private static Widget Levels(ArchState held, Scale scale, Bound<double> rise) {
        double current = double.Abs(held.Rise);
        double factor = ArchParts.Climb(held.Arch);
        return Monoid.combine(toSeq(scale.Detents.Map(static (mark, index) => (Mark: mark, Index: index))
                .Where(row => row.Mark.Name.Length > 0 && double.Abs(row.Mark.At - current) * factor < 0.55d * held.Span)
                .OrderBy(row => double.Abs(row.Mark.At - current)).ThenBy(static row => row.Mark.Of.IsSome).DistinctBy(static row => row.Mark.At))
            .Map((row, rank) => rank < 4 || held.Other(row.Mark).IsSome ? Level(held, rise, row.Mark, row.Index, rank) : Widget.Empty));
    }

    private static Widget Level(ArchState held, Bound<double> rise, Detent mark, int index, int rank) {
        Arch arch = held.Arch;
        double span = arch.Length;
        double current = double.Abs(held.Rise);
        double signed = double.CopySign(mark.At, held.Rise);
        bool named = rank < 4;
        Option<Arch> other = held.Other(mark);
        return held.Risen(signed).ToOption().Map(next => LevelAt(next.Arch, (next.Arch.Top - arch.Facing.Origin) * arch.Up)).IfNone(Widget.Empty);

        Widget LevelAt(Arch next, double height) {
            Point3d left = arch.Facing.PointAt(-0.68d * span, height);
            Point3d right = arch.Facing.PointAt(0.62d * span, height);
            Point3d apex = next.Top;
            Scalar caught = rise.Is(signed);
            Readout moved = Readout.Length(double.Abs(current - mark.At));
            Readout difference = current == mark.At ? mark.Title : current > mark.At ? Readout.Of($"Down {moved}") : Readout.Of($"Up {moved}");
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
                Style = s_line.Faded(other.IsSome ? 0.9d : 0.83d) with {
                    Width = Some<Scalar>(0d),
                    Stroke = WidgetStyleSheet.Tint(Ink, 0d),
                    PickboxRadius = 8d,
                    FontSize = Some<Scalar>(12d),
                    Fill = Wash(Ground, 0.54d, 0.48d),
                    Inset = new Vector2d(5d, 2.5d),
                    States = HashMap(
                        (WidgetStyleState.Hover, new WidgetStyle { Ink = Some<WidgetPaint>(Active), Weight = Font.FontWeight.Medium }.Faded(1d)),
                        (WidgetStyleState.Selected, new WidgetStyle { Ink = Some<WidgetPaint>(Caught), Weight = Font.FontWeight.Semibold }.Faded(1d))),
                },
            };
            Scalar hot = named ? target.In(WidgetStyleState.Hover).Max(target.In(WidgetStyleState.Focused)) : 0d;
            Scalar reveal = named ? target.Eased(WidgetStyleState.Hover, WidgetStyleState.Focused) : 0d;
            WidgetPart line = Trace(new Primitive.Path(left, right), s_line.Faded(other.IsSome ? 0.6d : 0.44d) with { Dash = DashPattern.Of(7d, 3d), Width = Some<Scalar>(other.IsSome ? 1.2d : 1d) })
                .While((1d - caught) * (1d - hot));
            Widget source = other.Map(neighbor => {
                Point3d from = neighbor.Top;
                Point3d toe = from.DistanceTo(left) < from.DistanceTo(right) ? left : right;
                WidgetStyle reached = s_line.Faded(0.72d + 0.28d * hot.Max(caught)) with { Stroke = Between(hot + caught * (2d - hot), Ink, Active, Caught), Width = Some<Scalar>(1.25d) };
                return new Widget(Trace(new Primitive.Path(from, ((ScalarPoint)toe).Toward(apex, caught)), reached with { Dash = DashPattern.Of(7d, 3d) }),
                    Ringed(from, reached with { Width = Some<Scalar>(1.2d) }, 6.4d));
            }).IfNone(Widget.Empty);
            WidgetStyle trial = s_line.Stroked(Active, 1.55d).Faded(reveal);
            return source + line + (named
                ? target + (Trace(new Primitive.Path(left, right), trial) + ArchPreview.Contour(next, trial)).While(reveal)
                    + ArchPreview.Contour(arch, s_line.Faded(0.6d) with { Dash = DashPattern.Of(3d, 5d) }).While(hot * (1d - caught))
                    + Ringed(apex, trial, 6.8d).While(reveal)
                : Widget.Empty);
        }

        static WidgetPart Ringed(Point3d at, WidgetStyle style, double extent)
            => new(new Primitive.Path(at)) { Role = WidgetRole.Handle, Style = style with { Point = PointStyle.Circle, Extent = Some<Scalar>(extent) } };
    }

    // --- [COMPASS]

    private static Seq<Handle> CompassPulls(WidgetState<ArchState> state, Bound<double> rise, Scale scale, Scalar unit, Readout follows) {
        Func<Complex, ColorBinding> paint = CompassPaints(state.Value.Arch.Shape.Profile.Arcs);
        return Centers(state.Value.Arch, rise, scale, unit, paint).Map(pin => pin with { Follows = follows }) + Radii(state, scale, unit, paint);
    }

    private static Seq<Handle> Centers(Arch arch, Bound<double> rise, Scale scale, Scalar unit, Func<Complex, ColorBinding> paint) {
        Seq<(double Rise, Complex Center)> samples = s_centers.GetOrAdd((arch.Shape, scale.Rescaled(1d / arch.Length)),
            static key => key.Shape.Centers(new RiseRange(key.Rise.Low.At, key.Rise.High.At) {
                Proportions = key.Rise.Detents.Map(static mark => new ArchName(mark.Name, mark.At)).Strict(),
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
        return Track.Through(samples.Zip(points).Map(row => (row.First.Rise * signed, row.Second)).Strict()).Map(track => Marked(
            Handles.Of(new PartMotion.Along(rise, track)).Gripped(grip => grip with {
                Rank = 1,
                Style = s_pull,
                Shown = Some(separate * (arch.At(current.Sample.Center).DistanceTo(arch.Top) > 18d * unit)),
            }) with {
                Beside = [Trace(Path(points), s_line.Stroked(ink, 1.1d).Faded(0.64d) with { Dash = DashPattern.Of(1.5d, 4d) }).While(separate)],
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
                            Style = s_pull with { PickboxRadius = 7d, Opacity = Some((1d - grip.PointerDistance() / 100d).Max(0.47d)) },
                            Shown = Some(vector.Length >= 54d * unit),
                        });
                        return Marked(pull, arch, along, paint(arc.Center)).RuledAlong(at => ScalarPoint.On(plane, at, 21d * unit)) with {
                            Follows = Readout.Of($"Rise  {Readout.Length(double.Abs(arch.Rise))}"),
                        };
                    });
                }).IfNone([]);
        }).Strict();
    }

    private static Handle Marked(Handle handle, Arch arch, Vector3d direction, ColorBinding ink) {
        WidgetPart grip = handle.Grip;
        Scalar distance = grip.PointerDistance();
        bool bar = grip.Frame is PartFrame.Sized;
        Rhino.Geometry.Plane plane = new(Point3d.Origin, direction, Vector3d.CrossProduct(arch.Facing.ZAxis, direction));
        WidgetPart arrows = new(Seq(1d, -1d).Map<Primitive>(static side => new Primitive.Path(
            new Point3d(side * 7d, -2.7d, 0d), new Point3d(side * 11d, 0d, 0d), new Point3d(side * 7d, 2.7d, 0d)))) {
            Frame = new PartFrame.Sized(plane with { Origin = grip.Frame is PartFrame.Sized sized ? sized.Plane.Origin : Point3d.Origin }),
            Style = s_pull.Stroked(ink, 1.3d).Faded((1d - distance / (bar ? 100d : 120d)).Max(0.53d)) with { HaloWidth = 0.9d },
            Shown = Some((1d - grip.In(WidgetStyleState.Pressed)) * (bar ? distance < 40d : 1d)),
        };
        return handle.Adorned(arrows) with { Paint = Some<WidgetPaint>(ink) };
    }
}

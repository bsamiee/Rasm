using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.UI;
using Rhino;
using Rhino.Commands;
using Rhino.DocObjects;
using Rhino.Input;
using Rhino.Input.Custom;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Input;

// --- [TYPES] ---------------------------------------------------------------------------

[Flags]
public enum LineVariations { None = 0, BothSides = 1, MidPoint = 1 << 1, All = BothSides | MidPoint }

public enum CurvePointKind { Control, Interpolated }

public enum SpiralKind { Spiral, Helix }

public enum ArcMode {
    Default = (int)rhino_arc_mode.@default,
    CenterStartEnd = (int)rhino_arc_mode.center_start_end,
    CenterStartAngle = (int)rhino_arc_mode.center_start_angle,
    StartMidEnd = (int)rhino_arc_mode.start_mid_end,
    StartEndMid = (int)rhino_arc_mode.start_end_mid,
    StartEndDirection = (int)rhino_arc_mode.start_end_dir,
    StartDirectionEnd = (int)rhino_arc_mode.start_dir_end,
    StartEndRadius = (int)rhino_arc_mode.start_end_radius,
    TangentTangentTangent = (int)rhino_arc_mode.tan_tan_tan,
    CurveEnd = (int)rhino_arc_mode.curve_end,
    CenterMidEnd = (int)rhino_arc_mode.center_mid_end,
    CenterMidAngle = (int)rhino_arc_mode.center_mid_angle,
    StartEndHeight = (int)rhino_arc_mode.start_end_height,
}

public enum CircleMode {
    Default = (int)rhino_circle_mode.@default,
    Center = (int)rhino_circle_mode.center,
    TwoPoint = (int)rhino_circle_mode.two_point,
    ThreePoint = (int)rhino_circle_mode.three_point,
    TangentTangentRadius = (int)rhino_circle_mode.tan_tan_radius,
    TangentTangentTangent = (int)rhino_circle_mode.tan_tan_tan,
    FitPoints = (int)rhino_circle_mode.fit_points,
    AroundCurve = (int)rhino_circle_mode.around_curve,
}

// --- [MODELS] --------------------------------------------------------------------------

public sealed record MeshDensity(int Vertical, int Around) {
    public Option<(int Vertical, int Around)> Minimum { get; init; }
    public Option<int> CapStyle { get; init; }
}

public sealed record SphereDensity(GetSphere.MeshSphereStyle Style, int Vertical, int Around, int TriangleSubdivisions, int QuadSubdivisions);

public closed record Solid<TShape, TDensity> {
    public sealed record Exact(TShape Shape) : Solid<TShape, TDensity>;

    public sealed record Meshed(Either<TShape, Mesh> Shape, TDensity Density) : Solid<TShape, TDensity>;
}

public abstract record ShapeRequest<TShape> : Request<TShape> {
    internal sealed override IO<T> Ask<T>(RhinoDoc doc, Asked<T> asked, Func<TShape, IO<T>> answered)
        => asked.Closed(Got(doc, asked.Shown), shape => IO.lift(Conversions.Required(shape, subject: asked.Text)).Bind(answered));

    private protected abstract IO<(Result Result, Option<TShape> Shape)> Got(RhinoDoc doc, string prompt);

    private protected static (Result Result, Option<TShape> Shape) Acquired<T>(Result result, T? output, Func<T, TShape> shape, IDisposable? reference = null)
        => result is Result.Success && output is { } held
            ? (result, Some(shape(held)))
            : Seq(output as IDisposable, reference)
                .Choose(static owned => Optional(owned).Filter(static item => item is not CommonObject { IsDocumentControlled: true }))
                .Iter(static owned => owned.Dispose())
                .Return((result, Option<TShape>.None));
}

public sealed record LineRequest : ShapeRequest<Line> {
    public Option<GetLineMode> Mode { get; init; }
    public LineVariations Variations { get; init; } = LineVariations.All;
    public Option<Point3d> Start { get; init; }
    public Option<double> FixedLength { get; init; }
    public Option<System.Drawing.Color> FeedbackColor { get; init; }
    public Option<bool> AcceptsZeroLength { get; init; }
    public Option<string> MiddlePrompt { get; init; }
    public Option<string> EndPrompt { get; init; }

    private protected override IO<(Result Result, Option<Line> Shape)> Got(RhinoDoc doc, string prompt)
        => use(() => new GetLine { FirstPointPrompt = prompt }).Map(getter => {
            Mode.Iter(mode => getter.GetLineMode = mode);
            getter.EnableAllVariations(Variations is LineVariations.All);
            Conversions.Present(Variations is not LineVariations.All, Variations).Iter(variations => {
                getter.EnableFromBothSidesOption(variations.HasFlag(LineVariations.BothSides));
                getter.EnableFromMidPointOption(variations.HasFlag(LineVariations.MidPoint));
            });
            Start.Iter(getter.SetFirstPoint);
            FixedLength.Iter(length => getter.FixedLength = length);
            FeedbackColor.Iter(color => getter.FeedbackColor = color);
            AcceptsZeroLength.Iter(accepts => getter.AcceptZeroLengthLine = accepts);
            MiddlePrompt.Iter(text => getter.MidPointPrompt = LocalText.Of(text).Local);
            EndPrompt.Iter(text => getter.SecondPointPrompt = LocalText.Of(text).Local);
            return Acquired(getter.Get(out Line line), line, identity);
        }).Bracket();
}

public sealed record PolylineRequest : ShapeRequest<Polyline> {
    public Option<Point3d> Start { get; init; }
    public Option<int> MinimumPoints { get; init; }
    public Option<int> MaximumPoints { get; init; }
    public Seq<string> Prompts { get; init; }

    private protected override IO<(Result Result, Option<Polyline> Shape)> Got(RhinoDoc doc, string prompt)
        => use(() => new GetPolyline { FirstPointPrompt = prompt }).Map(getter => {
            Start.Iter(getter.SetFirstPoint);
            MinimumPoints.Iter(count => getter.MinPointCount = count);
            MaximumPoints.Iter(count => getter.MaxPointCount = count);
            Prompts.At(0).Iter(text => getter.SecondPointPrompt = LocalText.Of(text).Local);
            Prompts.At(1).Iter(text => getter.ThirdPointPrompt = LocalText.Of(text).Local);
            Prompts.At(2).Iter(text => getter.FourthPointPrompt = LocalText.Of(text).Local);
            return Acquired(getter.Get(out Polyline polyline), polyline, identity);
        }).Bracket();
}

public sealed record CurveRequest(CurvePointKind Kind) : ShapeRequest<(NurbsCurve Curve, Seq<Point3d> Points)> {
    public Option<int> Degree { get; init; }
    public Option<CurveKnotStyle> Knots { get; init; }
    public Option<bool> Sharp { get; init; }
    public Option<bool> SubDFriendly { get; init; }
    public Option<Vector3d> StartTangent { get; init; }
    public Option<Vector3d> EndTangent { get; init; }
    public Option<bool> ActiveLinetype { get; init; }
    public Seq<string> Prompts { get; init; }

    private protected override IO<(Result Result, Option<(NurbsCurve Curve, Seq<Point3d> Points)> Shape)> Got(RhinoDoc doc, string prompt)
        => use(() => new GetCurve { FirstPointPrompt = prompt }).Map(getter => {
            Degree.Iter(degree => getter.Degree = degree);
            Knots.Iter(knots => getter.KnotSpacing = knots);
            Sharp.Iter(sharp => getter.Sharp = sharp);
            SubDFriendly.Iter(friendly => getter.SubDFriendly = friendly);
            StartTangent.Iter(tangent => (getter.StartTangent, getter.UseStartTangent) = (tangent, true));
            EndTangent.Iter(tangent => (getter.EndTangent, getter.UseEndTangent) = (tangent, true));
            ActiveLinetype.Iter(active => getter.UseActiveLayerLinetype = active);
            Prompts.At(0).Iter(text => getter.SecondPointPrompt = LocalText.Of(text).Local);
            Prompts.At(1).Iter(text => getter.ThirdPointPrompt = LocalText.Of(text).Local);
            (Result result, NurbsCurve curve) = Kind switch {
                CurvePointKind.Control => (getter.GetControlPointCurve(out NurbsCurve controlled), controlled),
                CurvePointKind.Interpolated => (getter.GetInterpolatedCurve(out NurbsCurve interpolated), interpolated),
            };
            return Acquired(result, curve, held => (held, toSeq(getter.Points)));
        }).Bracket();
}

public sealed record SpiralRequest(SpiralKind Kind) : ShapeRequest<NurbsCurve> {
    private protected override IO<(Result Result, Option<NurbsCurve> Shape)> Got(RhinoDoc doc, string prompt)
        => IO.lift(() => Kind switch {
            SpiralKind.Spiral => Acquired(RhinoGet.GetSpiral(out NurbsCurve spiral), spiral, identity),
            SpiralKind.Helix => Acquired(RhinoGet.GetHelix(out NurbsCurve helix), helix, identity),
        });
}

public sealed record SurfaceCurveRequest(Option<Surface> Surface) : ShapeRequest<(Curve Curve, Option<ObjRef> Surface, Seq<Point2d> Parameters)> {
    private protected override IO<(Result Result, Option<(Curve Curve, Option<ObjRef> Surface, Seq<Point2d> Parameters)> Shape)> Got(RhinoDoc doc, string prompt)
        => IO.lift(() => Acquired(RhinoGet.GetInterpolatedCurveOnSurface(Surface.ValueUnsafe(), out Curve curve, out ObjRef surface, out Point2d[] parameters),
            curve, held => (held, Optional(surface), toSeq(parameters ?? [])), surface));
}

public abstract record RadialRequest<TShape> : ShapeRequest<(TShape Shape, Option<(int Degree, int PointCount)> Deformation)> {
    public Option<Point3d> First { get; init; }
    public Option<Point3d> Second { get; init; }
    public Option<Point3d> Third { get; init; }
    public Option<double> DefaultSize { get; init; }
    public Option<int> Degree { get; init; }
    public Option<int> PointCount { get; init; }
    public Option<bool> AllowDeformable { get; init; }
    public Option<bool> Deformable { get; init; }
    public Option<bool> UseActiveLayerLinetype { get; init; }
    public Option<string> RadiusPrompt { get; init; }

    private protected abstract (Result Result, TShape Shape) Stock();

    private protected abstract Fin<rhino_shape_answer> Acquire(RhinoDoc doc, string prompt, rhino_radial_request radial);

    private protected abstract TShape Shape(rhino_shape_answer answer);

    private protected sealed override IO<(Result Result, Option<(TShape Shape, Option<(int Degree, int PointCount)> Deformation)> Shape)> Got(RhinoDoc doc, string prompt)
        => IO.lift(static () => Native.Available).Bind(available => available
            ? IO.lift(() => WithRadial(radial => Acquire(doc, prompt, radial))).Map(answer => Acquired((Result)answer.result, Shape(answer),
                shape => (shape, Conversions.Present(answer.deformable, (answer.degree, answer.point_count)))))
            : this == Bare
                ? IO.lift(Stock).Map(static stock => Acquired(stock.Result, stock.Shape, static shape => (shape, Option<(int, int)>.None)))
                : IO.fail<(Result, Option<(TShape, Option<(int, int)>)>)>(Native.Unavailable));

    private protected abstract RadialRequest<TShape> Bare { get; }

    private unsafe Fin<rhino_shape_answer> WithRadial(Func<rhino_radial_request, Fin<rhino_shape_answer>> acquire) {
        Point3d first = First.IfNone(default(Point3d));
        Point3d second = Second.IfNone(default(Point3d));
        Point3d third = Third.IfNone(default(Point3d));
        double size = DefaultSize.IfNone(0d);
        int degree = Degree.IfNone(0);
        int count = PointCount.IfNone(0);
        bool allow = AllowDeformable.IfNone(noneValue: false);
        bool deformable = Deformable.IfNone(noneValue: false);
        bool linetype = UseActiveLayerLinetype.IfNone(noneValue: false);
        string? prompt = NativeShape.Text(RadiusPrompt);
        fixed (char* text = prompt) {
            return acquire(new rhino_radial_request {
                first = First.IsSome ? &first : null,
                second = Second.IsSome ? &second : null,
                third = Third.IsSome ? &third : null,
                default_size = DefaultSize.IsSome ? &size : null,
                degree = Degree.IsSome ? &degree : null,
                point_count = PointCount.IsSome ? &count : null,
                allow_deformable = AllowDeformable.IsSome ? &allow : null,
                deformable = Deformable.IsSome ? &deformable : null,
                use_active_layer_linetype = UseActiveLayerLinetype.IsSome ? &linetype : null,
                radius_prompt = NativeShape.Pinned(text, prompt),
            });
        }
    }
}

public sealed record ArcRequest : RadialRequest<Arc> {
    public Option<ArcMode> Mode { get; init; }
    public Option<Vector3d> Normal { get; init; }
    public Option<double> Angle { get; init; }
    public Option<bool> AcceptNumber { get; init; }
    public Option<string> CenterPrompt { get; init; }
    public Option<string> EndPrompt { get; init; }
    public Option<string> EndAnglePrompt { get; init; }
    public Option<string> PointOnArcPrompt { get; init; }
    public Option<string> DirectionPrompt { get; init; }

    private protected override RadialRequest<Arc> Bare => new ArcRequest();

    private protected override (Result Result, Arc Shape) Stock() => (RhinoGet.GetArc(out Arc arc), arc);

    private protected override Arc Shape(rhino_shape_answer answer) => answer.data.arc;

    private protected override unsafe Fin<rhino_shape_answer> Acquire(RhinoDoc doc, string prompt, rhino_radial_request radial) {
        Vector3d normal = Normal.IfNone(default(Vector3d));
        double angle = Angle.IfNone(0d);
        bool number = AcceptNumber.IfNone(noneValue: false);
        string? center = NativeShape.Text(CenterPrompt);
        string? end = NativeShape.Text(EndPrompt);
        string? endAngle = NativeShape.Text(EndAnglePrompt);
        string? pointOnArc = NativeShape.Text(PointOnArcPrompt);
        string? direction = NativeShape.Text(DirectionPrompt);
        fixed (char* centerText = center, endText = end, angleText = endAngle, pointText = pointOnArc, directionText = direction) {
            return NativeShape.Acquire(doc, prompt, new rhino_shape_request {
                kind = rhino_shape_getter_kind.arc,
                data = new() {
                    arc = new() {
                        radial = radial,
                        center_prompt = NativeShape.Pinned(centerText, center),
                        end_prompt = NativeShape.Pinned(endText, end),
                        end_angle_prompt = NativeShape.Pinned(angleText, endAngle),
                        point_on_arc_prompt = NativeShape.Pinned(pointText, pointOnArc),
                        direction_prompt = NativeShape.Pinned(directionText, direction),
                        normal = Normal.IsSome ? &normal : null,
                        angle = Angle.IsSome ? &angle : null,
                        accept_number = AcceptNumber.IsSome ? &number : null,
                        mode = Mode.Map(static mode => (rhino_arc_mode)mode).IfNone(rhino_arc_mode.@default),
                    },
                },
            });
        }
    }
}

public sealed record CircleRequest : RadialRequest<Circle> {
    public Option<CircleMode> Mode { get; init; }
    public Option<Plane> Plane { get; init; }
    public Option<bool> UseDiameter { get; init; }
    public Option<bool> UseDefaultSize { get; init; }
    public Option<bool> VerticalCircle { get; init; }
    public Option<bool> EnableVerticalCircle { get; init; }
    public Option<string> SecondPrompt { get; init; }
    public Option<string> ThirdPrompt { get; init; }
    public Option<string> DiameterPrompt { get; init; }

    private protected override RadialRequest<Circle> Bare => new CircleRequest();

    private protected override (Result Result, Circle Shape) Stock() => (RhinoGet.GetCircle(out Circle circle), circle);

    private protected override Circle Shape(rhino_shape_answer answer) => answer.data.circle;

    private protected override unsafe Fin<rhino_shape_answer> Acquire(RhinoDoc doc, string prompt, rhino_radial_request radial) {
        Plane plane = Plane.IfNone(default(Plane));
        bool diameterMode = UseDiameter.IfNone(noneValue: false);
        bool size = UseDefaultSize.IfNone(noneValue: false);
        bool vertical = VerticalCircle.IfNone(noneValue: false);
        bool verticalOption = EnableVerticalCircle.IfNone(noneValue: false);
        string? second = NativeShape.Text(SecondPrompt);
        string? third = NativeShape.Text(ThirdPrompt);
        string? diameter = NativeShape.Text(DiameterPrompt);
        fixed (char* secondText = second, thirdText = third, diameterText = diameter) {
            return NativeShape.Acquire(doc, prompt, new rhino_shape_request {
                kind = rhino_shape_getter_kind.circle,
                data = new() {
                    circle = new() {
                        radial = radial,
                        second_prompt = NativeShape.Pinned(secondText, second),
                        third_prompt = NativeShape.Pinned(thirdText, third),
                        diameter_prompt = NativeShape.Pinned(diameterText, diameter),
                        plane = Plane.IsSome ? &plane : null,
                        use_diameter = UseDiameter.IsSome ? &diameterMode : null,
                        use_default_size = UseDefaultSize.IsSome ? &size : null,
                        vertical_circle = VerticalCircle.IsSome ? &vertical : null,
                        enable_vertical_circle = EnableVerticalCircle.IsSome ? &verticalOption : null,
                        mode = Mode.Map(static mode => (rhino_circle_mode)mode).IfNone(rhino_circle_mode.@default),
                    },
                },
            });
        }
    }
}

public sealed record EllipseRequest : ShapeRequest<(NurbsCurve Ellipse, Point3d First, Point3d Second, bool FromFoci)> {
    public Option<bool> MarksFoci { get; init; }

    private protected override IO<(Result Result, Option<(NurbsCurve Ellipse, Point3d First, Point3d Second, bool FromFoci)> Shape)> Got(RhinoDoc doc, string prompt)
        => use(static () => new GetEllipse())
            .Map(getter => MarksFoci.Iter(marks => getter.MarkFoci = marks)
                .Return(Acquired(getter.Get(out NurbsCurve ellipse), ellipse, held => (held, getter.FirstPoint, getter.SecondPoint, getter.IsModeFromFoci))))
            .Bracket();
}

public sealed record PolygonRequest(int Sides, bool Inscribed) : ShapeRequest<(Polyline Outline, int Sides, bool Inscribed)> {
    public bool ActiveLinetype { get; init; }

    private protected override IO<(Result Result, Option<(Polyline Outline, int Sides, bool Inscribed)> Shape)> Got(RhinoDoc doc, string prompt)
        => IO.lift(() => {
            (int sides, bool inscribed) = (Sides, Inscribed);
            return Acquired(RhinoGet.GetPolygon(ActiveLinetype, ref sides, ref inscribed, out Polyline outline), outline, held => (held, sides, inscribed));
        });
}

public sealed record RectangleRequest : ShapeRequest<(Seq<Point3d> Corners, Option<(int X, int Y, Option<bool> SubDCorners)> Counts)> {
    public GetBoxMode Mode { get; init; } = GetBoxMode.All;
    public Option<Point3d> First { get; init; }
    public Seq<string> Prompts { get; init; }
    public Option<((int Minimum, int Count) X, (int Minimum, int Count) Y, Option<bool> SubDCorners)> Counts { get; init; }

    private protected override IO<(Result Result, Option<(Seq<Point3d> Corners, Option<(int X, int Y, Option<bool> SubDCorners)> Counts)> Shape)> Got(RhinoDoc doc, string prompt)
        => IO.lift(() => Counts.Match(
            Some: counts => {
                (int x, int y, bool corner) = (counts.X.Count, counts.Y.Count, counts.SubDCorners.IfNone(noneValue: false));
                Result result = counts.SubDCorners.IsSome
                    ? RhinoGet.GetRectangleWithCounts(counts.X.Minimum, ref x, counts.Y.Minimum, ref y, ref corner, out Point3d[] outline)
                    : RhinoGet.GetRectangleWithCounts(counts.X.Minimum, ref x, counts.Y.Minimum, ref y, out outline);
                return (result, Some((toSeq(outline ?? []), Some((x, y, Conversions.Present(counts.SubDCorners.IsSome, corner))))));
            },
            None: () => (RhinoGet.GetRectangle(Mode, Conversions.Unset(First), [prompt, .. Prompts.Map(static text => LocalText.Of(text).Local)], out Point3d[] corners),
                Some((toSeq(corners ?? []), Option<(int, int, Option<bool>)>.None)))));
}

public sealed record BoxRequest : ShapeRequest<(Seq<Point3d> Corners, Option<(int X, int Y, int Z)> Counts)> {
    public GetBoxMode Mode { get; init; } = GetBoxMode.All;
    public Option<Point3d> Base { get; init; }
    public Seq<string> Prompts { get; init; }
    public Option<((int Minimum, int Count) X, (int Minimum, int Count) Y, (int Minimum, int Count) Z)> Counts { get; init; }

    private protected override IO<(Result Result, Option<(Seq<Point3d> Corners, Option<(int X, int Y, int Z)> Counts)> Shape)> Got(RhinoDoc doc, string prompt)
        => IO.lift(() => Counts.Match(
            Some: counts => {
                (int x, int y, int z) = (counts.X.Count, counts.Y.Count, counts.Z.Count);
                Result result = RhinoGet.GetBoxWithCounts(counts.X.Minimum, ref x, counts.Y.Minimum, ref y, counts.Z.Minimum, ref z, out Point3d[] corners);
                return (result, Some((toSeq(corners ?? []), Some((x, y, z)))));
            },
            None: () => {
                Seq<string> prompts = Prompts.Take(2).Map(static text => LocalText.Of(text).Local).Strict();
                Result result = RhinoGet.GetBox(out Box box, Mode, Conversions.Unset(Base), prompt, Conversions.Unset(prompts.At(0)), Conversions.Unset(prompts.At(1)));
                return (result, result is Result.Success ? Some((toSeq(box.GetCorners()), Option<(int, int, int)>.None)) : None);
            }));
}

public sealed record SphereRequest : ShapeRequest<Solid<Sphere, SphereDensity>> {
    public Option<double> DefaultSize { get; init; }
    public Option<bool> InDiameterMode { get; init; }
    public Option<SphereDensity> Mesh { get; init; }

    private protected override IO<(Result Result, Option<Solid<Sphere, SphereDensity>> Shape)> Got(RhinoDoc doc, string prompt)
        => use(static () => new GetSphere()).Map(getter => {
            DefaultSize.Iter(size => getter.DefaultSize = size);
            InDiameterMode.Iter(diameter => getter.InDiameterMode = diameter);
            return Mesh.Match(
                Some: density => {
                    (GetSphere.MeshSphereStyle style, int vertical, int around, int triangles, int quads) = density;
                    return Acquired(getter.GetMesh(ref style, ref vertical, ref around, ref triangles, ref quads, out Sphere sphere), sphere,
                        held => new Solid<Sphere, SphereDensity>.Meshed(Left<Sphere, Mesh>(held), new SphereDensity(style, vertical, around, triangles, quads)));
                },
                None: () => Acquired(getter.Get(out Sphere sphere), sphere, static held => new Solid<Sphere, SphereDensity>.Exact(held)));
        }).Bracket();
}

public abstract record MeshedRequest<TShape> : ShapeRequest<Solid<TShape, MeshDensity>> {
    public Option<MeshDensity> Mesh { get; init; }

    private protected delegate Result ExactGetter<T>(out T shape);
    private protected delegate Result MeshGetter<T>(ref int vertical, ref int around, out T shape);
    private protected delegate Result CappedMeshGetter<T>(ref int vertical, ref int around, ref int cap, out T shape);

    private protected (Result Result, Option<Solid<TShape, MeshDensity>> Shape) GetSolid<TExact, TMesh>(
        ExactGetter<TExact> exact, Func<TExact, TShape> shape, MeshGetter<TMesh> meshed, Func<TMesh, Either<TShape, Mesh>> geometry, CappedMeshGetter<TMesh>? capped = null)
        => Mesh.Map(static density => (Density: density, density.Vertical, density.Around, Cap: density.CapStyle.IfNone(default(int)))).Match(
            Some: mesh => Acquired(capped is not null && mesh.Density.CapStyle.IsSome
                    ? capped(ref mesh.Vertical, ref mesh.Around, ref mesh.Cap, out TMesh output)
                    : meshed(ref mesh.Vertical, ref mesh.Around, out output),
                output, held => new Solid<TShape, MeshDensity>.Meshed(geometry(held), mesh.Density with {
                    Vertical = mesh.Vertical,
                    Around = mesh.Around,
                    CapStyle = mesh.Density.CapStyle.Map(_ => mesh.Cap),
                })),
            None: () => Acquired(exact(out TExact output), output, held => new Solid<TShape, MeshDensity>.Exact(shape(held))));
}

public sealed record EllipsoidRequest : MeshedRequest<NurbsSurface> {
    public Option<bool> MarksFoci { get; init; }
    public Option<bool> QuadCaps { get; init; }

    private protected override IO<(Result Result, Option<Solid<NurbsSurface, MeshDensity>> Shape)> Got(RhinoDoc doc, string prompt)
        => use(static () => new GetEllipsoid())
            .Map(getter => MarksFoci.Iter(marks => getter.MarkFoci = marks).Return(GetSolid<NurbsSurface, Mesh>(getter.Get, identity, QuadCaps.Match<MeshGetter<Mesh>>(
                Some: quads => (ref vertical, ref around, out shape) => getter.GetMesh(ref vertical, ref around, ref quads, out shape),
                None: () => getter.GetMesh), Right<NurbsSurface, Mesh>)))
            .Bracket();
}

public sealed record TorusRequest : MeshedRequest<Torus> {
    public Option<double> DefaultSize { get; init; }
    public Option<bool> InDiameterMode { get; init; }
    public Option<double> SecondSize { get; init; }
    public Option<bool> InSecondDiameterMode { get; init; }
    public Option<bool> FixesInnerRadius { get; init; }

    private protected override IO<(Result Result, Option<Solid<Torus, MeshDensity>> Shape)> Got(RhinoDoc doc, string prompt)
        => use(static () => new GetTorus()).Map(getter => {
            DefaultSize.Iter(size => getter.DefaultSize = size);
            InDiameterMode.Iter(diameter => getter.InDiameterMode = diameter);
            SecondSize.Iter(size => getter.SecondSize = size);
            InSecondDiameterMode.Iter(diameter => getter.InSecondDiameterMode = diameter);
            FixesInnerRadius.Iter(fixes => getter.FixInnerRadius = fixes);
            Mesh.Bind(static density => density.Minimum).Iter(least => (getter.VerticalDirectionMinimumCount, getter.AroundDirectionMinimumCount) = least);
            return GetSolid<Torus, Torus>(getter.Get, identity, getter.GetMesh, Left<Torus, Mesh>);
        }).Bracket();
}

public abstract record RoundRequest<TShape> : MeshedRequest<TShape> {
    public Option<double> DefaultSize { get; init; }
    public Option<bool> InDiameterMode { get; init; }
    public Option<double> Height { get; init; }
    public Option<bool> Cap { get; init; }
}

public sealed record ConeRequest : RoundRequest<Cone> {
    public Option<ConeConstraint> Constraint { get; init; }
    public Option<bool> BothSides { get; init; }
    public Option<bool> AllowInputAngle { get; init; }
    public Option<(double Apex, double Base)> Degrees { get; init; }

    private protected override IO<(Result Result, Option<Solid<Cone, MeshDensity>> Shape)> Got(RhinoDoc doc, string prompt)
        => use(static () => new GetCone()).Map(getter => {
            DefaultSize.Iter(size => getter.DefaultSize = size);
            InDiameterMode.Iter(diameter => getter.InDiameterMode = diameter);
            Height.Iter(height => getter.Height = height);
            Cap.Iter(cap => getter.Cap = cap);
            Mesh.Bind(static density => density.Minimum).Iter(least => (getter.VerticalDirectionMinimumCount, getter.AroundDirectionMinimumCount) = least);
            Constraint.Iter(constraint => getter.ConeConstraint = constraint);
            BothSides.Iter(both => getter.BothSides = both);
            getter.AllowInputAngle = AllowInputAngle.IfNone(Degrees.IsSome);
            Degrees.Iter(degrees => (getter.ApexAngleDegrees, getter.BaseAngleDegrees) = degrees);
            return GetSolid<Cone, Cone>(getter.Get, identity, getter.GetMesh, Left<Cone, Mesh>, getter.GetMesh);
        }).Bracket();
}

public sealed record TruncatedConeRequest : RoundRequest<Brep> {
    public Option<CylinderConstraint> Constraint { get; init; }
    public Option<double> SecondRadius { get; init; }

    private protected override IO<(Result Result, Option<Solid<Brep, MeshDensity>> Shape)> Got(RhinoDoc doc, string prompt)
        => use(static () => new GetTruncatedCone()).Map(getter => {
            DefaultSize.Iter(size => getter.DefaultSize = size);
            InDiameterMode.Iter(diameter => getter.InDiameterMode = diameter);
            Height.Iter(height => getter.Height = height);
            Cap.Iter(cap => getter.Cap = cap);
            Mesh.Bind(static density => density.Minimum).Iter(least => (getter.VerticalDirectionMinimumCount, getter.AroundDirectionMinimumCount) = least);
            Constraint.Iter(constraint => getter.CylinderConstraint = constraint);
            SecondRadius.Iter(radius => getter.SecondRadius = radius);
            return GetSolid<Brep, Mesh>(getter.Get, identity, getter.GetMesh, Right<Brep, Mesh>, getter.GetMesh);
        }).Bracket();
}

public sealed record CylinderRequest : RoundRequest<Either<Cylinder, Extrusion>> {
    public Option<CylinderConstraint> Constraint { get; init; }
    public Option<bool> BothSides { get; init; }
    public bool AsExtrusion { get; init; }

    private protected override IO<(Result Result, Option<Solid<Either<Cylinder, Extrusion>, MeshDensity>> Shape)> Got(RhinoDoc doc, string prompt)
        => IO.lift(Fault.Unless(!AsExtrusion || Mesh.IsNone, RhinoReason.Mismatched, (AsExtrusion, Mesh)))
            >> use(static () => new GetCylinder()).Map(getter => {
                DefaultSize.Iter(size => getter.DefaultSize = size);
                InDiameterMode.Iter(diameter => getter.InDiameterMode = diameter);
                Height.Iter(height => getter.Height = height);
                Cap.Iter(cap => getter.Cap = cap);
                Mesh.Bind(static density => density.Minimum).Iter(least => (getter.VerticalDirectionMinimumCount, getter.AroundDirectionMinimumCount) = least);
                Constraint.Iter(constraint => getter.CylinderConstraint = constraint);
                BothSides.Iter(both => getter.BothSidesOption = both);
                return AsExtrusion
                    ? Acquired(getter.Get(out Extrusion extrusion), extrusion,
                        static held => new Solid<Either<Cylinder, Extrusion>, MeshDensity>.Exact(Right<Cylinder, Extrusion>(held)))
                    : GetSolid<Cylinder, Cylinder>(getter.Get, Left<Cylinder, Extrusion>, getter.GetMesh,
                        static shape => Left<Either<Cylinder, Extrusion>, Mesh>(Left<Cylinder, Extrusion>(shape)), getter.GetMesh);
            }).Bracket();
}

public sealed record PlaneRequest : ShapeRequest<Plane> {
    private protected override IO<(Result Result, Option<Plane> Shape)> Got(RhinoDoc doc, string prompt) => IO.lift(static () => Acquired(RhinoGet.GetPlane(out Plane plane), plane, identity));
}

public sealed record FrameRequest(ObjectRequest Objects) : Request<Plane> {
    public Option<string> ObjectPrompt { get; init; }

    internal override IO<T> Ask<T>(RhinoDoc doc, Asked<T> asked, Func<Plane, IO<T>> answered)
        => IO.lift(() => Conversions.Present(Native.Available, unit).ToFin(Native.Unavailable))
            .Bind(_ => Objects.Ask(doc, asked with { Text = ObjectPrompt.IfNone(asked.Text) }, picked => picked switch {
                [var reference] => asked.Closed(Acquired(doc, asked, reference), answered),
                _ => IO.fail<T>(Fault.Of(RhinoReason.Mismatched, picked.Count)),
            }));

    private static unsafe IO<(Result Result, Plane Shape)> Acquired<T>(RhinoDoc doc, Asked<T> asked, ObjRef reference)
        => from geometry in Scopes.Acquired(Calls.Of(() => (GeometryBase?)reference.Face() ?? reference.Geometry()))
           from answer in IO.lift(() => NativeShape.Acquire(doc, asked.Shown, new rhino_shape_request {
               kind = rhino_shape_getter_kind.frame,
               data = new() {
                   frame = new() {
                       geometry = (void*)Interop.NativeGeometryConstPointer(geometry),
                       accept_nothing = asked.Accepts.Nothing.IsSome,
                       transparent_commands = asked.TransparentCommands,
                   },
               },
           }, reference, geometry))
           select ((Result)answer.result, answer.data.frame);
}

public sealed record DirectionRequest(Option<Point3d> Base = default) : Request<Vector3d> {
    public Option<Vector3d> Default { get; init; }
    public Option<string> SecondPrompt { get; init; }

    internal override IO<T> Ask<T>(RhinoDoc doc, Asked<T> asked, Func<Vector3d, IO<T>> answered)
        => asked.Closed(IO.lift(() => Acquired(doc, asked)).Map(static answer => ((Result)answer.result, answer.data.direction)), answered);

    private unsafe Fin<rhino_shape_answer> Acquired<T>(RhinoDoc doc, Asked<T> asked) {
        Point3d start = Base.IfNone(default(Point3d));
        Vector3d initial = Default.IfNone(default(Vector3d));
        string? second = NativeShape.Text(SecondPrompt);
        fixed (char* text = second) {
            return NativeShape.Acquire(doc, asked.Shown, new rhino_shape_request {
                kind = rhino_shape_getter_kind.direction,
                data = new() {
                    direction = new() {
                        @base = Base.IsSome ? &start : null,
                        initial = Default.IsSome ? &initial : null,
                        second_prompt = NativeShape.Pinned(text, second),
                        accept_nothing = asked.Accepts.Nothing.IsSome,
                        transparent_commands = asked.TransparentCommands,
                    },
                },
            });
        }
    }
}

public sealed record MeshPointRequest(MeshObject Mesh) : ShapeRequest<Point3d> {
    public bool AcceptsNothing { get; init; }

    private protected override IO<(Result Result, Option<Point3d> Shape)> Got(RhinoDoc doc, string prompt)
        => IO.lift(() => Acquired(RhinoGet.GetPointOnMesh(doc, Mesh, prompt, AcceptsNothing, out Point3d point), point, identity));
}

public sealed record DimensionRequest : ShapeRequest<LinearDimension> {
    private protected override IO<(Result Result, Option<LinearDimension> Shape)> Got(RhinoDoc doc, string prompt)
        => IO.lift(static () => Acquired(RhinoGet.GetLinearDimension(out LinearDimension dimension), dimension, identity));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class NativeShape {
    internal static string? Text(Option<string> prompt) => prompt.Match<string?>(static text => LocalText.Of(text).Local, static () => null);

    internal static unsafe rhino_text Pinned(char* text, string? value) => new() { units = (ushort*)text, count = (nuint)(value?.Length ?? 0) };

    internal static unsafe Fin<rhino_shape_answer> Acquire(RhinoDoc doc, string prompt, rhino_shape_request request, params ReadOnlySpan<object?> owners) {
        fixed (char* text = prompt) {
            request.prompt = Pinned(text, prompt);
            request.document = doc.RuntimeSerialNumber;
            return Native.Value<rhino_shape_answer>(request.kind, answer => {
                rhino_shape_request sent = request;
                return HostNative.rhino_shape_get(&sent, answer);
            }, owners);
        }
    }
}

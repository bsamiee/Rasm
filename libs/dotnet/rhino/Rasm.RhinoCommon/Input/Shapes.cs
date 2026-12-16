using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.UI;
using Rhino;
using Rhino.Commands;
using Rhino.DocObjects;
using Rhino.Input;
using Rhino.Input.Custom;

namespace Rasm.RhinoCommon.Input;

// --- [TYPES] ---------------------------------------------------------------------------

[Flags]
public enum LineVariations { None = 0, BothSides = 1, MidPoint = 1 << 1, All = BothSides | MidPoint }

public enum CurvePointKind { Control, Interpolated }

public enum SpiralKind { Spiral, Helix }

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ShapeSize {
    public Option<double> Default { get; init; }
    public Option<bool> Diameter { get; init; }
}

public sealed record MeshDensity(int Vertical, int Around) {
    public Option<(int Vertical, int Around)> Minimum { get; init; }
    public Option<int> CapStyle { get; init; }
}

public sealed record SphereDensity(GetSphere.MeshSphereStyle Style, int Vertical, int Around, int TriangleSubdivisions, int QuadSubdivisions);

public closed record Solid<TShape, TDensity> {
    public sealed record Exact(TShape Shape) : Solid<TShape, TDensity>;

    public sealed record Meshed(Either<TShape, Mesh> Shape, TDensity Density) : Solid<TShape, TDensity>;
}

public sealed record GridCount(int Minimum, int Count);

public sealed record RectangleCounts(GridCount X, GridCount Y) {
    public Option<bool> SubDCorners { get; init; }
}

public sealed record BoxCounts(GridCount X, GridCount Y, GridCount Z);

public sealed record RoundSolid {
    public ShapeSize Size { get; init; } = new();
    public Option<double> Height { get; init; }
    public Option<bool> Cap { get; init; }
    public Option<MeshDensity> Mesh { get; init; }
}

public abstract record ShapeRequest<TShape> : Request<TShape> {
    internal sealed override IO<T> Ask<T>(RhinoDoc doc, Asked<T> asked, Func<TShape, IO<T>> answered) => asked.Closed(Got(doc, asked.Shown), answered);

    private protected abstract IO<(Result Result, TShape Shape)> Got(RhinoDoc doc, string prompt);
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

    private protected override IO<(Result Result, Line Shape)> Got(RhinoDoc doc, string prompt)
        => use(() => new GetLine { FirstPointPrompt = prompt })
            .Bind(getter => IO.lift(() => Settings.Iter(setting => setting(getter))).Map(_ => (getter.Get(out Line line), line)));

    private Option<LineVariations> Partial => Conversions.Present(Variations is not LineVariations.All, Variations);

    private Seq<Action<GetLine>> Settings
        => [
            getter => Mode.Iter(mode => getter.GetLineMode = mode),
            getter => Conversions.Present(Variations is LineVariations.All, Variations).Iter(_ => getter.EnableAllVariations(true)),
            getter => Partial.Iter(held => getter.EnableFromBothSidesOption(held.HasFlag(LineVariations.BothSides))),
            getter => Partial.Iter(held => getter.EnableFromMidPointOption(held.HasFlag(LineVariations.MidPoint))),
            getter => Start.Iter(getter.SetFirstPoint),
            getter => FixedLength.Iter(length => getter.FixedLength = length),
            getter => FeedbackColor.Iter(color => getter.FeedbackColor = color),
            getter => AcceptsZeroLength.Iter(accepts => getter.AcceptZeroLengthLine = accepts),
            getter => MiddlePrompt.Iter(text => getter.MidPointPrompt = LocalText.Of(text).Local),
            getter => EndPrompt.Iter(text => getter.SecondPointPrompt = LocalText.Of(text).Local),
        ];
}

public sealed record PolylineRequest : ShapeRequest<Polyline> {
    public Option<Point3d> Start { get; init; }
    public Option<int> MinimumPoints { get; init; }
    public Option<int> MaximumPoints { get; init; }
    public Seq<string> Prompts { get; init; }

    private protected override IO<(Result Result, Polyline Shape)> Got(RhinoDoc doc, string prompt)
        => use(() => new GetPolyline { FirstPointPrompt = prompt })
            .Bind(getter => IO.lift(() => Settings.Iter(setting => setting(getter))).Map(_ => (getter.Get(out Polyline polyline), polyline)));

    private Seq<Action<GetPolyline>> Settings
        => [
            getter => Start.Iter(getter.SetFirstPoint),
            getter => MinimumPoints.Iter(count => getter.MinPointCount = count),
            getter => MaximumPoints.Iter(count => getter.MaxPointCount = count),
            getter => Prompts.At(0).Iter(text => getter.SecondPointPrompt = LocalText.Of(text).Local),
            getter => Prompts.At(1).Iter(text => getter.ThirdPointPrompt = LocalText.Of(text).Local),
            getter => Prompts.At(2).Iter(text => getter.FourthPointPrompt = LocalText.Of(text).Local),
        ];
}

public sealed record CurveRequest(CurvePointKind Kind) : ShapeRequest<NurbsCurve> {
    public Option<int> Degree { get; init; }
    public Option<CurveKnotStyle> Knots { get; init; }
    public Option<bool> Sharp { get; init; }
    public Option<bool> SubDFriendly { get; init; }
    public Option<Vector3d> StartTangent { get; init; }
    public Option<Vector3d> EndTangent { get; init; }
    public Option<bool> ActiveLinetype { get; init; }
    public Seq<string> Prompts { get; init; }

    private protected override IO<(Result Result, NurbsCurve Shape)> Got(RhinoDoc doc, string prompt)
        => use(() => new GetCurve { FirstPointPrompt = prompt })
            .Bind(getter => IO.lift(() => Settings.Iter(setting => setting(getter))).Map(_ => Kind switch {
                CurvePointKind.Control => (getter.GetControlPointCurve(out NurbsCurve controlled), controlled),
                CurvePointKind.Interpolated => (getter.GetInterpolatedCurve(out NurbsCurve interpolated), interpolated),
            }));

    private Seq<Action<GetCurve>> Settings
        => [
            getter => Degree.Iter(degree => getter.Degree = degree),
            getter => Knots.Iter(knots => getter.KnotSpacing = knots),
            getter => Sharp.Iter(sharp => getter.Sharp = sharp),
            getter => SubDFriendly.Iter(friendly => getter.SubDFriendly = friendly),
            getter => StartTangent.Iter(tangent => (getter.StartTangent, getter.UseStartTangent) = (tangent, true)),
            getter => EndTangent.Iter(tangent => (getter.EndTangent, getter.UseEndTangent) = (tangent, true)),
            getter => ActiveLinetype.Iter(active => getter.UseActiveLayerLinetype = active),
            getter => Prompts.At(0).Iter(text => getter.SecondPointPrompt = LocalText.Of(text).Local),
            getter => Prompts.At(1).Iter(text => getter.ThirdPointPrompt = LocalText.Of(text).Local),
        ];
}

public sealed record SpiralRequest(SpiralKind Kind) : ShapeRequest<NurbsCurve> {
    private protected override IO<(Result Result, NurbsCurve Shape)> Got(RhinoDoc doc, string prompt)
        => IO.lift(() => Kind switch {
            SpiralKind.Spiral => (RhinoGet.GetSpiral(out NurbsCurve spiral), spiral),
            SpiralKind.Helix => (RhinoGet.GetHelix(out NurbsCurve helix), helix),
        });
}

public sealed record SurfaceCurveRequest(Surface Surface) : ShapeRequest<(Curve Curve, ObjRef Surface, Seq<Point2d> Parameters)> {
    private protected override IO<(Result Result, (Curve Curve, ObjRef Surface, Seq<Point2d> Parameters) Shape)> Got(RhinoDoc doc, string prompt)
        => IO.lift(() => (RhinoGet.GetInterpolatedCurveOnSurface(Surface, out Curve curve, out ObjRef surface, out Point2d[] parameters), (curve, surface, toSeq(parameters ?? []))));
}

public sealed record ArcRequest : ShapeRequest<Arc> {
    private protected override IO<(Result Result, Arc Shape)> Got(RhinoDoc doc, string prompt) => IO.lift(static () => (RhinoGet.GetArc(out Arc arc), arc));
}

public sealed record CircleRequest : ShapeRequest<Circle> {
    private protected override IO<(Result Result, Circle Shape)> Got(RhinoDoc doc, string prompt) => IO.lift(static () => (RhinoGet.GetCircle(out Circle circle), circle));
}

public sealed record EllipseRequest : ShapeRequest<(NurbsCurve Ellipse, Point3d First, Point3d Second, bool FromFoci)> {
    public Option<bool> MarksFoci { get; init; }

    private protected override IO<(Result Result, (NurbsCurve Ellipse, Point3d First, Point3d Second, bool FromFoci) Shape)> Got(RhinoDoc doc, string prompt)
        => use(static () => new GetEllipse()).Bind(getter =>
            IO.lift(() => MarksFoci.Iter(marks => getter.MarkFoci = marks))
                .Map(_ => (getter.Get(out NurbsCurve ellipse), (ellipse, getter.FirstPoint, getter.SecondPoint, getter.IsModeFromFoci))));
}

public sealed record PolygonRequest(int Sides, bool Inscribed) : ShapeRequest<(Polyline Outline, int Sides, bool Inscribed)> {
    public bool ActiveLinetype { get; init; }

    private protected override IO<(Result Result, (Polyline Outline, int Sides, bool Inscribed) Shape)> Got(RhinoDoc doc, string prompt)
        => IO.lift(() => (Sides, Inscribed) is var (sides, inscribed)
            ? (RhinoGet.GetPolygon(ActiveLinetype, ref sides, ref inscribed, out Polyline outline), (outline, sides, inscribed))
            : default);
}

public sealed record RectangleRequest : ShapeRequest<(Seq<Point3d> Corners, Option<RectangleCounts> Counts)> {
    public GetBoxMode Mode { get; init; } = GetBoxMode.All;
    public Option<Point3d> First { get; init; }
    public Seq<string> Prompts { get; init; }
    public Option<RectangleCounts> Counts { get; init; }

    private protected override IO<(Result Result, (Seq<Point3d> Corners, Option<RectangleCounts> Counts) Shape)> Got(RhinoDoc doc, string prompt)
        => IO.lift(() => Counts.Match(
            Some: counts => (counts.X.Count, counts.Y.Count, counts.SubDCorners.IfNone(noneValue: false)) is var (x, y, corners)
                ? counts.SubDCorners.IsSome
                    ? (RhinoGet.GetRectangleWithCounts(counts.X.Minimum, ref x, counts.Y.Minimum, ref y, ref corners, out Point3d[] subdivided),
                        (toSeq(subdivided ?? []), Some(counts with { X = counts.X with { Count = x }, Y = counts.Y with { Count = y }, SubDCorners = corners })))
                    : (RhinoGet.GetRectangleWithCounts(counts.X.Minimum, ref x, counts.Y.Minimum, ref y, out Point3d[] counted),
                        (toSeq(counted ?? []), Some(counts with { X = counts.X with { Count = x }, Y = counts.Y with { Count = y } })))
                : default,
            None: () => (RhinoGet.GetRectangle(Mode, Conversions.Unset(First), [prompt, .. Prompts.Map(static text => LocalText.Of(text).Local)], out Point3d[] plain),
                (toSeq(plain ?? []), Option<RectangleCounts>.None))));
}

public sealed record BoxRequest : ShapeRequest<(Seq<Point3d> Corners, Option<BoxCounts> Counts)> {
    public GetBoxMode Mode { get; init; } = GetBoxMode.All;
    public Option<Point3d> Base { get; init; }
    public Seq<string> Prompts { get; init; }
    public Option<BoxCounts> Counts { get; init; }

    private protected override IO<(Result Result, (Seq<Point3d> Corners, Option<BoxCounts> Counts) Shape)> Got(RhinoDoc doc, string prompt)
        => IO.lift(() => Counts.Match(
            Some: counts => (counts.X.Count, counts.Y.Count, counts.Z.Count) is var (x, y, z)
                ? (RhinoGet.GetBoxWithCounts(counts.X.Minimum, ref x, counts.Y.Minimum, ref y, counts.Z.Minimum, ref z, out Point3d[] counted),
                    (toSeq(counted ?? []), Some(new BoxCounts(counts.X with { Count = x }, counts.Y with { Count = y }, counts.Z with { Count = z }))))
                : default,
            None: () => (RhinoGet.GetBox(out Box box, Mode, Conversions.Unset(Base), prompt, Prompted(0), Prompted(1)), (toSeq(box.GetCorners()), Option<BoxCounts>.None))));

    private string Prompted(int index) => Conversions.Unset(Prompts.At(index).Map(static text => LocalText.Of(text).Local));
}

public sealed record SphereRequest : ShapeRequest<Solid<Sphere, SphereDensity>> {
    public ShapeSize Size { get; init; } = new();
    public Option<SphereDensity> Mesh { get; init; }

    private protected override IO<(Result Result, Solid<Sphere, SphereDensity> Shape)> Got(RhinoDoc doc, string prompt)
        => use(static () => new GetSphere()).Bind(getter => IO.lift(() => Settings.Iter(setting => setting(getter))).Map(_ => Mesh.Match(
            Some: (Result Result, Solid<Sphere, SphereDensity> Shape) (density) =>
                (density.Style, density.Vertical, density.Around, density.TriangleSubdivisions, density.QuadSubdivisions) is var (style, vertical, around, triangles, quads)
                    ? (getter.GetMesh(ref style, ref vertical, ref around, ref triangles, ref quads, out Sphere meshed),
                        new Solid<Sphere, SphereDensity>.Meshed(Left<Sphere, Mesh>(meshed), new SphereDensity(style, vertical, around, triangles, quads)))
                    : default,
            None: () => (getter.Get(out Sphere sphere), new Solid<Sphere, SphereDensity>.Exact(sphere)))));

    private Seq<Action<GetSphere>> Settings
        => [
            getter => Size.Default.Iter(size => getter.DefaultSize = size),
            getter => Size.Diameter.Iter(diameter => getter.InDiameterMode = diameter),
        ];
}

public sealed record EllipsoidRequest : ShapeRequest<Solid<NurbsSurface, MeshDensity>> {
    public Option<bool> MarksFoci { get; init; }
    public Option<MeshDensity> Mesh { get; init; }

    private protected override IO<(Result Result, Solid<NurbsSurface, MeshDensity> Shape)> Got(RhinoDoc doc, string prompt)
        => use(static () => new GetEllipsoid()).Bind(getter => IO.lift(() => MarksFoci.Iter(marks => getter.MarkFoci = marks)).Map(_ => Mesh.Match(
            Some: (Result Result, Solid<NurbsSurface, MeshDensity> Shape) (density) => (density.Vertical, density.Around) is var (vertical, around)
                ? (getter.GetMesh(ref vertical, ref around, out Mesh mesh),
                    new Solid<NurbsSurface, MeshDensity>.Meshed(Right<NurbsSurface, Mesh>(mesh), density with { Vertical = vertical, Around = around }))
                : default,
            None: () => (getter.Get(out NurbsSurface surface), new Solid<NurbsSurface, MeshDensity>.Exact(surface)))));
}

public sealed record TorusRequest : ShapeRequest<Solid<Torus, MeshDensity>> {
    public ShapeSize Size { get; init; } = new();
    public ShapeSize Section { get; init; } = new();
    public Option<bool> FixesInnerRadius { get; init; }
    public Option<MeshDensity> Mesh { get; init; }

    private protected override IO<(Result Result, Solid<Torus, MeshDensity> Shape)> Got(RhinoDoc doc, string prompt)
        => use(static () => new GetTorus()).Bind(getter => IO.lift(() => Settings.Iter(setting => setting(getter))).Map(_ => Mesh.Match(
            Some: (Result Result, Solid<Torus, MeshDensity> Shape) (density) => (density.Vertical, density.Around) is var (vertical, around)
                ? (getter.GetMesh(ref vertical, ref around, out Torus meshed),
                    new Solid<Torus, MeshDensity>.Meshed(Left<Torus, Mesh>(meshed), density with { Vertical = vertical, Around = around }))
                : default,
            None: () => (getter.Get(out Torus torus), new Solid<Torus, MeshDensity>.Exact(torus)))));

    private Seq<Action<GetTorus>> Settings
        => [
            getter => Size.Default.Iter(size => getter.DefaultSize = size),
            getter => Size.Diameter.Iter(diameter => getter.InDiameterMode = diameter),
            getter => Section.Default.Iter(size => getter.SecondSize = size),
            getter => Section.Diameter.Iter(diameter => getter.InSecondDiameterMode = diameter),
            getter => FixesInnerRadius.Iter(fixes => getter.FixInnerRadius = fixes),
            getter => Mesh.Bind(static density => density.Minimum).Iter(least => (getter.VerticalDirectionMinimumCount, getter.AroundDirectionMinimumCount) = least),
        ];
}

public sealed record ConeRequest : ShapeRequest<Solid<Cone, MeshDensity>> {
    public RoundSolid Solid { get; init; } = new();
    public Option<ConeConstraint> Constraint { get; init; }
    public Option<bool> BothSides { get; init; }
    public Option<(double Apex, double Base)> Degrees { get; init; }

    private protected override IO<(Result Result, Solid<Cone, MeshDensity> Shape)> Got(RhinoDoc doc, string prompt)
        => use(static () => new GetCone()).Bind(getter => IO.lift(() => Settings.Iter(setting => setting(getter))).Map(_ => Solid.Mesh.Match(
            Some: (Result Result, Solid<Cone, MeshDensity> Shape) (density) => (density.Vertical, density.Around, density.CapStyle.IfNone(0)) is var (vertical, around, cap)
                ? density.CapStyle.IsSome
                    ? (getter.GetMesh(ref vertical, ref around, ref cap, out Cone capped),
                        new Solid<Cone, MeshDensity>.Meshed(Left<Cone, Mesh>(capped), density with { Vertical = vertical, Around = around, CapStyle = cap }))
                    : (getter.GetMesh(ref vertical, ref around, out Cone meshed),
                        new Solid<Cone, MeshDensity>.Meshed(Left<Cone, Mesh>(meshed), density with { Vertical = vertical, Around = around }))
                : default,
            None: () => (getter.Get(out Cone cone), new Solid<Cone, MeshDensity>.Exact(cone)))));

    private Seq<Action<GetCone>> Settings
        => [
            getter => Solid.Size.Default.Iter(size => getter.DefaultSize = size),
            getter => Solid.Size.Diameter.Iter(diameter => getter.InDiameterMode = diameter),
            getter => Solid.Height.Iter(height => getter.Height = height),
            getter => Solid.Cap.Iter(cap => getter.Cap = cap),
            getter => Solid.Mesh.Bind(static density => density.Minimum).Iter(least => (getter.VerticalDirectionMinimumCount, getter.AroundDirectionMinimumCount) = least),
            getter => Constraint.Iter(constraint => getter.ConeConstraint = constraint),
            getter => BothSides.Iter(both => getter.BothSides = both),
            getter => getter.AllowInputAngle = Degrees.IsSome,
            getter => Degrees.Iter(degrees => (getter.ApexAngleDegrees, getter.BaseAngleDegrees) = degrees),
        ];
}

public sealed record TruncatedConeRequest : ShapeRequest<Solid<Brep, MeshDensity>> {
    public RoundSolid Solid { get; init; } = new();
    public Option<CylinderConstraint> Constraint { get; init; }
    public Option<double> SecondRadius { get; init; }

    private protected override IO<(Result Result, Solid<Brep, MeshDensity> Shape)> Got(RhinoDoc doc, string prompt)
        => use(static () => new GetTruncatedCone()).Bind(getter => IO.lift(() => Settings.Iter(setting => setting(getter))).Map(_ => Solid.Mesh.Match(
            Some: (Result Result, Solid<Brep, MeshDensity> Shape) (density) => (density.Vertical, density.Around, density.CapStyle.IfNone(0)) is var (vertical, around, cap)
                ? density.CapStyle.IsSome
                    ? (getter.GetMesh(ref vertical, ref around, ref cap, out Mesh capped),
                        new Solid<Brep, MeshDensity>.Meshed(Right<Brep, Mesh>(capped), density with { Vertical = vertical, Around = around, CapStyle = cap }))
                    : (getter.GetMesh(ref vertical, ref around, out Mesh meshed),
                        new Solid<Brep, MeshDensity>.Meshed(Right<Brep, Mesh>(meshed), density with { Vertical = vertical, Around = around }))
                : default,
            None: () => (getter.Get(out Brep brep), new Solid<Brep, MeshDensity>.Exact(brep)))));

    private Seq<Action<GetTruncatedCone>> Settings
        => [
            getter => Solid.Size.Default.Iter(size => getter.DefaultSize = size),
            getter => Solid.Size.Diameter.Iter(diameter => getter.InDiameterMode = diameter),
            getter => Solid.Height.Iter(height => getter.Height = height),
            getter => Solid.Cap.Iter(cap => getter.Cap = cap),
            getter => Solid.Mesh.Bind(static density => density.Minimum).Iter(least => (getter.VerticalDirectionMinimumCount, getter.AroundDirectionMinimumCount) = least),
            getter => Constraint.Iter(constraint => getter.CylinderConstraint = constraint),
            getter => SecondRadius.Iter(radius => getter.SecondRadius = radius),
        ];
}

public sealed record CylinderRequest : ShapeRequest<Solid<Cylinder, MeshDensity>> {
    public RoundSolid Solid { get; init; } = new();
    public Option<CylinderConstraint> Constraint { get; init; }
    public Option<bool> BothSides { get; init; }

    private protected override IO<(Result Result, Solid<Cylinder, MeshDensity> Shape)> Got(RhinoDoc doc, string prompt)
        => use(static () => new GetCylinder()).Bind(getter => IO.lift(() => Settings.Iter(setting => setting(getter))).Map(_ => Solid.Mesh.Match(
            Some: (Result Result, Solid<Cylinder, MeshDensity> Shape) (density) => (density.Vertical, density.Around, density.CapStyle.IfNone(0)) is var (vertical, around, cap)
                ? density.CapStyle.IsSome
                    ? (getter.GetMesh(ref vertical, ref around, ref cap, out Cylinder capped),
                        new Solid<Cylinder, MeshDensity>.Meshed(Left<Cylinder, Mesh>(capped), density with { Vertical = vertical, Around = around, CapStyle = cap }))
                    : (getter.GetMesh(ref vertical, ref around, out Cylinder meshed),
                        new Solid<Cylinder, MeshDensity>.Meshed(Left<Cylinder, Mesh>(meshed), density with { Vertical = vertical, Around = around }))
                : default,
            None: () => (getter.Get(out Cylinder cylinder), new Solid<Cylinder, MeshDensity>.Exact(cylinder)))));

    private Seq<Action<GetCylinder>> Settings
        => [
            getter => Solid.Size.Default.Iter(size => getter.DefaultSize = size),
            getter => Solid.Size.Diameter.Iter(diameter => getter.InDiameterMode = diameter),
            getter => Solid.Height.Iter(height => getter.Height = height),
            getter => Solid.Cap.Iter(cap => getter.Cap = cap),
            getter => Solid.Mesh.Bind(static density => density.Minimum).Iter(least => (getter.VerticalDirectionMinimumCount, getter.AroundDirectionMinimumCount) = least),
            getter => Constraint.Iter(constraint => getter.CylinderConstraint = constraint),
            getter => BothSides.Iter(both => getter.BothSidesOption = both),
        ];
}

public sealed record PlaneRequest : ShapeRequest<Plane> {
    private protected override IO<(Result Result, Plane Shape)> Got(RhinoDoc doc, string prompt) => IO.lift(static () => (RhinoGet.GetPlane(out Plane plane), plane));
}

public sealed record MeshPointRequest(MeshObject Mesh) : ShapeRequest<Point3d> {
    public bool AcceptsNothing { get; init; }

    private protected override IO<(Result Result, Point3d Shape)> Got(RhinoDoc doc, string prompt)
        => IO.lift(() => (RhinoGet.GetPointOnMesh(doc, Mesh, prompt, AcceptsNothing, out Point3d point), point));
}

public sealed record DimensionRequest : ShapeRequest<LinearDimension> {
    private protected override IO<(Result Result, LinearDimension Shape)> Got(RhinoDoc doc, string prompt)
        => IO.lift(static () => (RhinoGet.GetLinearDimension(out LinearDimension dimension), dimension));
}

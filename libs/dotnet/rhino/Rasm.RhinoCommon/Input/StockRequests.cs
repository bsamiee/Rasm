using System.ComponentModel;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.UI;
using Rhino;
using Rhino.Commands;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Input;
using Rhino.Input.Custom;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Input;

// --- [TYPES] ---------------------------------------------------------------------------

public enum MeshingInterface { Simple, Detailed, Scripted }

public sealed record MeshDensity(int Vertical, int Around) {
    public Option<int> CapStyle { get; init; }
}

public sealed record SphereDensity(GetSphere.MeshSphereStyle Style, int Vertical, int Around, int TriangleSubdivisions, int QuadSubdivisions);

[Description("What a prompt of Rhino's own answers, run whole by Rhino")]
public sealed record StockRequest<TAnswer> : Request<TAnswer> {
    private readonly Func<RhinoDoc, string, IO<(Result Result, Option<TAnswer> Answer)>> _get;

    internal StockRequest(Func<RhinoDoc, string, IO<(Result Result, Option<TAnswer> Answer)>> get) => _get = get;

    public override IO<T> Ask<T>(RhinoDoc doc, Prompt<T> prompt, Func<TAnswer, IO<T>> answered)
        => prompt.Run(doc, text => _get(doc, text), answer => IO.lift(Conversions.Required(answer, subject: prompt.Text)).Bind(answered));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class StockRequest {
    private delegate Result MeshGetter<T>(ref int vertical, ref int around, out T shape);

    private delegate Result CappedMeshGetter<T>(ref int vertical, ref int around, ref int cap, out T shape);

    // --- [CURVES]

    public static StockRequest<Line> Line(Action<GetLine>? configure = null)
        => Of(configure, static getter => Acquired(getter.Get(out Line line), line, identity), static (getter, prompt) => {
            getter.FirstPointPrompt = prompt;
            getter.EnableAllVariations(on: true);
        });

    public static StockRequest<Polyline> Polyline(Action<GetPolyline>? configure = null)
        => Of(configure, static getter => Acquired(getter.Get(out Polyline polyline), polyline, identity), static (getter, prompt) => getter.FirstPointPrompt = prompt);

    public static StockRequest<(NurbsCurve Curve, Seq<Point3d> Points)> Curve(bool interpolated = false, Action<GetCurve>? configure = null)
        => Of(configure, getter => {
            (Result result, NurbsCurve curve) = interpolated
                ? (getter.GetInterpolatedCurve(out NurbsCurve fitted), fitted)
                : (getter.GetControlPointCurve(out NurbsCurve controlled), controlled);
            return Acquired(result, curve, held => (Curve: held, Points: toSeq(getter.Points)));
        }, static (getter, prompt) => getter.FirstPointPrompt = prompt);

    public static StockRequest<(Curve Curve, Option<ObjRef> Surface, Seq<Point2d> Parameters)> CurveOnSurface(Option<Surface> surface = default)
        => Of(_ => Acquired(
            RhinoGet.GetInterpolatedCurveOnSurface(surface.ValueUnsafe(), out Curve curve, out ObjRef picked, out Point2d[] parameters),
            curve, held => (Curve: held, Surface: Optional(picked), Parameters: toSeq(parameters ?? [])), picked));

    public static StockRequest<(NurbsCurve Ellipse, Point3d First, Point3d Second, bool FromFoci)> Ellipse(Action<GetEllipse>? configure = null)
        => Of(configure, static getter => Acquired(getter.Get(out NurbsCurve ellipse), ellipse,
            held => (Ellipse: held, First: getter.FirstPoint, Second: getter.SecondPoint, FromFoci: getter.IsModeFromFoci)));

    public static StockRequest<(Polyline Outline, int Sides, bool Inscribed)> Polygon(int sides, bool inscribed = true, bool activeLinetype = false)
        => Of(_ => {
            (int count, bool inside) = (sides, inscribed);
            return Acquired(RhinoGet.GetPolygon(activeLinetype, ref count, ref inside, out Polyline outline), outline, held => (Outline: held, Sides: count, Inscribed: inside));
        });

    public static StockRequest<Seq<Point3d>> Rectangle(GetBoxMode mode = GetBoxMode.All, Option<Point3d> first = default, params Seq<string> prompts)
        => Of(prompt => Acquired(
            RhinoGet.GetRectangle(mode, Conversions.Unset(first), [prompt, .. prompts.Map(static text => LocalText.Of(text).Local)], out Point3d[] corners),
            corners, static held => toSeq(held)));

    public static StockRequest<(Seq<Point3d> Corners, int X, int Y, Option<bool> SubDCorners)> Rectangle(
        (int Minimum, int Count) x, (int Minimum, int Count) y, Option<bool> subDCorners = default)
        => Of(_ => {
            (int across, int along, bool corner) = (x.Count, y.Count, subDCorners.IfNone(noneValue: false));
            Result result = subDCorners.IsSome
                ? RhinoGet.GetRectangleWithCounts(x.Minimum, ref across, y.Minimum, ref along, ref corner, out Point3d[] outline)
                : RhinoGet.GetRectangleWithCounts(x.Minimum, ref across, y.Minimum, ref along, out outline);
            return Acquired(result, outline, held => (Corners: toSeq(held), X: across, Y: along, SubDCorners: subDCorners.Map(_ => corner)));
        });

    // --- [SOLIDS]

    public static StockRequest<Box> Box(GetBoxMode mode = GetBoxMode.All, Option<Point3d> corner = default, Option<string> secondPrompt = default, Option<string> thirdPrompt = default)
        => Of(prompt => Acquired(
            RhinoGet.GetBox(out Box box, mode, Conversions.Unset(corner), prompt, Worded(secondPrompt), Worded(thirdPrompt)), box, identity));

    public static StockRequest<(Seq<Point3d> Corners, int X, int Y, int Z)> Box((int Minimum, int Count) x, (int Minimum, int Count) y, (int Minimum, int Count) z)
        => Of(_ => {
            (int across, int along, int up) = (x.Count, y.Count, z.Count);
            return Acquired(RhinoGet.GetBoxWithCounts(x.Minimum, ref across, y.Minimum, ref along, z.Minimum, ref up, out Point3d[] corners),
                corners, held => (Corners: toSeq(held), X: across, Y: along, Z: up));
        });

    public static StockRequest<Sphere> Sphere(Action<GetSphere>? configure = null)
        => Of(configure, static getter => Acquired(getter.Get(out Sphere sphere), sphere, identity));

    public static StockRequest<(Sphere Shape, SphereDensity Density)> Sphere(SphereDensity density, Action<GetSphere>? configure = null)
        => Of(configure, getter => {
            (GetSphere.MeshSphereStyle style, int vertical, int around, int triangles, int quads) = density;
            return Acquired(getter.GetMesh(ref style, ref vertical, ref around, ref triangles, ref quads, out Sphere sphere), sphere,
                held => (Shape: held, Density: new SphereDensity(style, vertical, around, triangles, quads)));
        });

    public static StockRequest<NurbsSurface> Ellipsoid(Action<GetEllipsoid>? configure = null)
        => Of(configure, static getter => Acquired(getter.Get(out NurbsSurface ellipsoid), ellipsoid, identity));

    public static StockRequest<(Mesh Shape, MeshDensity Density)> Ellipsoid(MeshDensity density, Option<bool> quadCaps = default, Action<GetEllipsoid>? configure = null)
        => Meshed<GetEllipsoid, Mesh>(density, configure, getter => quadCaps.Match<MeshGetter<Mesh>>(
            Some: quads => (ref vertical, ref around, out shape) => getter.GetMesh(ref vertical, ref around, ref quads, out shape),
            None: () => getter.GetMesh));

    public static StockRequest<Torus> Torus(Action<GetTorus>? configure = null)
        => Of(configure, static getter => Acquired(getter.Get(out Torus torus), torus, identity));

    public static StockRequest<(Torus Shape, MeshDensity Density)> Torus(MeshDensity density, Action<GetTorus>? configure = null)
        => Meshed<GetTorus, Torus>(density, configure, static getter => getter.GetMesh);

    public static StockRequest<Cone> Cone(Action<GetCone>? configure = null)
        => Of(configure, static getter => Acquired(getter.Get(out Cone cone), cone, identity));

    public static StockRequest<(Cone Shape, MeshDensity Density)> Cone(MeshDensity density, Action<GetCone>? configure = null)
        => Meshed<GetCone, Cone>(density, configure, static getter => getter.GetMesh, static getter => getter.GetMesh);

    public static StockRequest<Brep> TruncatedCone(Action<GetTruncatedCone>? configure = null)
        => Of(configure, static getter => Acquired(getter.Get(out Brep cone), cone, identity));

    public static StockRequest<(Mesh Shape, MeshDensity Density)> TruncatedCone(MeshDensity density, Action<GetTruncatedCone>? configure = null)
        => Meshed<GetTruncatedCone, Mesh>(density, configure, static getter => getter.GetMesh, static getter => getter.GetMesh);

    public static StockRequest<Cylinder> Cylinder(Action<GetCylinder>? configure = null)
        => Of(configure, static getter => Acquired(getter.Get(out Cylinder cylinder), cylinder, identity));

    public static StockRequest<(Cylinder Shape, MeshDensity Density)> Cylinder(MeshDensity density, Action<GetCylinder>? configure = null)
        => Meshed<GetCylinder, Cylinder>(density, configure, static getter => getter.GetMesh, static getter => getter.GetMesh);

    public static StockRequest<Extrusion> CylinderExtrusion(Action<GetCylinder>? configure = null)
        => Of(configure, static getter => Acquired(getter.Get(out Extrusion extrusion), extrusion, identity));

    // --- [DOCUMENT]

    public static StockRequest<Seq<GripObject>> Grips(bool several = false)
        => Of(prompt => several
            ? Acquired(RhinoGet.GetGrips(out GripObject[] grips, prompt), grips, static held => Conversions.Rows(held))
            : Acquired(RhinoGet.GetGrip(out GripObject grip, prompt), grip, static held => Seq(held)));

    public static StockRequest<Seq<RhinoViewport>> Viewports(bool several = false)
        => Of(prompt => several
            ? Acquired(RhinoGet.GetViewports(prompt, out RhinoViewport[] viewports), viewports, static held => Conversions.Rows(held))
            : Acquired(RhinoGet.GetView(prompt, out RhinoView view), view, static held => Seq(held.ActiveViewport)));

    public static StockRequest<ViewCaptureSettings> PrintWindow(ViewCaptureSettings settings)
        => Of(_ => {
            ViewCaptureSettings asked = settings;
            return (RhinoGet.GetPrintWindow(ref asked), Optional(asked));
        });

    public static StockRequest<(MeshingParameters Parameters, MeshingInterface Interface)> Meshing(MeshingParameters parameters, MeshingInterface shown = MeshingInterface.Simple)
        => new((doc, _) => IO.lift(() => {
            (MeshingParameters asked, int style) = (parameters, (int)shown);
            Result result = RhinoGet.GetMeshParameters(doc, ref asked, ref style);
            return Conversions.Known((MeshingInterface)style).Map(chosen => (Result: result, Answer: Some((Parameters: asked, Interface: chosen))));
        }));

    // --- [WHOLE]

    public static StockRequest<NurbsCurve> Spiral { get; } = Of(static _ => Acquired(RhinoGet.GetSpiral(out NurbsCurve spiral), spiral, identity));

    public static StockRequest<NurbsCurve> Helix { get; } = Of(static _ => Acquired(RhinoGet.GetHelix(out NurbsCurve helix), helix, identity));

    public static StockRequest<Plane> Plane { get; } = Of(static _ => Acquired(RhinoGet.GetPlane(out Plane plane), plane, identity));

    public static StockRequest<LinearDimension> LinearDimension { get; } =
        Of(static _ => Acquired(RhinoGet.GetLinearDimension(out LinearDimension dimension), dimension, identity));

    public static StockRequest<Point3d> PointOnMesh(MeshObject mesh, bool acceptNothing = false)
        => new((doc, prompt) => IO.lift(() => Acquired(RhinoGet.GetPointOnMesh(doc, mesh, prompt, acceptNothing, out Point3d point), point, identity)));

    // --- [GETTERS]

    private static StockRequest<TAnswer> Of<TAnswer>(Func<string, (Result Result, Option<TAnswer> Answer)> get) => new((_, prompt) => IO.lift(() => get(prompt)));

    private static StockRequest<TAnswer> Of<TGetter, TAnswer>(
        Action<TGetter>? configure, Func<TGetter, (Result Result, Option<TAnswer> Answer)> read, Action<TGetter, string>? prompted = null) where TGetter : class, IDisposable, new()
        => new((_, prompt) => use(static () => new TGetter()).Bind(getter => IO.lift(() => {
            prompted?.Invoke(getter, prompt);
            configure?.Invoke(getter);
            return read(getter);
        })).Bracket());

    private static StockRequest<(TMesh Shape, MeshDensity Density)> Meshed<TGetter, TMesh>(
        MeshDensity density, Action<TGetter>? configure, Func<TGetter, MeshGetter<TMesh>> meshed, Func<TGetter, CappedMeshGetter<TMesh>>? capped = null)
        where TGetter : class, IDisposable, new()
        => Of(configure, getter => {
            (int vertical, int around, int cap) = (density.Vertical, density.Around, density.CapStyle.IfNone(noneValue: 0));
            Result result = capped is not null && density.CapStyle.IsSome
                ? capped(getter)(ref vertical, ref around, ref cap, out TMesh shape)
                : meshed(getter)(ref vertical, ref around, out shape);
            return Acquired(result, shape, held => (Shape: held, Density: new MeshDensity(vertical, around) { CapStyle = density.CapStyle.Map(_ => cap) }));
        });

    private static (Result Result, Option<TAnswer> Answer) Acquired<T, TAnswer>(Result result, T? output, Func<T, TAnswer> read, IDisposable? reference = null)
        => result is Result.Success && output is { } held
            ? (result, Some(read(held)))
            : Seq(output as IDisposable, reference)
                .Choose(static owned => Optional(owned).Filter(static item => item is not CommonObject { IsDocumentControlled: true }))
                .Iter(static owned => owned.Dispose())
                .Return((result, Option<TAnswer>.None));

    private static string Worded(Option<string> prompt) => Conversions.Unset(prompt.Map(static text => LocalText.Of(text).Local));
}

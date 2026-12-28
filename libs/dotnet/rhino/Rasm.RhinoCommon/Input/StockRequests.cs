using System.Collections.Generic;
using System.ComponentModel;
using System.Runtime.InteropServices;
using Rasm.RhinoCommon.Documents;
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

[Description("Rhino's prompt for an arc or a circle. Outside a Mac it takes the size, the deforming and the linetype alone")]
public abstract record RadialRequest<TShape> : Request<(TShape Shape, Option<(int Degree, int PointCount)> Deformation)> {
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

    [Description("A request that states nothing beyond what RhinoCommon's own prompt takes too")]
    private protected abstract RadialRequest<TShape> Basic { get; }

    private protected abstract (Result Status, TShape Shape, bool Deformable, int Degree, int Count) Managed();

    private protected abstract rhino_shape_request Lowered(ShapeArguments held, rhino_radial_request radial);

    private protected abstract TShape Shape(rhino_shape_answer answer);

    private protected (bool Allow, bool Deformable, int Degree, int Count, bool Linetype) Deforming(bool allow, bool deformable, int degree, int count, bool linetype)
        => (AllowDeformable.IfNone(allow), Deformable.IfNone(deformable), Degree.IfNone(degree), PointCount.IfNone(count), UseActiveLayerLinetype.IfNone(linetype));

    public sealed override IO<T> Ask<T>(RhinoDoc doc, Prompt<T> prompt, Func<(TShape Shape, Option<(int Degree, int PointCount)> Deformation), IO<T>> answered)
        => prompt.Run(doc, text => IO.lift(() => Asked(doc, text).Map(static answer => (answer.Status, (answer.Shape, Conversions.Present(answer.Deformable, (answer.Degree, answer.Count)))))), answered);

    private Fin<(Result Status, TShape Shape, bool Deformable, int Degree, int Count)> Asked(RhinoDoc doc, string prompt)
        => Native.Available
            ? ShapeArguments.Asked(doc, prompt, held => Lowered(held, Radial(held)))
                .Map(answer => (Status: (Result)answer.result, Shape: Shape(answer), Deformable: answer.deformable, Degree: answer.degree, Count: answer.point_count))
            : this == (Basic with {
                DefaultSize = DefaultSize,
                Degree = Degree,
                PointCount = PointCount,
                AllowDeformable = AllowDeformable,
                Deformable = Deformable,
                UseActiveLayerLinetype = UseActiveLayerLinetype,
            }) ? Managed() : Native.Unavailable;

    private unsafe rhino_radial_request Radial(ShapeArguments held)
        => new() {
            first = held.Of(First), second = held.Of(Second), third = held.Of(Third), default_size = held.Of(DefaultSize),
            degree = held.Of(Degree), point_count = held.Of(PointCount), allow_deformable = held.Of(AllowDeformable), deformable = held.Of(Deformable),
            use_active_layer_linetype = held.Of(UseActiveLayerLinetype), radius_prompt = held.Of(RadiusPrompt),
        };
}

public sealed record ArcRequest : RadialRequest<Arc> {
    public ArcMode Mode { get; init; }
    public Option<Vector3d> Normal { get; init; }
    public Option<double> Angle { get; init; }
    public Option<bool> AcceptNumber { get; init; }
    public Option<string> CenterPrompt { get; init; }
    public Option<string> EndPrompt { get; init; }
    public Option<string> EndAnglePrompt { get; init; }
    public Option<string> PointOnArcPrompt { get; init; }
    public Option<string> DirectionPrompt { get; init; }

    private protected override RadialRequest<Arc> Basic => new ArcRequest();

    private protected override (Result Status, Arc Shape, bool Deformable, int Degree, int Count) Managed() {
        using GetArc getter = new();
        DefaultSize.Iter(size => getter.DefaultRadius = size);
        (getter.AllowDeformable, getter.Deformable, getter.DeformableDegree, getter.DeformablePointCount, getter.UseActiveLayerLinetypeForCurves) = Deforming(
            getter.AllowDeformable, getter.Deformable, getter.DeformableDegree, getter.DeformablePointCount, getter.UseActiveLayerLinetypeForCurves);
        return (getter.Get(out Arc arc), arc, getter.Deformable, getter.DeformableDegree, getter.DeformablePointCount);
    }

    private protected override Arc Shape(rhino_shape_answer answer) => answer.data.arc;

    private protected override unsafe rhino_shape_request Lowered(ShapeArguments held, rhino_radial_request radial)
        => new() {
            kind = rhino_shape_getter_kind.arc,
            data = new() {
                arc = new() {
                    radial = radial, center_prompt = held.Of(CenterPrompt), end_prompt = held.Of(EndPrompt), end_angle_prompt = held.Of(EndAnglePrompt),
                    point_on_arc_prompt = held.Of(PointOnArcPrompt), direction_prompt = held.Of(DirectionPrompt),
                    normal = held.Of(Normal), angle = held.Of(Angle), accept_number = held.Of(AcceptNumber), mode = (rhino_arc_mode)Mode,
                },
            },
        };
}

public sealed record CircleRequest : RadialRequest<Circle> {
    public CircleMode Mode { get; init; }
    public Option<Plane> Plane { get; init; }
    public Option<bool> UseDiameter { get; init; }
    public Option<bool> UseDefaultSize { get; init; }
    public Option<bool> VerticalCircle { get; init; }
    public Option<bool> EnableVerticalCircle { get; init; }
    public Option<string> SecondPrompt { get; init; }
    public Option<string> ThirdPrompt { get; init; }
    public Option<string> DiameterPrompt { get; init; }

    private protected override RadialRequest<Circle> Basic => new CircleRequest { UseDiameter = UseDiameter };

    private protected override (Result Status, Circle Shape, bool Deformable, int Degree, int Count) Managed() {
        using GetCircle getter = new();
        UseDiameter.Iter(diameter => getter.InDiameterMode = diameter);
        DefaultSize.Iter(size => getter.DefaultSize = size);
        (getter.AllowDeformable, getter.Deformable, getter.DeformableDegree, getter.DeformablePointCount, getter.UseActiveLayerLinetypeForCurves) = Deforming(
            getter.AllowDeformable, getter.Deformable, getter.DeformableDegree, getter.DeformablePointCount, getter.UseActiveLayerLinetypeForCurves);
        return (getter.Get(out Circle circle), circle, getter.Deformable, getter.DeformableDegree, getter.DeformablePointCount);
    }

    private protected override Circle Shape(rhino_shape_answer answer) => answer.data.circle;

    private protected override unsafe rhino_shape_request Lowered(ShapeArguments held, rhino_radial_request radial)
        => new() {
            kind = rhino_shape_getter_kind.circle,
            data = new() {
                circle = new() {
                    radial = radial, second_prompt = held.Of(SecondPrompt), third_prompt = held.Of(ThirdPrompt), diameter_prompt = held.Of(DiameterPrompt),
                    plane = held.Of(Plane), use_diameter = held.Of(UseDiameter), use_default_size = held.Of(UseDefaultSize),
                    vertical_circle = held.Of(VerticalCircle), enable_vertical_circle = held.Of(EnableVerticalCircle), mode = (rhino_circle_mode)Mode,
                },
            },
        };
}

internal sealed record WholeRequest<TAnswer>(Func<RhinoDoc, string, IO<(Result Result, Option<TAnswer> Answer)>> Get) : Request<TAnswer> {
    public override IO<T> Ask<T>(RhinoDoc doc, Prompt<T> prompt, Func<TAnswer, IO<T>> answered)
        => prompt.Run(doc, text => Get(doc, text), answer => IO.lift(Conversions.Required(answer, subject: prompt.Text)).Bind(answered));
}

internal sealed record FrameRequest(ObjectRequest Objects, Option<string> ObjectPrompt) : Request<Plane> {
    public override IO<T> Ask<T>(RhinoDoc doc, Prompt<T> prompt, Func<Plane, IO<T>> answered)
        => IO.lift(() => Conversions.Present(Native.Available, unit).ToFin(Native.Unavailable))
            .Bind(_ => Objects.Ask(doc, prompt with { Text = ObjectPrompt.IfNone(prompt.Text) }, picked => picked switch {
                [var reference] => prompt.Run(doc, text => Acquired(doc, text, prompt, reference), answered),
                _ => IO.fail<T>(Fault.Of(RhinoReason.Mismatched, picked.Count)),
            }));

    private static unsafe IO<(Result Result, Plane Shape)> Acquired<T>(RhinoDoc doc, string text, Prompt<T> prompt, ObjRef reference)
        => from geometry in Scopes.Acquired(Calls.Of(() => (GeometryBase?)reference.Face() ?? reference.Geometry()))
           from answer in IO.lift(() => ShapeArguments.Asked(doc, text, _ => new() {
               kind = rhino_shape_getter_kind.frame,
               data = new() {
                   frame = new() {
                       geometry = (ON_Geometry*)Interop.NativeGeometryConstPointer(geometry),
                       accept_nothing = prompt.Accepts(GetResult.Nothing), transparent_commands = prompt.TransparentCommands,
                   },
               },
           }, reference, geometry))
           select ((Result)answer.result, answer.data.frame);
}

internal sealed record DirectionRequest(Option<Point3d> Base, Option<Vector3d> Default, Option<string> SecondPrompt) : Request<Vector3d> {
    public override unsafe IO<T> Ask<T>(RhinoDoc doc, Prompt<T> prompt, Func<Vector3d, IO<T>> answered)
        => prompt.Run(doc, text => IO.lift(() => ShapeArguments.Asked(doc, text, held => new() {
            kind = rhino_shape_getter_kind.direction,
            data = new() {
                direction = new() {
                    @base = held.Of(Base), initial = held.Of(Default), second_prompt = held.Of(SecondPrompt),
                    accept_nothing = prompt.Accepts(GetResult.Nothing), transparent_commands = prompt.TransparentCommands,
                },
            },
        })).Map(static answer => ((Result)answer.result, answer.data.direction)), answered);
}

[Description("Keeps what a native prompt reads in place for as long as it runs")]
internal sealed unsafe class ShapeArguments {
    private readonly List<object> _held = [];

    private ShapeArguments() { }

    internal static Fin<rhino_shape_answer> Asked(RhinoDoc doc, string prompt, Func<ShapeArguments, rhino_shape_request> stated, params ReadOnlySpan<object?> owners) {
        ShapeArguments held = new();
        rhino_shape_request request = stated(held);
        request.prompt = held.Text(prompt);
        request.document = doc.RuntimeSerialNumber;
        return Native.Value<rhino_shape_answer>(request.kind, answer => {
            rhino_shape_request sent = request;
            return HostNative.rhino_shape_get(&sent, answer);
        }, [held, .. owners]);
    }

    internal T* Of<T>(Option<T> value) where T : unmanaged => value.IsSome ? Pinned<T>([value.IfNone(default(T))]) : null;

    internal rhino_text Of(Option<string> prompt) => prompt.Map(text => Text(LocalText.Of(text).Local)).IfNone(default(rhino_text));

    private rhino_text Text(string text) => new() { units = (ushort*)Pinned<char>(text), count = (nuint)text.Length };

    private T* Pinned<T>(ReadOnlySpan<T> values) where T : unmanaged {
        T[] copy = GC.AllocateUninitializedArray<T>(values.Length, pinned: true);
        values.CopyTo(copy);
        _held.Add(copy);
        return (T*)Marshal.UnsafeAddrOfPinnedArrayElement(copy, 0);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[Description("Prompts Rhino runs whole, by what they ask for")]
public static class StockRequest {
    private delegate Result MeshGetter<T>(ref int vertical, ref int around, out T shape);

    private delegate Result CappedMeshGetter<T>(ref int vertical, ref int around, ref int cap, out T shape);

    // --- [CURVES]

    public static Request<Line> Line(Action<GetLine>? configure = null)
        => Of(configure, static getter => Acquired(getter.Get(out Line line), line, identity), static (getter, prompt) => {
            getter.FirstPointPrompt = prompt;
            getter.EnableAllVariations(on: true);
        });

    public static Request<Polyline> Polyline(Action<GetPolyline>? configure = null)
        => Of(configure, static getter => Acquired(getter.Get(out Polyline polyline), polyline, identity), static (getter, prompt) => getter.FirstPointPrompt = prompt);

    public static Request<(NurbsCurve Curve, Seq<Point3d> Points)> Curve(bool interpolated = false, Action<GetCurve>? configure = null)
        => Of(configure, getter => {
            (Result result, NurbsCurve curve) = interpolated
                ? (getter.GetInterpolatedCurve(out NurbsCurve fitted), fitted)
                : (getter.GetControlPointCurve(out NurbsCurve controlled), controlled);
            return Acquired(result, curve, held => (Curve: held, Points: toSeq(getter.Points)));
        }, static (getter, prompt) => getter.FirstPointPrompt = prompt);

    public static Request<(Curve Curve, Option<ObjRef> Surface, Seq<Point2d> Parameters)> CurveOnSurface(Option<Surface> surface = default)
        => Of(_ => Acquired(
            RhinoGet.GetInterpolatedCurveOnSurface(surface.ValueUnsafe(), out Curve curve, out ObjRef picked, out Point2d[] parameters),
            curve, held => (Curve: held, Surface: Optional(picked), Parameters: toSeq(parameters ?? [])), picked));

    public static Request<(NurbsCurve Ellipse, Point3d First, Point3d Second, bool FromFoci)> Ellipse(Action<GetEllipse>? configure = null)
        => Of(configure, static getter => Acquired(getter.Get(out NurbsCurve ellipse), ellipse,
            held => (Ellipse: held, First: getter.FirstPoint, Second: getter.SecondPoint, FromFoci: getter.IsModeFromFoci)));

    public static Request<(Polyline Outline, int Sides, bool Inscribed)> Polygon(int sides, bool inscribed = true, bool activeLinetype = false)
        => Of(_ => {
            (int count, bool inside) = (sides, inscribed);
            return Acquired(RhinoGet.GetPolygon(activeLinetype, ref count, ref inside, out Polyline outline), outline, held => (Outline: held, Sides: count, Inscribed: inside));
        });

    public static Request<Seq<Point3d>> Rectangle(GetBoxMode mode = GetBoxMode.All, Option<Point3d> first = default, params Seq<string> prompts)
        => Of(prompt => Acquired(
            RhinoGet.GetRectangle(mode, Conversions.Unset(first), [prompt, .. prompts.Map(static text => LocalText.Of(text).Local)], out Point3d[] corners),
            corners, static held => toSeq(held)));

    public static Request<(Seq<Point3d> Corners, int X, int Y, Option<bool> SubDCorners)> Rectangle(
        (int Minimum, int Count) x, (int Minimum, int Count) y, Option<bool> subDCorners = default)
        => Of(_ => {
            (int across, int along, bool corner) = (x.Count, y.Count, subDCorners.IfNone(noneValue: false));
            Result result = subDCorners.IsSome
                ? RhinoGet.GetRectangleWithCounts(x.Minimum, ref across, y.Minimum, ref along, ref corner, out Point3d[] outline)
                : RhinoGet.GetRectangleWithCounts(x.Minimum, ref across, y.Minimum, ref along, out outline);
            return Acquired(result, outline, held => (Corners: toSeq(held), X: across, Y: along, SubDCorners: subDCorners.Map(_ => corner)));
        });

    // --- [SOLIDS]

    public static Request<Box> Box(GetBoxMode mode = GetBoxMode.All, Option<Point3d> corner = default, Option<string> secondPrompt = default, Option<string> thirdPrompt = default)
        => Of(prompt => Acquired(
            RhinoGet.GetBox(out Box box, mode, Conversions.Unset(corner), prompt, Worded(secondPrompt), Worded(thirdPrompt)), box, identity));

    public static Request<(Seq<Point3d> Corners, int X, int Y, int Z)> Box((int Minimum, int Count) x, (int Minimum, int Count) y, (int Minimum, int Count) z)
        => Of(_ => {
            (int across, int along, int up) = (x.Count, y.Count, z.Count);
            return Acquired(RhinoGet.GetBoxWithCounts(x.Minimum, ref across, y.Minimum, ref along, z.Minimum, ref up, out Point3d[] corners),
                corners, held => (Corners: toSeq(held), X: across, Y: along, Z: up));
        });

    public static Request<Sphere> Sphere(Action<GetSphere>? configure = null)
        => Of(configure, static getter => Acquired(getter.Get(out Sphere sphere), sphere, identity));

    public static Request<(Sphere Shape, (GetSphere.MeshSphereStyle Style, int Vertical, int Around, int Triangles, int Quads) Density)> Sphere(
        (GetSphere.MeshSphereStyle Style, int Vertical, int Around, int Triangles, int Quads) density, Action<GetSphere>? configure = null)
        => Of(configure, getter => {
            (GetSphere.MeshSphereStyle style, int vertical, int around, int triangles, int quads) = density;
            return Acquired(getter.GetMesh(ref style, ref vertical, ref around, ref triangles, ref quads, out Sphere sphere), sphere,
                held => (Shape: held, Density: (Style: style, Vertical: vertical, Around: around, Triangles: triangles, Quads: quads)));
        });

    public static Request<NurbsSurface> Ellipsoid(Action<GetEllipsoid>? configure = null)
        => Of(configure, static getter => Acquired(getter.Get(out NurbsSurface ellipsoid), ellipsoid, identity));

    public static Request<(Mesh Shape, MeshDensity Density)> Ellipsoid(MeshDensity density, Option<bool> quadCaps = default, Action<GetEllipsoid>? configure = null)
        => Meshed<GetEllipsoid, Mesh>(density, configure, getter => quadCaps.Match<MeshGetter<Mesh>>(
            Some: quads => (ref vertical, ref around, out shape) => getter.GetMesh(ref vertical, ref around, ref quads, out shape),
            None: () => getter.GetMesh));

    public static Request<Torus> Torus(Action<GetTorus>? configure = null)
        => Of(configure, static getter => Acquired(getter.Get(out Torus torus), torus, identity));

    public static Request<(Torus Shape, MeshDensity Density)> Torus(MeshDensity density, Action<GetTorus>? configure = null)
        => Meshed<GetTorus, Torus>(density, configure, static getter => getter.GetMesh);

    public static Request<Cone> Cone(Action<GetCone>? configure = null)
        => Of(configure, static getter => Acquired(getter.Get(out Cone cone), cone, identity));

    public static Request<(Cone Shape, MeshDensity Density)> Cone(MeshDensity density, Action<GetCone>? configure = null)
        => Meshed<GetCone, Cone>(density, configure, static getter => getter.GetMesh, static getter => getter.GetMesh);

    public static Request<Brep> TruncatedCone(Action<GetTruncatedCone>? configure = null)
        => Of(configure, static getter => Acquired(getter.Get(out Brep cone), cone, identity));

    public static Request<(Mesh Shape, MeshDensity Density)> TruncatedCone(MeshDensity density, Action<GetTruncatedCone>? configure = null)
        => Meshed<GetTruncatedCone, Mesh>(density, configure, static getter => getter.GetMesh, static getter => getter.GetMesh);

    public static Request<Cylinder> Cylinder(Action<GetCylinder>? configure = null)
        => Of(configure, static getter => Acquired(getter.Get(out Cylinder cylinder), cylinder, identity));

    public static Request<(Cylinder Shape, MeshDensity Density)> Cylinder(MeshDensity density, Action<GetCylinder>? configure = null)
        => Meshed<GetCylinder, Cylinder>(density, configure, static getter => getter.GetMesh, static getter => getter.GetMesh);

    public static Request<Extrusion> CylinderExtrusion(Action<GetCylinder>? configure = null)
        => Of(configure, static getter => Acquired(getter.Get(out Extrusion extrusion), extrusion, identity));

    // --- [DOCUMENT]

    [Description("A rectangle dragged over a view, in its pixels")]
    public static Request<(System.Drawing.Rectangle Area, ViewFrame View)> Window(bool solidPen = false)
        => Of(_ => Acquired(RhinoGet.Get2dRectangle(solidPen, out System.Drawing.Rectangle area, out RhinoView view), view, held => (Area: area, View: ViewFrame.Of(held.MainViewport))));

    [Description("A frame on an object that is picked first, which the person turns about its normal")]
    public static Request<Plane> Frame(ObjectRequest objects, Option<string> objectPrompt = default) => new FrameRequest(objects, objectPrompt);

    [Description("A direction between two points, or from the one given")]
    public static Request<Vector3d> Direction(Option<Point3d> from = default, Option<Vector3d> initial = default, Option<string> secondPrompt = default)
        => new DirectionRequest(from, initial, secondPrompt);

    public static Request<Seq<GripObject>> Grips(bool several = false)
        => Of(prompt => several
            ? Acquired(RhinoGet.GetGrips(out GripObject[] grips, prompt), grips, static held => Conversions.Rows(held))
            : Acquired(RhinoGet.GetGrip(out GripObject grip, prompt), grip, static held => Seq(held)));

    public static Request<Seq<RhinoViewport>> Viewports(bool several = false)
        => Of(prompt => several
            ? Acquired(RhinoGet.GetViewports(prompt, out RhinoViewport[] viewports), viewports, static held => Conversions.Rows(held))
            : Acquired(RhinoGet.GetView(prompt, out RhinoView view), view, static held => Seq(held.ActiveViewport)));

    public static Request<ViewCaptureSettings> PrintWindow(ViewCaptureSettings settings)
        => Of(_ => {
            ViewCaptureSettings asked = settings;
            return (RhinoGet.GetPrintWindow(ref asked), Optional(asked));
        });

    public static Request<(MeshingParameters Parameters, MeshingInterface Interface)> Meshing(MeshingParameters parameters, MeshingInterface shown = MeshingInterface.Simple)
        => new WholeRequest<(MeshingParameters Parameters, MeshingInterface Interface)>((doc, _) => IO.lift(() => {
            (MeshingParameters asked, int style) = (parameters, (int)shown);
            Result result = RhinoGet.GetMeshParameters(doc, ref asked, ref style);
            return Conversions.Known((MeshingInterface)style).Map(chosen => (Result: result, Answer: Some((Parameters: asked, Interface: chosen))));
        }));

    // --- [WHOLE]

    public static Request<NurbsCurve> Spiral { get; } = Of(static _ => Acquired(RhinoGet.GetSpiral(out NurbsCurve spiral), spiral, identity));

    public static Request<NurbsCurve> Helix { get; } = Of(static _ => Acquired(RhinoGet.GetHelix(out NurbsCurve helix), helix, identity));

    public static Request<Plane> Plane { get; } = Of(static _ => Acquired(RhinoGet.GetPlane(out Plane plane), plane, identity));

    public static Request<LinearDimension> LinearDimension { get; } =
        Of(static _ => Acquired(RhinoGet.GetLinearDimension(out LinearDimension dimension), dimension, identity));

    public static Request<Point3d> PointOnMesh(MeshObject mesh, bool acceptNothing = false)
        => new WholeRequest<Point3d>((doc, prompt) => IO.lift(() => Acquired(RhinoGet.GetPointOnMesh(doc, mesh, prompt, acceptNothing, out Point3d point), point, identity)));

    // --- [GETTERS]

    private static Request<TAnswer> Of<TAnswer>(Func<string, (Result Result, Option<TAnswer> Answer)> get) => new WholeRequest<TAnswer>((_, prompt) => IO.lift(() => get(prompt)));

    private static Request<TAnswer> Of<TGetter, TAnswer>(
        Action<TGetter>? configure, Func<TGetter, (Result Result, Option<TAnswer> Answer)> read, Action<TGetter, string>? prompted = null) where TGetter : class, IDisposable, new()
        => new WholeRequest<TAnswer>((_, prompt) => use(static () => new TGetter()).Bind(getter => IO.lift(() => {
            prompted?.Invoke(getter, prompt);
            configure?.Invoke(getter);
            return read(getter);
        })).Bracket());

    private static Request<(TMesh Shape, MeshDensity Density)> Meshed<TGetter, TMesh>(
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

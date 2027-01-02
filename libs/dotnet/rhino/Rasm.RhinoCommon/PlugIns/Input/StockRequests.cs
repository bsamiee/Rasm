using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Rasm.ClangSharp;
using Rasm.RhinoCommon.Bindings;
using Rasm.RhinoCommon.Documents;
using Rhino;
using Rhino.Commands;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Input;
using Rhino.Input.Custom;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.PlugIns.Input;

// --- [TYPES] ---------------------------------------------------------------------------

public enum MeshingInterface { Simple, Detailed, Scripted }

public sealed record MeshDensity(int Vertical, int Around) {
    public Option<int> CapStyle { get; init; }
}

public sealed record RadialResult<TShape, TMode>(TShape Shape, Option<TMode> Mode, Option<(int Degree, int PointCount)> Deformation) where TMode : struct, Enum;

public abstract record RadialRequest<TShape, TMode> : Request<RadialResult<TShape, TMode>> where TMode : struct, Enum {
    private protected interface IGetter : IDisposable {
        public bool AllowDeformable { get; set; }
        public bool Deformable { get; set; }
        public int DeformableDegree { get; set; }
        public int DeformablePointCount { get; set; }
        public bool UseActiveLayerLinetypeForCurves { get; set; }
        public Result Get(out TShape shape);
    }

    public TMode Mode { get; init; }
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

    private protected abstract RadialRequest<TShape, TMode> Basic { get; }
    private protected abstract Fin<rhino_shape_answer> NativeShape(RhinoDoc doc, string prompt);
    private protected abstract (Result Status, RadialResult<TShape, TMode> Answer) Managed();
    private protected abstract (TShape Shape, Option<TMode> Mode) Read(rhino_shape_answer answer);

    public sealed override IO<T> Ask<T>(RhinoDoc doc, Prompt<T> prompt, Func<RadialResult<TShape, TMode>, IO<T>> answered)
        => prompt.Run(doc, text => IO.lift(() => Asked(doc, text)), answered);

    private Fin<(Result Status, RadialResult<TShape, TMode> Answer)> Asked(RhinoDoc doc, string prompt)
        => Native.Available
            ? NativeShape(doc, prompt).Map(answer => {
                (TShape shape, Option<TMode> mode) = Read(answer);
                return ((Result)answer.result, new RadialResult<TShape, TMode>(shape, mode, Conversions.Present(answer.deformable, (answer.degree, answer.point_count))));
            })
            : (this with {
                DefaultSize = default,
                Degree = default,
                PointCount = default,
                AllowDeformable = default,
                Deformable = default,
                UseActiveLayerLinetype = default,
            }) == Basic ? Managed() : Native.Unavailable;

    private protected (Result Status, RadialResult<TShape, TMode> Answer) Managed<TGetter>(Action<TGetter> configure) where TGetter : class, IGetter, new() {
        using TGetter getter = new();
        configure(getter);
        AllowDeformable.Iter(value => getter.AllowDeformable = value);
        Deformable.Iter(value => getter.Deformable = value);
        Degree.Iter(value => getter.DeformableDegree = value);
        PointCount.Iter(value => getter.DeformablePointCount = value);
        UseActiveLayerLinetype.Iter(value => getter.UseActiveLayerLinetypeForCurves = value);
        return (getter.Get(out TShape shape), new(shape, None, Conversions.Present(getter.Deformable, (getter.DeformableDegree, getter.DeformablePointCount))));
    }

    private protected unsafe rhino_radial_request Radial(PinnedMemory held)
        => new() {
            first = held.Of(First.ToNullable()), second = held.Of(Second.ToNullable()), third = held.Of(Third.ToNullable()), default_size = held.Of(DefaultSize.ToNullable()),
            degree = held.Of(Degree.ToNullable()), point_count = held.Of(PointCount.ToNullable()), allow_deformable = held.Of(AllowDeformable.ToNullable()), deformable = held.Of(Deformable.ToNullable()),
            use_active_layer_linetype = held.Of(UseActiveLayerLinetype.ToNullable()), radius_prompt = held.Prompt(RadiusPrompt),
        };
}

public sealed record ArcRequest : RadialRequest<Arc, rhino_arc_mode> {
    private sealed class ArcGetter : GetArc, IGetter;

    public Option<Vector3d> Normal { get; init; }
    public Option<double> Angle { get; init; }
    public Option<bool> AcceptNumber { get; init; }
    public Option<string> CenterPrompt { get; init; }
    public Option<string> EndPrompt { get; init; }
    public Option<string> EndAnglePrompt { get; init; }
    public Option<string> PointOnArcPrompt { get; init; }
    public Option<string> DirectionPrompt { get; init; }

    private protected override RadialRequest<Arc, rhino_arc_mode> Basic => new ArcRequest();

    private protected override (Result Status, RadialResult<Arc, rhino_arc_mode> Answer) Managed()
        => Managed<ArcGetter>(getter => DefaultSize.Iter(size => getter.DefaultRadius = size));

    private protected override (Arc Shape, Option<rhino_arc_mode> Mode) Read(rhino_shape_answer answer)
        => (answer.data.arc, Conversions.Present(answer.mode.arc is not rhino_arc_mode.@default, answer.mode.arc));

    private protected override unsafe Fin<rhino_shape_answer> NativeShape(RhinoDoc doc, string prompt)
        => ShapeArguments.Asked(doc, prompt, rhino_shape_getter_kind.arc, held => new() {
            arc = new() {
                radial = Radial(held), center_prompt = held.Prompt(CenterPrompt), end_prompt = held.Prompt(EndPrompt), end_angle_prompt = held.Prompt(EndAnglePrompt),
                point_on_arc_prompt = held.Prompt(PointOnArcPrompt), direction_prompt = held.Prompt(DirectionPrompt),
                normal = held.Of(Normal.ToNullable()), angle = held.Of(Angle.ToNullable()), accept_number = held.Of(AcceptNumber.ToNullable()), mode = Mode,
            },
        });
}

public sealed record CircleRequest : RadialRequest<Circle, rhino_circle_mode> {
    private sealed class CircleGetter : GetCircle, IGetter;

    public Option<Plane> Plane { get; init; }
    public Option<bool> UseDiameter { get; init; }
    public Option<bool> UseDefaultSize { get; init; }
    public Option<bool> VerticalCircle { get; init; }
    public Option<bool> EnableVerticalCircle { get; init; }
    public Option<string> SecondPrompt { get; init; }
    public Option<string> ThirdPrompt { get; init; }
    public Option<string> DiameterPrompt { get; init; }
    public Option<Func<Circle, IO<Unit>>> Preview { get; init; }

    private protected override RadialRequest<Circle, rhino_circle_mode> Basic => new CircleRequest { UseDiameter = UseDiameter };

    private protected override (Result Status, RadialResult<Circle, rhino_circle_mode> Answer) Managed()
        => Managed<CircleGetter>(getter => {
            UseDiameter.Iter(diameter => getter.InDiameterMode = diameter);
            DefaultSize.Iter(size => getter.DefaultSize = size);
        });

    private protected override (Circle Shape, Option<rhino_circle_mode> Mode) Read(rhino_shape_answer answer)
        => (answer.data.circle, Conversions.Present(answer.mode.circle is not rhino_circle_mode.@default, answer.mode.circle));

    private protected override unsafe Fin<rhino_shape_answer> NativeShape(RhinoDoc doc, string prompt) {
        return Preview.Match(Some: preview => {
            using GCHandle<object> callback = new(preview);
            return Asked(new rhino_circle_preview { context = (void*)GCHandle<object>.ToIntPtr(callback), update = &Updated });
        }, None: () => Asked(default));

        Fin<rhino_shape_answer> Asked(rhino_circle_preview preview) => ShapeArguments.Asked(doc, prompt, rhino_shape_getter_kind.circle, held => new() {
            circle = new() {
                radial = Radial(held), second_prompt = held.Prompt(SecondPrompt), third_prompt = held.Prompt(ThirdPrompt), diameter_prompt = held.Prompt(DiameterPrompt),
                plane = held.Of(Plane.ToNullable()), use_diameter = held.Of(UseDiameter.ToNullable()), use_default_size = held.Of(UseDefaultSize.ToNullable()),
                vertical_circle = held.Of(VerticalCircle.ToNullable()), enable_vertical_circle = held.Of(EnableVerticalCircle.ToNullable()), mode = Mode,
                preview = preview,
            },
        });
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static unsafe rhino_status Updated(void* context, Circle* circle)
        => Native.Dispatch<Func<Circle, IO<Unit>>>(context, preview => Session.Run(preview(*circle)).Map(static _ => rhino_status.done)) is rhino_status.done
            ? rhino_status.done : rhino_status.failed;
}

internal sealed record WholeRequest<TAnswer>(Func<RhinoDoc, string, bool, IO<(Result Result, Option<TAnswer> Answer)>> Get) : Request<TAnswer> {
    public override IO<T> Ask<T>(RhinoDoc doc, Prompt<T> prompt, Func<TAnswer, IO<T>> answered)
        => prompt.Run(doc, text => Get(doc, text, prompt.Scripted), answer => IO.lift(Conversions.Required(answer, subject: prompt.Text)).Bind(answered));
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
           from answer in IO.lift(() => ShapeArguments.Asked(doc, text, rhino_shape_getter_kind.frame, _ => new() {
               frame = new() {
                   geometry = (ON_Geometry*)Interop.NativeGeometryConstPointer(geometry),
                   accept_nothing = prompt.Accepts(GetResult.Nothing), transparent_commands = prompt.TransparentCommands,
               },
           }, reference, geometry))
           select ((Result)answer.result, answer.data.frame);
}

internal sealed record DirectionRequest(Option<Point3d> Base, Option<Vector3d> Default, Option<string> SecondPrompt) : Request<Vector3d> {
    public override unsafe IO<T> Ask<T>(RhinoDoc doc, Prompt<T> prompt, Func<Vector3d, IO<T>> answered)
        => prompt.Run(doc, text => IO.lift(() => ShapeArguments.Asked(doc, text, rhino_shape_getter_kind.direction, held => new() {
            direction = new() {
                @base = held.Of(Base.ToNullable()), initial = held.Of(Default.ToNullable()), second_prompt = held.Prompt(SecondPrompt),
                accept_nothing = prompt.Accepts(GetResult.Nothing), transparent_commands = prompt.TransparentCommands,
            },
        })).Map(static answer => ((Result)answer.result, answer.data.direction)), answered);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

file static unsafe class ShapeArguments {
    internal static Fin<rhino_shape_answer> Asked(
        RhinoDoc doc, string prompt, rhino_shape_getter_kind kind, Func<PinnedMemory, rhino_shape_request._data_e__Union> data, params ReadOnlySpan<object?> owners) {
        using PinnedMemory held = new();
        return Native.Value<rhino_shape_answer>(kind, answer => {
            rhino_shape_request sent = new() { kind = kind, data = data(held), prompt = held.Prompt(prompt), document = doc.RuntimeSerialNumber };
            return NativeMethods.rhino_shape_get(&sent, answer);
        }, owners);
    }

    extension(PinnedMemory held) {
        internal rhino_text Prompt(Option<string> prompt) => prompt.Map(text => held.Prompt(LocalText.Of(text).Local)).IfNone(default(rhino_text));

        private rhino_text Prompt(string text) => new() { units = (ushort*)held.Of(text.AsMemory()), count = (nuint)text.Length };
    }
}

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

    public static Request<(Mesh Shape, (int Vertical, int Around) Density, Option<bool> QuadCaps)> Ellipsoid(
        (int Vertical, int Around) density, Option<bool> quadCaps = default, Action<GetEllipsoid>? configure = null)
        => Of(configure, getter => {
            (int vertical, int around) = density;
            bool quads = quadCaps.IfNone(noneValue: false);
            Result result = quadCaps.IsSome
                ? getter.GetMesh(ref vertical, ref around, ref quads, out Mesh shape)
                : getter.GetMesh(ref vertical, ref around, out shape);
            return Acquired(result, shape, held => (Shape: held, Density: (Vertical: vertical, Around: around), QuadCaps: quadCaps.Map(_ => quads)));
        });

    public static Request<Torus> Torus(Action<GetTorus>? configure = null)
        => Of(configure, static getter => Acquired(getter.Get(out Torus torus), torus, identity));

    public static Request<(Torus Shape, (int Vertical, int Around) Density)> Torus((int Vertical, int Around) density, Action<GetTorus>? configure = null)
        => Of(configure, getter => {
            (int vertical, int around) = density;
            return Acquired(getter.GetMesh(ref vertical, ref around, out Torus shape), shape, held => (Shape: held, Density: (Vertical: vertical, Around: around)));
        });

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

    public static Request<(System.Drawing.Rectangle Area, ViewFrame View)> Window(bool solidPen = false)
        => Of(_ => Acquired(RhinoGet.Get2dRectangle(solidPen, out System.Drawing.Rectangle area, out RhinoView view), view, held => (Area: area, View: ViewFrame.Of(held.ActiveViewport))));

    public static Request<Plane> Frame(ObjectRequest objects, Option<string> objectPrompt = default) => new FrameRequest(objects, objectPrompt);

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
        => new WholeRequest<(MeshingParameters Parameters, MeshingInterface Interface)>((doc, _, scripted) => IO.lift(() => {
            (MeshingParameters asked, int style) = (parameters, (int)(scripted ? MeshingInterface.Scripted : shown));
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
        => new WholeRequest<Point3d>((doc, prompt, _) => IO.lift(() => Acquired(RhinoGet.GetPointOnMesh(doc, mesh, prompt, acceptNothing, out Point3d point), point, identity)));

    // --- [GETTERS]

    private static Request<TAnswer> Of<TAnswer>(Func<string, (Result Result, Option<TAnswer> Answer)> get) => new WholeRequest<TAnswer>((_, prompt, _) => IO.lift(() => get(prompt)));

    private static Request<TAnswer> Of<TGetter, TAnswer>(
        Action<TGetter>? configure, Func<TGetter, (Result Result, Option<TAnswer> Answer)> read, Action<TGetter, string>? prompted = null) where TGetter : class, IDisposable, new()
        => new WholeRequest<TAnswer>((_, prompt, _) => use(static () => new TGetter()).Bind(getter => IO.lift(() => {
            prompted?.Invoke(getter, prompt);
            configure?.Invoke(getter);
            return read(getter);
        })).Bracket());

    private static Request<(TMesh Shape, MeshDensity Density)> Meshed<TGetter, TMesh>(
        MeshDensity density, Action<TGetter>? configure, Func<TGetter, MeshGetter<TMesh>> meshed, Func<TGetter, CappedMeshGetter<TMesh>> capped)
        where TGetter : class, IDisposable, new()
        => Of(configure, getter => {
            (int vertical, int around, int cap) = (density.Vertical, density.Around, density.CapStyle.IfNone(noneValue: 0));
            Result result = density.CapStyle.IsSome
                ? capped(getter)(ref vertical, ref around, ref cap, out TMesh shape)
                : meshed(getter)(ref vertical, ref around, out shape);
            return Acquired(result, shape, held => (Shape: held, Density: new MeshDensity(vertical, around) { CapStyle = density.CapStyle.Map(_ => cap) }));
        });

    private static (Result Result, Option<TAnswer> Answer) Acquired<T, TAnswer>(Result result, T? output, Func<T, TAnswer> read, IDisposable? reference = null)
        => result is Result.Success && output is { } held
            ? (result, Some(read(held)))
            : Calls.Disposed(Seq(output as IDisposable, reference)).Return((result, Option<TAnswer>.None));

    private static string Worded(Option<string> prompt) => Conversions.Unset(prompt.Map(static text => LocalText.Of(text).Local));
}

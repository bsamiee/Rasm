using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.UI;
using Rhino;
using Rhino.Commands;
using Rhino.DocObjects;
using Rhino.Input.Custom;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Input;

// --- [TYPES] ---------------------------------------------------------------------------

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

    private protected abstract Fin<(Result Status, TShape Shape, bool Deformable, int Degree, int Count)> Managed();

    private protected (bool Allow, bool Deformable, int Degree, int Count, bool Linetype) Deforming(bool allow, bool deformable, int degree, int count, bool linetype)
        => (AllowDeformable.IfNone(allow), Deformable.IfNone(deformable), Degree.IfNone(degree), PointCount.IfNone(count), UseActiveLayerLinetype.IfNone(linetype));

    private protected abstract Fin<rhino_shape_answer> Acquire(RhinoDoc doc, string prompt, rhino_radial_request radial);

    private protected abstract TShape Shape(rhino_shape_answer answer);

    public sealed override IO<T> Ask<T>(RhinoDoc doc, Prompt<T> prompt, Func<(TShape Shape, Option<(int Degree, int PointCount)> Deformation), IO<T>> answered)
        => prompt.Run(doc, text => IO.lift(() => Native.Available
            ? WithRadial(doc, text).Map(answer => (Status: (Result)answer.result, Shape: Shape(answer), Deformable: answer.deformable, Degree: answer.degree, Count: answer.point_count))
            : First.IsNone && Second.IsNone && Third.IsNone && RadiusPrompt.IsNone ? Managed() : Native.Unavailable)
            .Map(static answer => (answer.Status, (answer.Shape, Conversions.Present(answer.Deformable, (answer.Degree, answer.Count))))), answered);

    private unsafe Fin<rhino_shape_answer> WithRadial(RhinoDoc doc, string prompt) {
        Point3d first;
        Point3d second;
        Point3d third;
        double size;
        int degree;
        int count;
        bool allow;
        bool deformable;
        bool linetype;
        string? radius = NativeShape.Text(RadiusPrompt);
        fixed (char* text = radius) {
            return Acquire(doc, prompt, new rhino_radial_request {
                first = NativeShape.Stored(First, &first),
                second = NativeShape.Stored(Second, &second),
                third = NativeShape.Stored(Third, &third),
                default_size = NativeShape.Stored(DefaultSize, &size),
                degree = NativeShape.Stored(Degree, &degree),
                point_count = NativeShape.Stored(PointCount, &count),
                allow_deformable = NativeShape.Stored(AllowDeformable, &allow),
                deformable = NativeShape.Stored(Deformable, &deformable),
                use_active_layer_linetype = NativeShape.Stored(UseActiveLayerLinetype, &linetype),
                radius_prompt = NativeShape.Pinned(text, radius),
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

    private protected override Fin<(Result Status, Arc Shape, bool Deformable, int Degree, int Count)> Managed()
        => Mode.ForAll(static mode => mode is ArcMode.Default) && Normal.IsNone && Angle.IsNone && AcceptNumber.IsNone
            && CenterPrompt.IsNone && EndPrompt.IsNone && EndAnglePrompt.IsNone && PointOnArcPrompt.IsNone && DirectionPrompt.IsNone
            ? Stock() : Native.Unavailable;

    private (Result, Arc, bool, int, int) Stock() {
        using GetArc getter = new();
        DefaultSize.Iter(size => getter.DefaultRadius = size);
        (getter.AllowDeformable, getter.Deformable, getter.DeformableDegree, getter.DeformablePointCount, getter.UseActiveLayerLinetypeForCurves) = Deforming(
            getter.AllowDeformable, getter.Deformable, getter.DeformableDegree, getter.DeformablePointCount, getter.UseActiveLayerLinetypeForCurves);
        return (getter.Get(out Arc arc), arc, getter.Deformable, getter.DeformableDegree, getter.DeformablePointCount);
    }

    private protected override Arc Shape(rhino_shape_answer answer) => answer.data.arc;

    private protected override unsafe Fin<rhino_shape_answer> Acquire(RhinoDoc doc, string prompt, rhino_radial_request radial) {
        Vector3d normal;
        double angle;
        bool number;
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
                        normal = NativeShape.Stored(Normal, &normal),
                        angle = NativeShape.Stored(Angle, &angle),
                        accept_number = NativeShape.Stored(AcceptNumber, &number),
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

    private protected override Fin<(Result Status, Circle Shape, bool Deformable, int Degree, int Count)> Managed()
        => Mode.ForAll(static mode => mode is CircleMode.Default) && Plane.IsNone && UseDefaultSize.IsNone && VerticalCircle.IsNone
            && EnableVerticalCircle.IsNone && SecondPrompt.IsNone && ThirdPrompt.IsNone && DiameterPrompt.IsNone
            ? Stock() : Native.Unavailable;

    private (Result, Circle, bool, int, int) Stock() {
        using GetCircle getter = new();
        UseDiameter.Iter(diameter => getter.InDiameterMode = diameter);
        DefaultSize.Iter(size => getter.DefaultSize = size);
        (getter.AllowDeformable, getter.Deformable, getter.DeformableDegree, getter.DeformablePointCount, getter.UseActiveLayerLinetypeForCurves) = Deforming(
            getter.AllowDeformable, getter.Deformable, getter.DeformableDegree, getter.DeformablePointCount, getter.UseActiveLayerLinetypeForCurves);
        return (getter.Get(out Circle circle), circle, getter.Deformable, getter.DeformableDegree, getter.DeformablePointCount);
    }

    private protected override Circle Shape(rhino_shape_answer answer) => answer.data.circle;

    private protected override unsafe Fin<rhino_shape_answer> Acquire(RhinoDoc doc, string prompt, rhino_radial_request radial) {
        Plane plane;
        bool diameterMode;
        bool size;
        bool vertical;
        bool verticalOption;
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
                        plane = NativeShape.Stored(Plane, &plane),
                        use_diameter = NativeShape.Stored(UseDiameter, &diameterMode),
                        use_default_size = NativeShape.Stored(UseDefaultSize, &size),
                        vertical_circle = NativeShape.Stored(VerticalCircle, &vertical),
                        enable_vertical_circle = NativeShape.Stored(EnableVerticalCircle, &verticalOption),
                        mode = Mode.Map(static mode => (rhino_circle_mode)mode).IfNone(rhino_circle_mode.@default),
                    },
                },
            });
        }
    }
}

public sealed record FrameRequest(ObjectRequest Objects) : Request<Plane> {
    public Option<string> ObjectPrompt { get; init; }

    public override IO<T> Ask<T>(RhinoDoc doc, Prompt<T> prompt, Func<Plane, IO<T>> answered)
        => IO.lift(() => Conversions.Present(Native.Available, unit).ToFin(Native.Unavailable))
            .Bind(_ => Objects.Ask(doc, prompt with { Text = ObjectPrompt.IfNone(prompt.Text) }, picked => picked switch {
                [var reference] => prompt.Run(doc, text => Acquired(doc, text, prompt, reference), answered),
                _ => IO.fail<T>(Fault.Of(RhinoReason.Mismatched, picked.Count)),
            }));

    private static unsafe IO<(Result Result, Plane Shape)> Acquired<T>(RhinoDoc doc, string text, Prompt<T> prompt, ObjRef reference)
        => from geometry in Scopes.Acquired(Calls.Of(() => (GeometryBase?)reference.Face() ?? reference.Geometry()))
           from answer in IO.lift(() => NativeShape.Acquire(doc, text, new rhino_shape_request {
               kind = rhino_shape_getter_kind.frame,
               data = new() {
                   frame = new() {
                       geometry = (ON_Geometry*)Interop.NativeGeometryConstPointer(geometry),
                       accept_nothing = prompt.Accepts.Nothing.IsSome,
                       transparent_commands = prompt.TransparentCommands,
                   },
               },
           }, reference, geometry))
           select ((Result)answer.result, answer.data.frame);
}

public sealed record DirectionRequest(Option<Point3d> Base = default) : Request<Vector3d> {
    public Option<Vector3d> Default { get; init; }
    public Option<string> SecondPrompt { get; init; }

    public override IO<T> Ask<T>(RhinoDoc doc, Prompt<T> prompt, Func<Vector3d, IO<T>> answered)
        => prompt.Run(doc, text => IO.lift(() => Acquired(doc, text, prompt)).Map(static answer => ((Result)answer.result, answer.data.direction)), answered);

    private unsafe Fin<rhino_shape_answer> Acquired<T>(RhinoDoc doc, string shown, Prompt<T> prompt) {
        Point3d start;
        Vector3d initial;
        string? second = NativeShape.Text(SecondPrompt);
        fixed (char* text = second) {
            return NativeShape.Acquire(doc, shown, new rhino_shape_request {
                kind = rhino_shape_getter_kind.direction,
                data = new() {
                    direction = new() {
                        @base = NativeShape.Stored(Base, &start),
                        initial = NativeShape.Stored(Default, &initial),
                        second_prompt = NativeShape.Pinned(text, second),
                        accept_nothing = prompt.Accepts.Nothing.IsSome,
                        transparent_commands = prompt.TransparentCommands,
                    },
                },
            });
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class NativeShape {
    internal static unsafe T* Stored<T>(Option<T> value, T* slot) where T : unmanaged {
        *slot = value.IfNone(default(T));
        return value.IsSome ? slot : null;
    }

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

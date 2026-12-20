using Rasm.RhinoCommon.Widgets.Interaction;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Hosts;
using Rasm.Traversals;
using Rasm.Skia.Editing;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Input;
using Rhino.Input.Custom;
using Rhino.UI.Gumball;
using UnitsNet;

namespace Rasm.RhinoCommon.Input.Gumballs;

// --- [TYPES] ---------------------------------------------------------------------------

[Flags]
public enum GumballMenu {
    None = (int)rhino_gumball_menu_flags.none,
    Relocate = (int)rhino_gumball_menu_flags.relocate,
    Snappy = (int)rhino_gumball_menu_flags.snappy_on,
    Smooth = (int)rhino_gumball_menu_flags.snappy_off,
    Reset = (int)rhino_gumball_menu_flags.reset,
    AlignObject = (int)rhino_gumball_menu_flags.align_object,
    AlignConstructionPlane = (int)rhino_gumball_menu_flags.align_cplane,
    AlignWorld = (int)rhino_gumball_menu_flags.align_world,
    DragStrength = (int)rhino_gumball_menu_flags.drag_strength,
    DragStrengthPopup = (int)rhino_gumball_menu_flags.drag_strength_popup,
    AutoReset = (int)rhino_gumball_menu_flags.auto_reset,
    AlignView = (int)rhino_gumball_menu_flags.align_view,
}

public enum GumballDragStyle {
    Host = (int)rhino_gumball_drag_style.host,
    Smooth = (int)rhino_gumball_drag_style.smooth,
    Snappy = (int)rhino_gumball_drag_style.snappy,
}

// --- [MODELS] --------------------------------------------------------------------------

public closed record GumballDirections {
    public abstract Vector3d Normal { get; init; }

    public sealed record Compass(Vector3d East, Vector3d West, Vector3d North, Vector3d South, Vector3d Normal) : GumballDirections;

    public sealed record Edges(Vector3d Normal, Seq<Vector3d> Along) : GumballDirections;

    internal Seq<Option<Vector3d>> Axes
        => this switch {
            Compass held => Seq(held.East, held.West, held.North, held.South, held.Normal).Map(static axis => Conversions.Present(Usable(axis), axis)),
            Edges held => Seq(Option<Vector3d>.None, None, None, None, Some(held.Normal)) + held.Along.Map(static axis => Conversions.Present(Usable(axis), axis)),
        };

    public static Option<GumballDirections> Of(GripObject grip)
        => grip.GetGripDirections(out Vector3d u, out Vector3d v, out Vector3d normal) && Usable(normal)
            ? Some((grip.Owner?.Geometry is SubD subd ? Optional(subd.Vertices.Find(grip.SubDComponentId)) : None)
                .Filter(static vertex => vertex is not { IsSmooth: true, EdgeCount: 4, FaceCount: 4 })
                .Map<GumballDirections>(vertex => new Edges(normal, toSeq(vertex.Edges)
                    .Map(edge => (edge.VertexFrom.Id == vertex.Id ? edge.VertexTo : edge.VertexFrom).ControlNetPoint - vertex.ControlNetPoint)
                    .Strict()))
                .IfNone(() => new Compass(Toward(grip, 1, 0, u), Toward(grip, -1, 0, -u), Toward(grip, 0, 1, v), Toward(grip, 0, -1, -v), normal)))
            : None;

    private static Vector3d Toward(GripObject grip, int r, int s, Vector3d tangent)
        => (Optional(grip.NeighborGrip(r, s, 0, wrap: false)).Map(next => next.CurrentLocation - grip.CurrentLocation).Filter(Usable)
            || Optional(grip.NeighborGrip(-r, -s, 0, wrap: false)).Map(opposite => grip.CurrentLocation - opposite.CurrentLocation).Filter(Usable)).IfNone(tangent);

    internal Plane At(Point3d point)
        => Axes.Choose(static axis => axis).Map(along => Vector3d.CrossProduct(Normal, along))
            .Choose(cross => Conversions.Present(Usable(cross), new Plane(point, Vector3d.CrossProduct(cross, Normal), cross)))
            .Find(static plane => plane.IsValid).IfNone(() => new Plane(point, Normal));

    private static bool Usable(Vector3d direction) => direction.IsValid && !direction.IsZero;
}

public sealed record GumballSnap {
    public Option<UnitsNet.Length> Step { get; init; }
    public Option<Angle> Turn { get; init; }
    public Option<double> ScaleStep { get; init; }
    public Option<bool> Objects { get; init; }
    public bool PreferGeometry { get; init; }

    internal bool IsConfigured => Step.IsSome || Turn.IsSome || ScaleStep.IsSome || Objects.IsSome || PreferGeometry;

    internal Fin<Unit> Checked => (Positive(Step), Positive(Turn), ScaleStep.Traverse(static step =>
        Fault.Unless(double.IsFinite(step) && step > 0d, RhinoReason.OutOfRange, step)).As()).Apply(static (_, _, _) => unit).As();

    private static Fin<Option<Unit>> Positive<TQuantity>(Option<TQuantity> stated) where TQuantity : IQuantity
        => stated.Traverse(static step => Fault.Unless(QuantityValue.IsFinite(step.Value) && QuantityValue.IsPositive(step.Value), RhinoReason.OutOfRange, step)).As();
}

public closed record GumballPick {
    public sealed record Handle(GumballMode Mode) : GumballPick;

    public sealed record Direction(int Index, Vector3d Along) : GumballPick;
}

public sealed record GumballMove(Transform Moved, GumballFrame Frame, GumballPick By) {
    public Option<string> Command { get; init; }
    public bool Relocating { get; init; }
}

public sealed record GumballAppearance {

    // --- [SETTINGS]

    public GumballAppearanceSettings Settings { get; init; } = new();
    public Option<Axes> Extrude { get; init; }
    public Option<Axes> Cut { get; init; }
    public Option<Axes> Extend { get; init; }
    public Option<double> PlaneVisibilityAngle { get; init; }
    public Option<int> ExtrudeBallSize { get; init; }

    internal bool RequiresNative => Extrude.IsSome || Cut.IsSome || Extend.IsSome || PlaneVisibilityAngle.IsSome || ExtrudeBallSize.IsSome;

    // --- [LOWERING]

    private static readonly Seq<(Func<GumballAppearanceSettings, bool> Enabled, rhino_gumball_control_flags Flag)> s_controls = [
        (static settings => settings.RelocateEnabled, rhino_gumball_control_flags.relocate),
        (static settings => settings.MenuEnabled, rhino_gumball_control_flags.menu),
        (static settings => settings.TranslateXEnabled, rhino_gumball_control_flags.translate_x),
        (static settings => settings.TranslateYEnabled, rhino_gumball_control_flags.translate_y),
        (static settings => settings.TranslateZEnabled, rhino_gumball_control_flags.translate_z),
        (static settings => settings.TranslateXYEnabled, rhino_gumball_control_flags.translate_xy),
        (static settings => settings.TranslateYZEnabled, rhino_gumball_control_flags.translate_yz),
        (static settings => settings.TranslateZXEnabled, rhino_gumball_control_flags.translate_zx),
        (static settings => settings.RotateXEnabled, rhino_gumball_control_flags.rotate_x),
        (static settings => settings.RotateYEnabled, rhino_gumball_control_flags.rotate_y),
        (static settings => settings.RotateZEnabled, rhino_gumball_control_flags.rotate_z),
        (static settings => settings.ScaleXEnabled, rhino_gumball_control_flags.scale_x),
        (static settings => settings.ScaleYEnabled, rhino_gumball_control_flags.scale_y),
        (static settings => settings.ScaleZEnabled, rhino_gumball_control_flags.scale_z),
    ];

    internal rhino_gumball_appearance Lowered
        => new() {
            sizes = new() {
                radius = Settings.Radius,
                tip_length = Settings.ArrowHeadLength,
                tip_width = Settings.ArrowHeadWidth,
                scale_handle_size = Settings.ScaleGripSize,
                plane_location = Settings.PlanarTranslationGripCorner,
                plane_size = Settings.PlanarTranslationGripSize,
                axis_thickness = Settings.AxisThickness,
                arc_thickness = Settings.ArcThickness,
                menu_ball_location = Settings.MenuDistance,
                menu_ball_size = Settings.MenuSize,
                plane_visibility_angle = PlaneVisibilityAngle.IfNone(static () => GumballSettings.PlaneVisibilityAngle),
                extrude_ball_size = ExtrudeBallSize.IfNone(static () => GumballSettings.ExtrudeBallSize),
            },
            x_axis_color = Native.Argb(Settings.ColorX),
            y_axis_color = Native.Argb(Settings.ColorY),
            z_axis_color = Native.Argb(Settings.ColorZ),
            menu_ball_color = Native.Argb(Settings.ColorMenuButton),
            controls = (rhino_gumball_control_flags)(Masked(Extrude) * (uint)rhino_gumball_control_flags.extrude_x)
                | s_controls.Filter(row => row.Enabled(Settings)).Fold(rhino_gumball_control_flags.none, static (flags, row) => flags | row.Flag),
            free_translate = Settings.FreeTranslate,
            cut_axes = Masked(Cut),
            extend_axes = Masked(Extend),
        };

    private static uint Masked(Option<Axes> axes) => axes.Map(static held => held.Mask).IfNone(0U);
}

public sealed record GumballRequest(GumballFrame Frame, Seq<Guid> Objects) : Request<GumballMove> {
    public GumballAppearance Appearance { get; init; } = new();
    public GumballSnap Snap { get; init; } = new();
    public Option<GumballDirections> Directions { get; init; }
    public Option<Transform> PreTransform { get; init; }
    public GumballMenu Menu { get; init; } = GumballMenu.None;
    public GumballDragStyle Style { get; init; }
    public bool Whole { get; init; }
    public Option<Func<GumballMove, Widget>> Preview { get; init; }

    public static IO<GumballRequest> ForGrip(GripObject grip)
        => IO.lift(() =>
            from directions in GumballDirections.Of(grip).ToFin(Fault.Of(RhinoReason.Unsupported, (grip.OwnerId, grip.Index)))
            let plane = directions.At(grip.CurrentLocation)
            from valid in Fault.Unless(plane.IsValid, RhinoReason.Invalid, plane)
            select new GumballRequest(new GumballFrame { Plane = plane }, []) { Directions = Some(directions) }).OnMainThread;

    public static IO<GumballRequest> ForGrip(RhinoDoc doc, GripReference grip) => grip.Find(doc).Bind(ForGrip);

    internal override IO<T> Ask<T>(RhinoDoc doc, Asked<T> asked, Func<GumballMove, IO<T>> answered)
        => (from steps in IO.lift(Snap.Checked)
            let stepped = Directions.IsSome || Snap.IsConfigured || Style is not GumballDragStyle.Host || Menu is not GumballMenu.None
            let requiresNative = Whole || stepped || Appearance.RequiresNative
            from paired in IO.lift(Fault.Unless(!Whole || !stepped, RhinoReason.Invalid, (nameof(Whole), Directions, Snap, Menu)))
            from accepted in IO.lift(Fault.Unless(!requiresNative || asked.Bare, RhinoReason.Unsupported, asked.Text))
            from framed in IO.lift(Fault.Unless(Frame.Plane.IsValid && Frame.ScaleGripDistance.IsValid && Enum.IsDefined(Frame.ScaleMode), RhinoReason.Invalid, Frame))
            from placed in IO.lift(Fault.Unless(PreTransform.ForAll(static transform => transform.IsValid), RhinoReason.Invalid, PreTransform))
            from interactive in IO.lift(() => Fault.Unless(!doc.IsHeadless, RhinoReason.Unsupported, doc.RuntimeSerialNumber))
            from objects in toSeq(Objects.Distinct()).MapM(id => IO.lift(() => Conversions.Required(doc.Objects.FindId(id), subject: id)))
            let space = objects.Head.Map(static held => held.Attributes.Space).IfNone(() => doc.ActiveSpace)
            from compatible in IO.lift(Fault.Unless(objects.ForAll(held => held.Attributes.Space == space), RhinoReason.Mismatched, Objects))
            from answer in requiresNative || (asked.Bare && Native.Available)
                ? asked.Refused(PromptWake.Wait(doc, _ => Dragged(doc, asked.Shown, space, objects.Map(static held => held.Id))).Bind(answered))
                : Conducted(doc, asked, answered, space, objects)
            select answer).OnMainThread;

    // --- [NATIVE]

    private unsafe IO<GumballMove> Dragged(RhinoDoc doc, string prompt, ActiveSpace space, Seq<Guid> objects)
        => (from available in IO.lift(() => Fault.Unless(Native.Available, RhinoReason.Unavailable, doc.RuntimeSerialNumber))
            from units in DocumentUnits.Read(doc, space is ActiveSpace.PageSpace ? Space.Page : Space.Model)
            let axes = Directions.Map(static held => held.Axes.Strict()).IfNone(Seq<Option<Vector3d>>())
            from canvas in Preview.Traverse(draw => Canvas.Open(doc, draw, axes)).As()
            from drag in IO.lift(() => Native.Rows<rhino_gumball_drag, rhino_text, string>(
                (doc.RuntimeSerialNumber, objects), Native.Text, (moved, rows) => Run(doc, units, prompt, axes, objects, canvas, moved, rows), doc))
            select Raised(drag.Value, axes) with {
                Command = drag.Rows.Head.Bind(Conversions.Present),
            }).Bracket();

    private static GumballMove Raised(rhino_gumball_drag move, Seq<Option<Vector3d>> axes)
        => new(move.xform, GumballFrames.Raised(move.frame), Conversions.Present(move.direction).Bind(index => axes.At(index).Flatten()
            .Map<GumballPick>(along => new GumballPick.Direction(index, along))).IfNone(() => new GumballPick.Handle(move.mode))) {
            Relocating = move.relocating is not 0u,
        };

    private unsafe rhino_status Run(RhinoDoc doc, DocumentUnits units, string prompt, Seq<Option<Vector3d>> axes, Seq<Guid> objects, Option<Canvas> canvas, rhino_gumball_drag* moved, rhino_rows command)
        => Native.Sent(PreTransform, pre => Native.Sent(prompt, text =>
            canvas.Match(Some: held => Drawn(held, feedback => Send(doc, units, axes, objects, pre, text, feedback, moved, command)),
                None: () => Send(doc, units, axes, objects, pre, text, default, moved, command))));

    private static unsafe rhino_status Drawn(Canvas canvas, Func<rhino_gumball_preview, rhino_status> drag)
        => Session.Run(Native.Call<rhino_status>(canvas.Shown.Handle, (session, result) => {
            using GCHandle<object> held = new(new PreviewContext(canvas, (nint)session));
            *result = drag(new() { update = &Prepared, draw = &Painted, context = (void*)GCHandle<object>.ToIntPtr(held) });
            return rhino_status.done;
        })).IfFail(static error => Session.Failed(error).Return(rhino_status.failed));

    private unsafe rhino_status Send(RhinoDoc doc, DocumentUnits units, Seq<Option<Vector3d>> axes, Seq<Guid> objects, Transform* placed, rhino_text prompt, rhino_gumball_preview preview, rhino_gumball_drag* moved, rhino_rows command) {
        ReadOnlySpan<Guid> targets = objects.AsSpan();
        ReadOnlySpan<Vector3d> directions = axes.Map(Conversions.Unset).AsSpan();
        fixed (Guid* ids = targets)
        fixed (Vector3d* vectors = directions) {
            rhino_gumball gumball = new() {
                frame = GumballFrames.Lowered(Frame),
                appearance = Appearance.Lowered,
                objects = ids,
                directions = vectors,
                object_count = (nuint)targets.Length,
                direction_count = (nuint)directions.Length,
                move_step = Snap.Step.Map(step => Quantities.As(step, units.Length)).IfNone(0d),
                turn_step = Snap.Turn.Map(static turn => turn.Radians.ToDouble()).IfNone(0d),
                scale_step = Snap.ScaleStep.IfNone(0d),
                document = doc.RuntimeSerialNumber,
                menu = (rhino_gumball_menu_flags)Menu,
                kind = Whole ? rhino_gumball_drag_kind.whole : rhino_gumball_drag_kind.stepped,
                object_snap = Snap.Objects.Map(static enabled => enabled ? rhino_gumball_object_snap.on : rhino_gumball_object_snap.off)
                    .IfNone(rhino_gumball_object_snap.host),
                style = (rhino_gumball_drag_style)Style,
                prefer_geometry = Snap.PreferGeometry,
                preview = preview,
                pre_transform = placed,
                prompt = prompt,
            };
            return HostNative.rhino_gumball_drag_run(&gumball, moved, command);
        }
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static unsafe rhino_status Prepared(void* context, rhino_gumball_drag* drag)
        => Native.Dispatch<PreviewContext>(context, held => Session.Run(held.Canvas.Update(*drag)).IfFail(static error => Session.Failed(error).Return(rhino_status.failed)));

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static unsafe rhino_status Painted(void* context, void* pipeline)
        => Native.Dispatch<PreviewContext>(context, held => held.Canvas.Shown.Handle is { pool: not 0 } handle
            ? HostNative.rhino_display_list_draw((rhino_session*)held.Session, handle, pipeline)
            : rhino_status.done);

    // --- [MANAGED]

    private IO<T> Conducted<T>(RhinoDoc doc, Asked<T> asked, Func<GumballMove, IO<T>> answered, ActiveSpace space, Seq<RhinoObject> objects)
        => (from redraw in Scopes.Released(IO.lift(doc.Views.Redraw))
            from gumball in use(static () => new GumballObject())
            from framed in IO.lift(() => gumball.Frame = Frame)
            from conduit in use(() => new GumballDisplayConduit(space))
            from based in IO.lift(() => conduit.SetBaseGumball(gumball, Appearance.Settings))
            from pre in IO.lift(() => PreTransform.Iter(transform => conduit.PreTransform = transform))
            from enabled in Scopes.Changed(() => conduit.Enabled, enabled => conduit.Enabled = enabled, value: true)
            from answer in Moved(doc, asked, answered, conduit, objects)
            select answer).Bracket();

    private IO<T> Moved<T>(RhinoDoc doc, Asked<T> asked, Func<GumballMove, IO<T>> answered, GumballDisplayConduit conduit, Seq<RhinoObject> objects) {
        bool Picked() => conduit.PickResult.Mode is not (GumballMode.None or GumballMode.Menu);
        void Update(RhinoViewport viewport, Point3d point, System.Drawing.Point window) {
            conduit.CheckShiftAndControlKeys();
            Option<Point2d> client = window.X == RhinoMath.UnsetIntIndex || window.Y == RhinoMath.UnsetIntIndex
                ? Viewports.ScreenTransform(viewport).Bind(screen => Viewports.ClientPoint(screen, point)) : Some(new Point2d(window.X, window.Y));
            client.Bind(at => Viewports.Sight(viewport, at)).Iter(ray => ignore(conduit.UpdateGumball(point, ray)));
        }

        IO<T> Finished(GetPoint getter) => IO.lift(() => Fault.Unless(Picked(), RhinoReason.Declined, asked.Text))
            .Bind(_ => IO.lift(() => {
                Optional(getter.View() ?? doc.Views.ActiveView).Filter(_ => !getter.GotDefault()).Iter(view => Update(view.ActiveViewport, getter.Point(), getter.Point2d()));
                return Move(conduit);
            })).Bind(answered);
        PointRequest request = new() {
            Handlers = [
                PointHandler.MouseDown(args => when(conduit.PickResult.Mode is GumballMode.None,
                    Picks.Within(args.Viewport, new PickRequest(new PickRegion.At(args.WindowPoint)), context => IO.lift(() => {
                        conduit.PickResult.SetToDefault();
                        return ignore(conduit.PickGumball(context, args.Source));
                    }))).As()),
                PointHandler.MouseMove(args => when(Picked(), IO.lift(() => Update(args.Viewport, args.Point, args.WindowPoint))).As()),
            ],
            Preview = Preview.Map<Func<PointMove, Widget>>(show => _ => Picked() ? show(Move(conduit)) : Widget.Empty),
        };
        return request.Asked<GetPoint, T>(doc, asked,
            hovered => objects.IsEmpty ? new GetPoint() : new TransformGetter(doc, request.Guide, (_, _) => ObjectTransform(conduit), hovered),
            (getter, release) => getter is TransformGetter transform
                ? Scopes.Changed(() => transform.ObjectList.DisplayFeedbackEnabled, enabled => transform.ObjectList.DisplayFeedbackEnabled = enabled, value: true)
                    .Bind(_ => IO.lift(() => objects.Iter(transform.ObjectList.Add))).Bind(_ => IO.lift(() => transform.Get(release))).Bracket()
                : IO.lift(() => getter.Get(release)),
            (getter, _) => new Route<T>(GetResult.Point, Finished(getter)));
    }

    private static Transform ObjectTransform(GumballDisplayConduit conduit) => conduit.InRelocate ? conduit.PreTransform : conduit.TotalTransform;

    private static GumballMove Move(GumballDisplayConduit conduit)
        => new(ObjectTransform(conduit), conduit.Gumball.Frame, new GumballPick.Handle(conduit.PickResult.Mode)) { Relocating = conduit.InRelocate };

    // --- [PREVIEW]

    private sealed record PreviewContext(Canvas Canvas, nint Session);

    private sealed record Canvas(Atom<Option<GumballMove>> State, ShownWidget Shown, Seq<Option<Vector3d>> Axes) {
        internal static IO<Canvas> Open(RhinoDoc doc, Func<GumballMove, Widget> draw, Seq<Option<Vector3d>> axes)
            => from state in atomIO(Option<GumballMove>.None)
               from source in IO.lift(() => StateSource.Held(state))
               from shown in new WidgetDefinition<Atom<Option<GumballMove>>>(held => held.Value.Value.Map(draw).IfNone(Widget.Empty))
                   .Show(new WidgetSource<Atom<Option<GumballMove>>>.State(source, new WidgetHost.Drawn(doc)))
               select new Canvas(state, shown, axes);

        internal IO<rhino_status> Update(rhino_gumball_drag drag)
            => from previous in State.ValueIO
               let move = Some(Raised(drag, Axes))
               from pointed in when(previous != move, State.SwapIO(_ => move).Bind(_ => Shown.Refreshed)).As()
               select rhino_status.done;
    }
}

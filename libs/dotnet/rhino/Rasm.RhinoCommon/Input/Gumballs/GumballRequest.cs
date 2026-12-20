using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Hosts;
using Rasm.RhinoCommon.Widgets.Interaction;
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

public sealed record GumballAppearance {

    // --- [SETTINGS]

    public GumballAppearanceSettings Settings { get; init; } = new();
    public Option<Axes> Extrude { get; init; }
    public Option<Axes> Cut { get; init; }
    public Option<Axes> Extend { get; init; }
    public Option<double> PlaneVisibilityAngle { get; init; }
    public Option<int> ExtrudeBallSize { get; init; }

    internal bool RequiresNative => Extrude.IsSome || Cut.IsSome || Extend.IsSome || PlaneVisibilityAngle.IsSome || ExtrudeBallSize.IsSome;

    internal GumballAppearanceSettings Managed => !Settings.MenuEnabled ? Settings : new() {
        RelocateEnabled = Settings.RelocateEnabled,
        MenuEnabled = false,
        TranslateXEnabled = Settings.TranslateXEnabled,
        TranslateYEnabled = Settings.TranslateYEnabled,
        TranslateZEnabled = Settings.TranslateZEnabled,
        TranslateXYEnabled = Settings.TranslateXYEnabled,
        TranslateYZEnabled = Settings.TranslateYZEnabled,
        TranslateZXEnabled = Settings.TranslateZXEnabled,
        RotateXEnabled = Settings.RotateXEnabled,
        RotateYEnabled = Settings.RotateYEnabled,
        RotateZEnabled = Settings.RotateZEnabled,
        ScaleXEnabled = Settings.ScaleXEnabled,
        ScaleYEnabled = Settings.ScaleYEnabled,
        ScaleZEnabled = Settings.ScaleZEnabled,
        FreeTranslate = Settings.FreeTranslate,
        ColorX = Settings.ColorX,
        ColorY = Settings.ColorY,
        ColorZ = Settings.ColorZ,
        ColorMenuButton = Settings.ColorMenuButton,
        Radius = Settings.Radius,
        ArrowHeadLength = Settings.ArrowHeadLength,
        ArrowHeadWidth = Settings.ArrowHeadWidth,
        ScaleGripSize = Settings.ScaleGripSize,
        PlanarTranslationGripCorner = Settings.PlanarTranslationGripCorner,
        PlanarTranslationGripSize = Settings.PlanarTranslationGripSize,
        AxisThickness = Settings.AxisThickness,
        ArcThickness = Settings.ArcThickness,
        MenuDistance = Settings.MenuDistance,
        MenuSize = Settings.MenuSize,
    };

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
    public Seq<GumballSubject> Subjects { get; init; }
    public Option<ViewportTarget> Viewport { get; init; }
    public Option<Axes> ScaleAxes { get; init; }
    public bool MeasureScale { get; init; } = true;
    public bool GeometryActions { get; init; }
    private uint DerivedScaleAxes { get; init; }
    private Option<Axes> FrameExtension { get; init; }

    public static GumballRequest For(GumballPlacedFrame placement)
        => new(placement.Frame, []) {
            Subjects = placement.Subjects,
            Viewport = placement.Viewport.Map<ViewportTarget>(static id => new ViewportTarget.Id(id)),
            DerivedScaleAxes = placement.DerivedScaleAxes,
            FrameExtension = placement.Extend,
            MeasureScale = false,
        };

    public static IO<GumballRequest> ForGrip(GripObject grip, GumballGripDirections policy = GumballGripDirections.ControlPolygon, bool wrap = false)
        => IO.lift(() =>
            from directions in GumballDirections.Of(grip, policy, wrap).ToFin(Fault.Of(RhinoReason.Unsupported, (grip.OwnerId, grip.Index)))
            from plane in directions.At(grip.CurrentLocation).ToFin(Fault.Of(RhinoReason.Invalid, grip.CurrentLocation))
            select new GumballRequest(new GumballFrame { Plane = plane }, []) { Directions = Some(directions) }).OnMainThread;

    public static IO<GumballRequest> ForGrip(RhinoDoc doc, GripReference grip, GumballGripDirections policy = GumballGripDirections.ControlPolygon, bool wrap = false)
        => grip.Find(doc).Bind(found => ForGrip(found, policy, wrap));

    private uint Scaling => ScaleAxes.Map(static axes => axes.Mask).IfNone(!MeasureScale ? DerivedScaleAxes : Frame.ScaleGripDistance.IsZero ? Axes.XYZ.Mask : 0u);

    private Seq<GumballSubject> Targets => Subjects + Objects.Distinct().Filter(id => !Subjects.Exists(subject => subject.ObjectId == id && subject.Component.IsNone))
        .Map(static id => new GumballSubject(id));

    internal override IO<T> Ask<T>(RhinoDoc doc, Asked<T> asked, Func<GumballMove, IO<T>> answered)
        => (from steps in IO.lift(Snap.Checked)
            let stepped = Directions.IsSome || Snap.IsConfigured || Style is not GumballDragStyle.Host || Menu is not GumballMenu.None
            let targets = Targets
            let requiresNative = Whole || stepped || Appearance.RequiresNative || GeometryActions || targets.Exists(static subject => subject.Component.IsSome)
            from paired in IO.lift(Fault.Unless(!Whole || !stepped, RhinoReason.Invalid, (nameof(Whole), Directions, Snap, Menu)))
            from accepted in IO.lift(Fault.Unless(!requiresNative || asked.Bare, RhinoReason.Unsupported, asked.Text))
            from framed in IO.lift(Fault.Unless(Frame.Plane.IsValid && Frame.ScaleGripDistance.IsValid && Enum.IsDefined(Frame.ScaleMode), RhinoReason.Invalid, Frame))
            from placed in IO.lift(Fault.Unless(PreTransform.ForAll(static transform => transform.IsValid), RhinoReason.Invalid, PreTransform))
            from interactive in IO.lift(() => Fault.Unless(!doc.IsHeadless, RhinoReason.Unsupported, doc.RuntimeSerialNumber))
            from answer in GumballFrames.InViewport(doc, Viewport, viewport =>
                from found in IO.lift(() => GumballFrames.Subjects(doc, targets))
                let objects = found.Map(static held => held.Object)
                let space = GumballFrames.SpaceOf(doc, viewport, objects)
                from compatible in IO.lift(GumballFrames.InSpace(viewport, space, objects))
                let port = viewport.Filter(_ => Viewport.IsSome || space is ActiveSpace.PageSpace || objects.Exists(static held => held.Attributes.ViewportId != Guid.Empty))
                    .Map(static held => held.Id)
                let subjects = found.Map(static held => held.Subject)
                from dragged in requiresNative || (asked.Bare && Native.Available)
                    ? asked.Refused(PromptWake.Wait(doc, _ => Dragged(doc, asked.Shown, space, port, subjects)).Bind(answered))
                    : Conducted(doc, asked, answered, space, port, objects, subjects)
                select dragged)
            select answer).OnMainThread;

    // --- [NATIVE]

    private unsafe IO<GumballMove> Dragged(RhinoDoc doc, string prompt, ActiveSpace space, Option<Guid> port, Seq<GumballSubject> subjects)
        => (from available in IO.lift(() => Fault.Unless(Native.Available, RhinoReason.Unavailable, doc.RuntimeSerialNumber))
            from units in DocumentUnits.Read(doc, space is ActiveSpace.PageSpace ? Space.Page : Space.Model)
            from canvas in Preview.Traverse(draw => Canvas.Open(doc, draw, Directions, subjects)).As()
            from drag in IO.lift(() => Native.Rows<rhino_gumball_drag, rhino_text, string>(
                (doc.RuntimeSerialNumber, subjects), Native.Text, (moved, rows) => Run(doc, units, prompt, port, subjects, canvas, moved, rows), doc))
            select GumballMove.Raised(drag.Value, Directions, subjects) with {
                Command = drag.Rows.Head.Bind(Conversions.Present),
            }).Bracket();

    private unsafe rhino_status Run(RhinoDoc doc, DocumentUnits units, string prompt, Option<Guid> port, Seq<GumballSubject> subjects, Option<Canvas> canvas, rhino_gumball_drag* moved, rhino_rows command)
        => Native.Sent(PreTransform, pre => Native.Sent(prompt, text =>
            canvas.Match(Some: held => Drawn(held, feedback => Send(doc, units, port, subjects, pre, text, feedback, moved, command)),
                None: () => Send(doc, units, port, subjects, pre, text, default, moved, command))));

    private static unsafe rhino_status Drawn(Canvas canvas, Func<rhino_gumball_preview, rhino_status> drag)
        => Session.Run(Native.Call<rhino_status>(canvas.Shown.Handle, (session, result) => {
            using GCHandle<object> held = new(new PreviewContext(canvas, (nint)session));
            *result = drag(new() { update = &Prepared, draw = &Painted, context = (void*)GCHandle<object>.ToIntPtr(held) });
            return rhino_status.done;
        })).IfFail(static error => Session.Failed(error).Return(rhino_status.failed));

    private unsafe rhino_status Send(RhinoDoc doc, DocumentUnits units, Option<Guid> port, Seq<GumballSubject> subjects, Transform* placed, rhino_text prompt, rhino_gumball_preview preview, rhino_gumball_drag* moved, rhino_rows command) {
        uint serial = doc.RuntimeSerialNumber;
        ReadOnlySpan<rhino_gumball_subject> targets = subjects.Map(subject => subject.Lowered(serial)).AsSpan();
        ReadOnlySpan<Vector3d> edges = Directions.Map(static held => held.EdgeVectors).IfNone(Seq<Vector3d>()).AsSpan();
        rhino_gumball_directions uvn = Directions.Map(static held => held.Lowered).IfNone(default(rhino_gumball_directions));
        fixed (rhino_gumball_subject* ids = targets)
        fixed (Vector3d* vectors = edges) {
            uvn.edges = vectors;
            uvn.edge_count = (nuint)edges.Length;
            rhino_gumball_drag_scope scope = new() {
                viewport = Conversions.Unset(port), subjects = ids, subject_count = (nuint)targets.Length,
                uvn = Directions.IsSome ? &uvn : null,
                scale_axes = Scaling,
                measure_scale = MeasureScale,
                geometry_actions = GeometryActions,
            };
            rhino_gumball gumball = new() {
                frame = GumballFrames.Lowered(Frame, FrameExtension),
                appearance = Appearance.Lowered,
                move_step = Snap.Step.Map(step => Quantities.As(step, units.Length)).IfNone(0d),
                turn_step = Snap.Turn.Map(static turn => turn.Radians.ToDouble()).IfNone(0d),
                scale_step = Snap.ScaleStep.IfNone(0d),
                document = serial,
                menu = (rhino_gumball_menu_flags)Menu,
                kind = Whole ? rhino_gumball_drag_kind.whole : rhino_gumball_drag_kind.stepped,
                object_snap = Snap.Objects.Map(static enabled => enabled ? rhino_gumball_object_snap.on : rhino_gumball_object_snap.off)
                    .IfNone(rhino_gumball_object_snap.host),
                style = (rhino_gumball_drag_style)Style,
                prefer_geometry = Snap.PreferGeometry,
                preview = preview,
                pre_transform = placed,
                prompt = prompt,
                scope = &scope,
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

    private IO<T> Conducted<T>(RhinoDoc doc, Asked<T> asked, Func<GumballMove, IO<T>> answered, ActiveSpace space, Option<Guid> port,
        Seq<RhinoObject> objects, Seq<GumballSubject> subjects)
        => (from redraw in Scopes.Released(IO.lift(doc.Views.Redraw))
            from placed in IO.lift(() => !MeasureScale || Scaling is 0u || objects.IsEmpty ? Frame : GumballFrames.Sized(Frame, objects, Scaling))
            from gumball in use(static () => new GumballObject())
            from framed in IO.lift(() => gumball.Frame = placed)
            from conduit in use(() => new GumballDisplayConduit(space))
            from based in IO.lift(() => conduit.SetBaseGumball(gumball, Appearance.Managed))
            from pre in IO.lift(() => PreTransform.Iter(transform => conduit.PreTransform = transform))
            from enabled in Scopes.Changed(() => conduit.Enabled, enabled => conduit.Enabled = enabled, value: true)
            from pressed in atomIO(Option<Press>.None)
            from answer in Moved(doc, asked, answered, conduit, port, objects, subjects, pressed)
            select answer).Bracket();

    private IO<T> Moved<T>(RhinoDoc doc, Asked<T> asked, Func<GumballMove, IO<T>> answered, GumballDisplayConduit conduit, Option<Guid> port,
        Seq<RhinoObject> objects, Seq<GumballSubject> subjects, Atom<Option<Press>> pressed) {
        IO<Unit> Begin(GetPointMouseEventArgs args)
            => from held in pressed.ValueIO
               let parent = Optional(args.Viewport.ParentView).Map(static view => view.RuntimeSerialNumber)
               let eligible = held.IsNone && parent.IsSome && port.ForAll(id => args.Viewport.Id == id)
               let client = eligible ? Client(args.Viewport, args.Point, args.WindowPoint) : None
               from picked in client.Traverse(at => Picks.Within(args.Viewport, new PickRequest(new PickRegion.At(System.Drawing.Point.Round(new((float)at.X, (float)at.Y)))),
                context => IO.lift(() => {
                    conduit.PickResult.SetToDefault();
                    return conduit.PickGumball(context, args.Source) && conduit.PickResult.Mode is not (GumballMode.None or GumballMode.Menu)
                        ? parent.Map(view => new Press(view, args.Viewport.Id, args.WindowPoint, args.Point, Read(conduit, args.Viewport.Id, subjects, resting: true)))
                        : None;
                }))).As()
               let captured = picked.Bind(static value => value)
               from begun in pressed.SwapMaybeIO(current => Conversions.Present(current.IsNone && captured.IsSome, captured))
               select unit;

        IO<Unit> Update(GetPointMouseEventArgs args)
            => from held in pressed.ValueIO
               let accepted = held.Filter(sample => sample.Viewport == args.Viewport.Id && (sample.Window != args.WindowPoint || sample.Point != args.Point)).Bind(sample =>
                Apply(conduit, args.Viewport, args.Point, args.WindowPoint, subjects).Map(move => sample with { Window = args.WindowPoint, Point = args.Point, Move = move }))
               from updated in pressed.SwapMaybeIO(current => Conversions.Present(accepted.IsSome && current == held, accepted))
               select unit;

        IO<T> Finished(GetPoint getter) => IO.lift(() =>
            pressed.Value.Bind(sample => Finish(conduit, getter, sample)).ToFin(Fault.Of(RhinoReason.Declined, asked.Text))).Bind(answered);

        PointRequest request = new() {
            On = PickMoment.Release,
            Handlers = [PointHandler.MouseDown(Begin), PointHandler.MouseMove(Update)],
            Preview = Preview.Map<Func<PointMove, Widget>>(show => pointer => pressed.Value
                .Filter(sample => pointer.View.Viewport is ViewportTarget.Id view && sample.Viewport == view.ViewportId)
                .Map(sample => show(sample.Move)).IfNone(Widget.Empty)),
        };
        return request.Asked<GetPoint, T>(doc, asked,
            hovered => objects.IsEmpty ? new GetPoint() : new TransformGetter(doc, request.Guide, (viewport, _) => pressed.Value
                .Filter(sample => sample.Viewport == viewport.Id).Map(static sample => sample.Move.Moved).IfNone(Transform.Identity), hovered),
            (getter, release) => getter is TransformGetter transform
                ? Scopes.Changed(() => transform.ObjectList.DisplayFeedbackEnabled, enabled => transform.ObjectList.DisplayFeedbackEnabled = enabled, value: true)
                    .Bind(_ => IO.lift(() => objects.Iter(transform.ObjectList.Add))).Bind(_ => IO.lift(() => transform.Get(release))).Bracket()
                : IO.lift(() => getter.Get(release)),
            (getter, _) => new Route<T>(GetResult.Point, Finished(getter)));
    }

    private Option<GumballMove> Finish(GumballDisplayConduit conduit, GetPoint getter, Press sample) {
        using RhinoViewport? viewport = RhinoViewport.FromId(sample.Viewport);
        return viewport is null || getter.View() is not { } parent || parent.RuntimeSerialNumber != sample.View || parent.ActiveViewportID != sample.Viewport || getter.GotDefault()
            ? None
            : getter.Point2d() == sample.Window && getter.Point() == sample.Point ? Some(sample.Move) : Apply(conduit, viewport, getter.Point(), getter.Point2d(), sample.Move.Subjects);
    }

    private static Option<Point2d> Client(RhinoViewport viewport, Point3d point, System.Drawing.Point window)
        => window.X == RhinoMath.UnsetIntIndex || window.Y == RhinoMath.UnsetIntIndex
            ? Viewports.ScreenTransform(viewport).Bind(screen => Viewports.ClientPoint(screen, point)) : Some(new Point2d(window.X, window.Y));

    private Option<GumballMove> Apply(GumballDisplayConduit conduit, RhinoViewport viewport, Point3d point, System.Drawing.Point window, Seq<GumballSubject> subjects) {
        conduit.CheckShiftAndControlKeys();
        return Client(viewport, point, window).Bind(at => Viewports.Sight(viewport, at))
            .Bind(ray => conduit.UpdateGumball(point, ray) ? Some(Read(conduit, viewport.Id, subjects)) : None);
    }

    private GumballMove Read(GumballDisplayConduit conduit, Guid viewport, Seq<GumballSubject> subjects, bool resting = false) {
        bool relocating = !resting && conduit.InRelocate;
        GumballFrame baseline = conduit.BaseGumball.Frame;
        GumballFrame accepted = resting ? baseline : conduit.Gumball.Frame;
        Transform prior = conduit.PreTransform;
        Transform delta = resting || relocating ? Transform.Identity : conduit.GumballTransform;
        GumballMode mode = conduit.PickResult.Mode;
        (GumballAction Action, Option<GumballMeasurement> Measurement) measured = resting || relocating ? (GumballAction.Rest, None) : GumballMove.Measure(mode, baseline.Plane, accepted.Plane, delta);
        return new(resting || relocating ? prior : conduit.TotalTransform, accepted, new GumballPick.Handle(mode)) {
            Relocating = relocating, Baseline = baseline, Prior = prior, Delta = delta, Viewport = Some(viewport), Subjects = subjects,
            Extend = FrameExtension, Action = measured.Action, Along = GumballMove.Axis(mode, baseline.Plane), Measurement = measured.Measurement,
        };
    }

    private sealed record Press(uint View, Guid Viewport, System.Drawing.Point Window, Point3d Point, GumballMove Move);

    // --- [PREVIEW]

    private sealed record PreviewContext(Canvas Canvas, nint Session);

    private sealed record Canvas(Atom<Option<GumballMove>> State, ShownWidget Shown, Option<GumballDirections> Directions, Seq<GumballSubject> Subjects) {
        internal static IO<Canvas> Open(RhinoDoc doc, Func<GumballMove, Widget> draw, Option<GumballDirections> directions, Seq<GumballSubject> subjects)
            => from state in atomIO(Option<GumballMove>.None)
               from source in IO.lift(() => StateSource.Held(state))
               from shown in new WidgetDefinition<Atom<Option<GumballMove>>>(held => held.Value.Value.Map(draw).IfNone(Widget.Empty))
                   .Show(new WidgetSource<Atom<Option<GumballMove>>>.State(source, new WidgetHost.Drawn(doc)))
               select new Canvas(state, shown, directions, subjects);

        internal IO<rhino_status> Update(rhino_gumball_drag drag)
            => IO.lift(() => GumballMove.Raised(drag, Directions, Subjects)).Bind(move => State
                .SwapMaybeIO(previous => Conversions.Present(previous != Some(move), Some(move)))
                .Bind(current => when(current.Exists(held => ReferenceEquals(held, move)), Shown.Refreshed.Map(unit)).As()))
                .Map(static _ => rhino_status.done);
    }
}

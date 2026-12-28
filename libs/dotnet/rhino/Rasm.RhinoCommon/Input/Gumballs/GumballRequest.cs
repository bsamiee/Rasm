using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Rasm.Editing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Hosts;
using Rasm.RhinoCommon.Widgets.Interaction;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.Collections;
using Rhino.Commands;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Input.Custom;
using Rhino.UI.Gumball;
using Riok.Mapperly.Abstractions;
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

public sealed record GumballSteps {
    private static readonly GumballSteps s_host = new();

    public Option<UnitsNet.Length> Move { get; init; }
    public Option<Angle> Turn { get; init; }
    public Option<double> Scale { get; init; }
    public Option<bool> SnapsToObjects { get; init; }
    public bool PrefersGeometry { get; init; }
    public GumballMenu Menu { get; init; } = GumballMenu.None;
    public GumballDragStyle Style { get; init; }

    internal bool IsConfigured => this != s_host;

    internal Fin<Unit> Checked => (Positive(Move), Positive(Turn), Scale.Traverse(static step =>
        Fault.Unless(double.IsFinite(step) && step > 0d, RhinoReason.OutOfRange, step)).As()).Apply(static (_, _, _) => unit).As();

    internal rhino_gumball_steps Lowered(DocumentUnits units)
        => new() {
            move = Move.Map(step => Quantities.As(step, units.Length)).IfNone(0d),
            turn = Turn.Map(static turn => turn.Radians.ToDouble()).IfNone(0d),
            scale = Scale.IfNone(0d),
            menu = (rhino_gumball_menu_flags)Menu,
            object_snap = SnapsToObjects.Map(static snaps => snaps ? rhino_gumball_object_snap.on : rhino_gumball_object_snap.off).IfNone(rhino_gumball_object_snap.host),
            style = (rhino_gumball_drag_style)Style,
            prefer_geometry = PrefersGeometry,
        };

    private static Fin<Option<Unit>> Positive<TQuantity>(Option<TQuantity> stated) where TQuantity : IQuantity
        => stated.Traverse(static step => Fault.Unless(QuantityValue.IsFinite(step.Value) && QuantityValue.IsPositive(step.Value), RhinoReason.OutOfRange, step)).As();
}

public sealed record GumballAppearance {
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

    public GumballAppearanceSettings Settings { get; init; } = new();
    public Option<Axes> Extrude { get; init; }
    public Option<Axes> Cut { get; init; }
    public Option<Axes> Extend { get; init; }
    public Option<double> PlaneVisibilityAngle { get; init; }
    public Option<int> ExtrudeBallSize { get; init; }

    internal bool RequiresNative => Extrude.IsSome || Cut.IsSome || Extend.IsSome || PlaneVisibilityAngle.IsSome || ExtrudeBallSize.IsSome;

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
    private sealed record Press(ViewportIdentity Site, System.Drawing.Point Window, Point3d Point, GumballMove Move) {
        internal bool In(RhinoViewport viewport) => ViewportIdentity.Of(viewport.ParentView, viewport.Id) == Some(Site);
    }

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

    public GumballAppearance Appearance { get; init; } = new();
    public Option<GumballSteps> Steps { get; init; } = Some(new GumballSteps());
    public Option<GumballDirections> Directions { get; init; }
    public Option<Transform> PreTransform { get; init; }
    public Seq<GumballSubject> Subjects { get; init; }
    public Option<ViewportTarget> Viewport { get; init; }
    public Option<Axes> ScaleAxes { get; init; }
    public bool MeasureScale { get; init; } = true;
    public bool GeometryActions { get; init; }
    private Option<Func<GumballMove, Widget>> Preview { get; init; }
    private uint DerivedScaleAxes { get; init; }
    private Option<Axes> FrameExtension { get; init; }

    public GumballRequest Previewed(Func<GumballMove, Widget> show) => this with { Preview = Some(show) };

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

    public override IO<T> Ask<T>(RhinoDoc doc, Prompt<T> prompt, Func<GumballMove, IO<T>> answered)
        => (from stepped in IO.lift(Steps.Traverse(static steps => steps.Checked).As())
            let targets = Targets
            let requiresNative = Steps.ForAll(static steps => steps.IsConfigured) || Directions.IsSome || Appearance.RequiresNative || GeometryActions
                || targets.Exists(static subject => subject.Component.IsSome)
            from directed in IO.lift(Fault.Unless(Steps.IsSome || Directions.IsNone, RhinoReason.Invalid, Directions))
            from accepted in IO.lift(Fault.Unless(!requiresNative || prompt.Bare, RhinoReason.Unsupported, prompt.Text))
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
                from dragged in requiresNative || (prompt.Bare && Native.Available)
                    ? prompt.Run(doc, text => Holds.While(doc, Dragged(doc, text, space, port, subjects)).Map(static move => (Result.Success, move)), answered)
                    : Holds.While(doc, Conducted(doc, prompt, answered, space, port, objects, subjects))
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
        => Native.Sent(PreTransform, placed => Native.Sent(Steps.Map(held => held.Lowered(units)), steps => Native.Sent(prompt, text =>
            canvas.Match(Some: held => Drawn(held, feedback => Send(doc.RuntimeSerialNumber, port, subjects, placed, steps, text, feedback, moved, command)),
                None: () => Send(doc.RuntimeSerialNumber, port, subjects, placed, steps, text, default, moved, command)))));

    private static unsafe rhino_status Drawn(Canvas canvas, Func<rhino_gumball_preview, rhino_status> drag)
        => Session.Run(Native.Call<rhino_status>(canvas.Shown.Handle, (session, result) => {
            using GCHandle<object> held = new(new PreviewContext(canvas, (nint)session));
            *result = drag(new() { update = &Prepared, draw = &Painted, context = (void*)GCHandle<object>.ToIntPtr(held) });
            return rhino_status.done;
        })).IfFail(static error => Session.Failed(error).Return(rhino_status.failed));

    private unsafe rhino_status Send(uint document, Option<Guid> port, Seq<GumballSubject> subjects, Transform* placed, rhino_gumball_steps* steps, rhino_text prompt, rhino_gumball_preview preview,
        rhino_gumball_drag* moved, rhino_rows command) {
        ReadOnlySpan<rhino_object_reference> targets = subjects.Map(subject => subject.Lowered(document)).AsSpan();
        ReadOnlySpan<Vector3d> edges = Directions.Map(static held => held.EdgeVectors).IfNone(Seq<Vector3d>()).AsSpan();
        rhino_gumball_uvn uvn = Directions.Map(static held => held.Lowered).IfNone(default(rhino_gumball_uvn));
        fixed (rhino_object_reference* objects = targets)
        fixed (Vector3d* vectors = edges) {
            uvn.edges = vectors;
            uvn.edge_count = (nuint)edges.Length;
            rhino_gumball gumball = new() {
                frame = GumballFrames.Lowered(Frame, FrameExtension),
                appearance = Appearance.Lowered,
                objects = objects,
                object_count = (nuint)targets.Length,
                uvn = Directions.IsSome ? &uvn : null,
                steps = steps,
                pre_transform = placed,
                preview = preview,
                prompt = prompt,
                viewport = Conversions.Unset(port),
                document = document,
                scale_axes = Scaling,
                measure_scale = MeasureScale,
                geometry_actions = GeometryActions,
            };
            return HostNative.rhino_gumball_drag_run(&gumball, moved, command);
        }
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static unsafe rhino_status Prepared(void* context, rhino_gumball_drag* drag)
        => Native.Dispatch<PreviewContext>(context, held => Session.Run(held.Canvas.Update(*drag)).IfFail(static error => Session.Failed(error).Return(rhino_status.failed)));

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static unsafe rhino_status Painted(void* context, CRhinoDisplayPipeline* pipeline)
        => Native.Dispatch<PreviewContext>(context, held => held.Canvas.Shown.Handle is { pool: not 0 } handle
            ? HostNative.rhino_display_list_draw((rhino_session*)held.Session, handle, pipeline)
            : rhino_status.done);

    // --- [MANAGED]

    private IO<T> Conducted<T>(RhinoDoc doc, Prompt<T> prompt, Func<GumballMove, IO<T>> answered, ActiveSpace space, Option<Guid> port,
        Seq<RhinoObject> objects, Seq<GumballSubject> subjects)
        => (from redraw in Scopes.Released(IO.lift(doc.Views.Redraw))
            from placed in IO.lift(() => !MeasureScale || Scaling is 0u || objects.IsEmpty ? Frame : GumballFrames.Sized(Frame, objects, Scaling))
            from gumball in use(static () => new GumballObject())
            from framed in IO.lift(() => gumball.Frame = placed)
            from conduit in use(() => new GumballDisplayConduit(space))
            from based in IO.lift(() => conduit.SetBaseGumball(gumball, Appearance.Settings.MenuEnabled ? GumballControls.WithoutMenu(Appearance) : Appearance.Settings))
            from pre in IO.lift(() => PreTransform.Iter(transform => conduit.PreTransform = transform))
            from enabled in Scopes.Changed(() => conduit.Enabled, enabled => conduit.Enabled = enabled, value: true)
            from pressed in atomIO(Option<Press>.None)
            from answer in Moved(doc, prompt, answered, conduit, port, objects, subjects, pressed)
            select answer).Bracket();

    private IO<T> Moved<T>(RhinoDoc doc, Prompt<T> prompt, Func<GumballMove, IO<T>> answered, GumballDisplayConduit conduit, Option<Guid> port,
        Seq<RhinoObject> objects, Seq<GumballSubject> subjects, Atom<Option<Press>> pressed) {
        IO<Unit> Begin(GetPointMouseEventArgs args)
            => from held in pressed.ValueIO
               let start = from site in ViewportIdentity.Of(args.Viewport.ParentView, args.Viewport.Id)
                           where held.IsNone && site.Document == doc.RuntimeSerialNumber && port.ForAll(site.Id.Equals)
                           from at in Client(args.Viewport, args.Point, args.WindowPoint)
                           select (Site: site, At: System.Drawing.Point.Round(new((float)at.X, (float)at.Y)))
               from picked in start.Traverse(press => Picks.Within(args.Viewport, new PickRequest(new PickRegion.At(press.At)),
                context => IO.lift(() => {
                    conduit.PickResult.SetToDefault();
                    return conduit.PickGumball(context, args.Source) && conduit.PickResult.Mode is not (GumballMode.None or GumballMode.Menu)
                        ? Some(new Press(press.Site, args.WindowPoint, args.Point, Read(conduit, press.Site.Id, subjects, resting: true)))
                        : Option<Press>.None;
                }))).As()
               let captured = picked.Bind(static value => value)
               from begun in pressed.SwapMaybeIO(current => Conversions.Present(current.IsNone && captured.IsSome, captured))
               select unit;

        IO<Unit> Update(GetPointMouseEventArgs args)
            => from held in pressed.ValueIO
               let accepted = held.Filter(sample => sample.In(args.Viewport)).Bind(sample => Apply(conduit, args.Viewport, args.Point, args.WindowPoint, sample))
               from updated in pressed.SwapMaybeIO(current => Conversions.Present(accepted.IsSome && accepted != held && current == held, accepted))
               select unit;

        IO<T> Finished(PointPick pick)
            => from held in pressed.ValueIO
               from sample in IO.lift(held.Filter(_ => !pick.GotDefault).ToFin(Fault.Of(RhinoReason.Declined, prompt.Text)))
               from view in IO.lift(pick.View.ToFin(Fault.Of(RhinoReason.Declined, prompt.Text)))
               from ended in Viewports.With(doc, view.Viewport, live => IO.lift(() => (sample.In(live.Viewport)
                   ? Apply(conduit, live.Viewport, pick.Resolved, pick.WindowPoint.IfNone(new System.Drawing.Point(RhinoMath.UnsetIntIndex, RhinoMath.UnsetIntIndex)), sample)
                   : None).ToFin(Fault.Of(RhinoReason.Declined, prompt.Text))))
               from answer in answered(ended.Move)
               select answer;

        PointRequest request = new() {
            On = PickMoment.Release,
            Handlers = [PointHandler.MouseDown(Begin), PointHandler.MouseMove(Update)],
        };
        PointRequest shown = Preview.Map(show => request.Previewed(pointer => pressed.Value
            .Filter(sample => pointer.View.ParentView == Some(sample.Site.View) && pointer.View.Viewport is ViewportTarget.Id view && sample.Site.Id == view.ViewportId)
            .Map(sample => show(sample.Move)).IfNone(Widget.Empty))).IfNone(request);
        return objects.IsEmpty ? shown.Ask(doc, prompt, Finished)
            : from list in use(static () => new TransformObjectList { DisplayFeedbackEnabled = true })
              from added in IO.lift(() => objects.Iter(list.Add))
              from answer in new TransformRequest((viewport, _) => pressed.Value.Filter(sample => sample.In(viewport))
                  .Map(static sample => sample.Move.Moved).IfNone(Transform.Identity), new MovedObjects.Listed(list)) { Point = shown }
                  .Ask(doc, prompt, moved => Finished(moved.Pick))
              select answer;
    }

    private static Option<Point2d> Client(RhinoViewport viewport, Point3d point, System.Drawing.Point window)
        => window.X == RhinoMath.UnsetIntIndex || window.Y == RhinoMath.UnsetIntIndex
            ? Viewports.ScreenTransform(viewport).Bind(screen => Viewports.ClientPoint(screen, point)) : Some(new Point2d(window.X, window.Y));

    private Option<Press> Apply(GumballDisplayConduit conduit, RhinoViewport viewport, Point3d point, System.Drawing.Point window, Press sample)
        => point == sample.Point && window == sample.Window ? Some(sample)
            : Client(viewport, point, window).Bind(at => Viewports.Sight(viewport, at)).Bind(ray => {
                conduit.CheckShiftAndControlKeys();
                return conduit.UpdateGumball(point, ray)
                    ? Some(new Press(sample.Site, window, point, Read(conduit, sample.Site.Id, sample.Move.Subjects))) : None;
            });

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
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[Mapper(RequiredMappingStrategy = RequiredMappingStrategy.Target)]
internal static partial class GumballControls {
    [MapNestedProperties(nameof(GumballAppearance.Settings))]
    [MapValue(nameof(GumballAppearanceSettings.MenuEnabled), value: false)]
    internal static partial GumballAppearanceSettings WithoutMenu(GumballAppearance appearance);
}

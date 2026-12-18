using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.Traversals;
using Rasm.RhinoCommon.Widgets;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.DocObjects;
using Rhino.Input;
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

// --- [MODELS] --------------------------------------------------------------------------

public closed record GumballDirections {
    public abstract Vector3d Normal { get; init; }

    public sealed record Compass(Vector3d East, Vector3d West, Vector3d North, Vector3d South, Vector3d Normal) : GumballDirections;

    public sealed record Edges(Vector3d Normal, Seq<Vector3d> Along) : GumballDirections;

    internal Seq<Option<Vector3d>> Axes
        => this switch {
            Compass held => Seq(Some(held.East), Some(held.West), Some(held.North), Some(held.South), Some(held.Normal)),
            Edges held => Seq(Option<Vector3d>.None, None, None, None, Some(held.Normal)) + held.Along.Map(Some),
        };

    public static Option<GumballDirections> Of(GripObject grip)
        => grip.GetGripDirections(out Vector3d u, out Vector3d v, out Vector3d normal) && normal.IsValid && !normal.IsZero
            ? Some((grip.Owner?.Geometry is SubD subd ? Optional(subd.Vertices.Find(grip.SubDComponentId)) : None)
                .Filter(static vertex => vertex is not { IsSmooth: true, EdgeCount: 4, FaceCount: 4 })
                .Map<GumballDirections>(vertex => new Edges(normal, toSeq(vertex.Edges)
                    .Map(edge => (edge.VertexFrom.Id == vertex.Id ? edge.VertexTo : edge.VertexFrom).ControlNetPoint - vertex.ControlNetPoint)
                    .Strict()))
                .IfNone(() => new Compass(Toward(grip, 1, 0, u), Toward(grip, -1, 0, -u), Toward(grip, 0, 1, v), Toward(grip, 0, -1, -v), normal)))
            : None;

    private static Vector3d Toward(GripObject grip, int r, int s, Vector3d tangent)
        => (Optional(grip.NeighborGrip(r, s, 0, wrap: false)).Map(next => next.CurrentLocation - grip.CurrentLocation)
            || Optional(grip.NeighborGrip(-r, -s, 0, wrap: false)).Map(opposite => grip.CurrentLocation - opposite.CurrentLocation)).IfNone(tangent);
}

public sealed record GumballSnap {
    public Option<UnitsNet.Length> Step { get; init; }
    public Option<Angle> Turn { get; init; }

    internal Fin<Unit> Checked => (Positive(Step), Positive(Turn)).Apply(static (_, _) => unit).As();

    private static Fin<Option<Unit>> Positive<TQuantity>(Option<TQuantity> stated) where TQuantity : IQuantity
        => stated.Traverse(static step => Fault.Unless(QuantityValue.IsFinite(step.Value) && QuantityValue.IsPositive(step.Value), RhinoReason.OutOfRange, step)).As();
}

public sealed record GumballMove(Transform Moved, GumballFrame Frame, Either<GumballMode, Vector3d> By) {
    public Option<string> Command { get; init; }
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
    public GumballMenu Menu { get; init; } = GumballMenu.None;
    public bool Whole { get; init; }
    public Option<Func<GumballMove, Widget>> Preview { get; init; }

    internal override IO<T> Ask<T>(RhinoDoc doc, Asked<T> asked, Func<GumballMove, IO<T>> answered)
        => (from steps in IO.lift(Snap.Checked)
            let stepped = Directions.IsSome || Snap.Step.IsSome || Snap.Turn.IsSome
            from paired in IO.lift(Fault.Unless(!Whole || !stepped, RhinoReason.Invalid, (nameof(Whole), Directions, Snap)))
            from framed in IO.lift(Fault.Unless(Frame.Plane.IsValid && Frame.ScaleGripDistance.IsValid && Enum.IsDefined(Frame.ScaleMode), RhinoReason.Invalid, Frame))
            from answer in Whole || stepped || Menu is not GumballMenu.None || Appearance.RequiresNative
                ? Dragged(doc).Bind(answered)
                : Conducted(doc, asked, answered)
            select answer).OnMainThread;

    // --- [NATIVE]

    private unsafe IO<GumballMove> Dragged(RhinoDoc doc)
        => from available in IO.lift(() => Fault.Unless(Native.Available, RhinoReason.Unavailable, doc.RuntimeSerialNumber))
           from units in DocumentUnits.Read(doc)
           let axes = Directions.Map(static held => held.Axes.Strict()).IfNone(Seq<Option<Vector3d>>())
           from drag in IO.lift(() => Native.Rows<rhino_gumball_drag, rhino_text, string>(
               (doc.RuntimeSerialNumber, Objects), Native.Text, (moved, rows) => Run(doc, units, axes, moved, rows), doc))
           select new GumballMove(
               drag.Value.xform,
               GumballFrames.Raised(drag.Value.frame),
               Conversions.Present(drag.Value.direction).Bind(index => axes.At(index)).Flatten().ToEither(drag.Value.mode)) {
               Command = drag.Rows.Head.Bind(Conversions.Present),
           };

    private unsafe rhino_status Run(RhinoDoc doc, DocumentUnits units, Seq<Option<Vector3d>> axes, rhino_gumball_drag* moved, rhino_rows command) {
        ReadOnlySpan<Guid> objects = Objects.AsSpan();
        ReadOnlySpan<Vector3d> directions = axes.Map(Conversions.Unset).AsSpan();
        fixed (Guid* ids = objects)
        fixed (Vector3d* vectors = directions) {
            rhino_gumball gumball = new() {
                frame = GumballFrames.Lowered(Frame),
                appearance = Appearance.Lowered,
                objects = ids,
                directions = vectors,
                object_count = (nuint)objects.Length,
                direction_count = (nuint)directions.Length,
                move_step = Snap.Step.Map(step => Quantities.As(step, units.Length)).IfNone(0d),
                turn_step = Snap.Turn.Map(static turn => turn.Radians.ToDouble()).IfNone(0d),
                document = doc.RuntimeSerialNumber,
                menu = (rhino_gumball_menu_flags)Menu,
                kind = Whole ? rhino_gumball_drag_kind.whole : rhino_gumball_drag_kind.stepped,
            };
            return HostNative.rhino_gumball_drag_run(&gumball, moved, command);
        }
    }

    // --- [MANAGED]

    private IO<T> Conducted<T>(RhinoDoc doc, Asked<T> asked, Func<GumballMove, IO<T>> answered)
        => (from available in IO.lift(() => Fault.Unless(!doc.IsHeadless, RhinoReason.Unsupported, doc.RuntimeSerialNumber))
            from objects in toSeq(Objects.Distinct()).MapM(id => IO.lift(() => Conversions.Required(doc.Objects.FindId(id), subject: id)))
            let space = objects.Head.Map(static held => held.Attributes.Space).IfNone(() => doc.ActiveSpace)
            from valid in IO.lift(Fault.Unless(objects.ForAll(held => held.Attributes.Space == space), RhinoReason.Mismatched, Objects))
            from redraw in Scopes.Released(IO.lift(doc.Views.Redraw))
            from gumball in use(static () => new GumballObject())
            from framed in IO.lift(() => gumball.Frame = Frame)
            from conduit in use(() => new GumballDisplayConduit(space))
            from based in IO.lift(() => conduit.SetBaseGumball(gumball, Appearance.Settings))
            from enabled in Scopes.Changed(() => conduit.Enabled, enabled => conduit.Enabled = enabled, value: true)
            from answer in Moved(doc, asked, answered, conduit, objects)
            select answer).Bracket();

    private IO<T> Moved<T>(RhinoDoc doc, Asked<T> asked, Func<GumballMove, IO<T>> answered, GumballDisplayConduit conduit, Seq<RhinoObject> objects) {
        PointRequest request = new() {
            On = PickMoment.Release,
            Handlers = [
                PointHandler.MouseDown(args => when(conduit.PickResult.Mode is GumballMode.None, Picks.Within(args.Viewport,
                    new PickRequest(new PickRegion.At(args.WindowPoint)) {
                        PickGroupsEnabled = false,
                        SubObjectSelectionEnabled = false,
                    }, context => IO.lift(() => ignore(conduit.PickGumball(context, args.Source))))).As()),
                PointHandler.MouseMove(args => when(conduit.PickResult.Mode is not GumballMode.None, IO.lift(() => {
                    conduit.CheckShiftAndControlKeys();
                    Conversions.Present(args.Viewport.ClientToWorld(args.WindowPoint))
                        .Iter(ray => ignore(conduit.UpdateGumball(args.Point, ray)));
                })).As()),
            ],
            Preview = Preview.Map<Func<PointMove, Widget>>(show => _ => show(Move(conduit))),
        };
        return objects.IsEmpty
            ? request.Ask(doc, asked, _ => answered(Move(conduit)))
            : request.Asked(doc, asked, () => new TransformGetter(doc, (_, _) => ObjectTransform(conduit)),
                (getter, release) => IO.lift(() => {
                    getter.ObjectList.DisplayFeedbackEnabled = true;
                    objects.Iter(getter.ObjectList.Add);
                    return getter.Get(release);
                }),
                (_, _) => new Route<T>(GetResult.Point, IO.lift(() => Move(conduit)).Bind(answered)));
    }

    private static Transform ObjectTransform(GumballDisplayConduit conduit) => conduit.InRelocate ? conduit.PreTransform : conduit.TotalTransform;

    private static GumballMove Move(GumballDisplayConduit conduit) => new(ObjectTransform(conduit), conduit.Gumball.Frame, Left<GumballMode, Vector3d>(conduit.PickResult.Mode));
}

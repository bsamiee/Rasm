using System.Runtime.InteropServices;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Widgets;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.DocObjects;
using Rhino.Input.Custom;
using Rhino.UI.Gumball;
using UnitsNet;

namespace Rasm.RhinoCommon.Input.Gumballs;

// --- [TYPES] ---------------------------------------------------------------------------

[Flags]
public enum GumballMenu {
    None = (int)rasm_rhino_gumball_menu_flags.none,
    Relocate = (int)rasm_rhino_gumball_menu_flags.relocate,
    Snappy = (int)rasm_rhino_gumball_menu_flags.snappy_on,
    Smooth = (int)rasm_rhino_gumball_menu_flags.snappy_off,
    Reset = (int)rasm_rhino_gumball_menu_flags.reset,
    AlignObject = (int)rasm_rhino_gumball_menu_flags.align_object,
    AlignConstructionPlane = (int)rasm_rhino_gumball_menu_flags.align_cplane,
    AlignWorld = (int)rasm_rhino_gumball_menu_flags.align_world,
    DragStrength = (int)rasm_rhino_gumball_menu_flags.drag_strength,
    DragStrengthPopup = (int)rasm_rhino_gumball_menu_flags.drag_strength_popup,
    AutoReset = (int)rasm_rhino_gumball_menu_flags.auto_reset,
    AlignView = (int)rasm_rhino_gumball_menu_flags.align_view,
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
        => grip.GetGripDirections(out Vector3d u, out Vector3d v, out Vector3d normal)
            ? Some((grip.Owner.Geometry is SubD subd ? Optional(subd.Vertices.Find(grip.SubDComponentId)) : None)
                .Map(vertex => Around(vertex, normal))
                .IfNone(() => new Compass(Toward(grip, 1, 0, u), Toward(grip, -1, 0, -u), Toward(grip, 0, 1, v), Toward(grip, 0, -1, -v), normal)))
            : None;

    private static GumballDirections Around(SubDVertex vertex, Vector3d normal)
        => toSeq(vertex.Edges).Map(edge => (edge.VertexFrom.Id == vertex.Id ? edge.VertexTo : edge.VertexFrom).ControlNetPoint - vertex.ControlNetPoint).Strict() switch {
            [var north, var east, var south, var west] => new Compass(east, west, north, south, normal),
            var along => new Edges(normal, along),
        };

    private static Vector3d Toward(GripObject grip, int r, int s, Vector3d tangent)
        => (Optional(grip.NeighborGrip(r, s, 0, wrap: false)).Map(next => next.CurrentLocation - grip.CurrentLocation)
            | Optional(grip.NeighborGrip(-r, -s, 0, wrap: false)).Map(opposite => grip.CurrentLocation - opposite.CurrentLocation)).IfNone(tangent);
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
    public double PlaneVisibilityAngle { get; init; } = GumballSettings.PlaneVisibilityAngle;
    public int ExtrudeBallSize { get; init; } = GumballSettings.ExtrudeBallSize;

    // --- [LOWERING]

    private static readonly Seq<(Func<GumballAppearanceSettings, bool> Enabled, rasm_rhino_gumball_control_flags Flag)> s_controls = [
        (static settings => settings.RelocateEnabled, rasm_rhino_gumball_control_flags.relocate),
        (static settings => settings.MenuEnabled, rasm_rhino_gumball_control_flags.menu),
        (static settings => settings.TranslateXEnabled, rasm_rhino_gumball_control_flags.translate_x),
        (static settings => settings.TranslateYEnabled, rasm_rhino_gumball_control_flags.translate_y),
        (static settings => settings.TranslateZEnabled, rasm_rhino_gumball_control_flags.translate_z),
        (static settings => settings.TranslateXYEnabled, rasm_rhino_gumball_control_flags.translate_xy),
        (static settings => settings.TranslateYZEnabled, rasm_rhino_gumball_control_flags.translate_yz),
        (static settings => settings.TranslateZXEnabled, rasm_rhino_gumball_control_flags.translate_zx),
        (static settings => settings.RotateXEnabled, rasm_rhino_gumball_control_flags.rotate_x),
        (static settings => settings.RotateYEnabled, rasm_rhino_gumball_control_flags.rotate_y),
        (static settings => settings.RotateZEnabled, rasm_rhino_gumball_control_flags.rotate_z),
        (static settings => settings.ScaleXEnabled, rasm_rhino_gumball_control_flags.scale_x),
        (static settings => settings.ScaleYEnabled, rasm_rhino_gumball_control_flags.scale_y),
        (static settings => settings.ScaleZEnabled, rasm_rhino_gumball_control_flags.scale_z),
    ];

    internal rasm_rhino_gumball_appearance Lowered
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
                plane_visibility_angle = PlaneVisibilityAngle,
                extrude_ball_size = ExtrudeBallSize,
            },
            x_axis_color = Native.Argb(Settings.ColorX),
            y_axis_color = Native.Argb(Settings.ColorY),
            z_axis_color = Native.Argb(Settings.ColorZ),
            menu_ball_color = Native.Argb(Settings.ColorMenuButton),
            controls = (rasm_rhino_gumball_control_flags)(Masked(Extrude) * (uint)rasm_rhino_gumball_control_flags.extrude_x)
                | s_controls.Filter(row => row.Enabled(Settings)).Fold(rasm_rhino_gumball_control_flags.none, static (flags, row) => flags | row.Flag),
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
        => from steps in IO.lift(Snap.Checked)
           from paired in IO.lift(Fault.Unless(!Whole || (Directions.IsNone && Snap.Step.IsNone && Snap.Turn.IsNone), RhinoReason.Invalid, (nameof(Whole), Directions, Snap)))
           from answer in Whole || Directions.IsSome || Menu is not GumballMenu.None || Snap.Step.IsSome || Snap.Turn.IsSome
               ? Dragged(doc).Bind(answered)
               : Conducted(doc, asked, answered)
           select answer;

    // --- [NATIVE]

    private unsafe IO<GumballMove> Dragged(RhinoDoc doc)
        => from units in DocumentUnits.Read(doc)
           from drag in IO.lift(static () => GC.AllocateArray<rasm_rhino_gumball_drag>(1, pinned: true))
           from text in IO.lift(() => Native.Rows<ushort, char>(
               (doc.RuntimeSerialNumber, Objects), static code => (char)code, rows => Ran(doc, units, drag, *rows), doc, drag)).OnMainThread
           select new GumballMove(
               drag[0].xform,
               GumballFrames.Raised(drag[0].frame),
               Conversions.Present(drag[0].direction).Bind(index => Axes.At(index)).Flatten().ToEither(drag[0].mode)) {
               Command = Conversions.Present(string.Concat(text)),
           };

    private Seq<Option<Vector3d>> Axes => Directions.Map(static held => held.Axes).IfNone([]);

    private unsafe rasm_rhino_status Ran(RhinoDoc doc, DocumentUnits units, rasm_rhino_gumball_drag[] drag, rasm_rhino_rows rows) {
        Vector3d[] directions = [.. Axes.Map(Conversions.Unset)];
        fixed (Guid* ids = Objects.AsSpan())
        fixed (Vector3d* vectors = directions) {
            rasm_rhino_gumball gumball = new() {
                frame = GumballFrames.Lowered(Frame),
                appearance = Appearance.Lowered,
                objects = ids,
                directions = vectors,
                object_count = (nuint)Objects.Count,
                direction_count = (nuint)directions.Length,
                move_step = Snap.Step.Map(step => Quantities.As(step, units.Length)).IfNone(0d),
                turn_step = Snap.Turn.Map(static turn => turn.Radians.ToDouble()).IfNone(0d),
                document = doc.RuntimeSerialNumber,
                menu = (rasm_rhino_gumball_menu_flags)Menu,
                kind = Whole ? rasm_rhino_gumball_drag_kind.whole : rasm_rhino_gumball_drag_kind.stepped,
            };
            return HostNative.rasm_rhino_gumball_drag_run(&gumball, (rasm_rhino_gumball_drag*)Marshal.UnsafeAddrOfPinnedArrayElement(drag, 0), rows);
        }
    }

    // --- [MANAGED]

    private IO<T> Conducted<T>(RhinoDoc doc, Asked<T> asked, Func<GumballMove, IO<T>> answered)
        => (from gumball in use(static () => new GumballObject())
            from framed in IO.lift(() => gumball.Frame = Frame)
            from conduit in use(() => new GumballDisplayConduit(doc.ActiveSpace))
            from based in IO.lift(() => conduit.SetBaseGumball(gumball, Appearance.Settings))
            from enabled in Products.Changed(() => conduit.Enabled, enabled => conduit.Enabled = enabled, value: true)
            from answer in new PointRequest {
                On = PickMoment.Release,
                Handlers = [
                    PointHandler.MouseDown((args, _) => when(conduit.PickResult.Mode is GumballMode.None, Picks.Within(doc, new PickRequest(
                        new ViewportTarget.Id(args.Viewport.Id),
                        new PickRegion.At(args.WindowPoint),
                        args.Viewport.DisplayMode.SupportsShading ? PickMode.Shaded : PickMode.Wireframe,
                        PickGroupsEnabled: false,
                        SubObjectSelectionEnabled: false), context => IO.lift(() => conduit.PickGumball(context, args.Source)).Map(static _ => unit))).As()),
                    PointHandler.MouseMove(args => when(conduit.PickResult.Mode is not GumballMode.None, IO.lift(conduit.CheckShiftAndControlKeys)
                        .Bind(_ => IO.lift(() => Conversions.Present(args.Viewport.GetFrustumLine(args.WindowPoint.X, args.WindowPoint.Y, out Line line), line)
                            .Map(frustum => conduit.UpdateGumball(args.Point, frustum))))
                        .Map(static _ => unit)).As()),
                ],
                Preview = Preview.Map<Func<PointMove, Widget>>(show => _ => show(Moved(conduit))),
            }.Ask(doc, asked, _ => answered(Moved(conduit)))
            select answer).Bracket();

    private static GumballMove Moved(GumballDisplayConduit conduit) => new(conduit.TotalTransform, conduit.Gumball.Frame, Left<GumballMode, Vector3d>(conduit.PickResult.Mode));
}

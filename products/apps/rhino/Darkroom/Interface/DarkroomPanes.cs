using Darkroom.Interface.Files;
using Darkroom.Interface.Views;
using System.Globalization;
using System.Numerics;
using Darkroom.Interface.Filmstrips;
using Darkroom.Interface.Grading;
using Darkroom.Interface.Lighting;
using Darkroom.Interface.Picture;
using Darkroom.Queue.Planning;
using Darkroom.Queue.Runs;
using Rasm.Drafting.Sheets;
using Rasm.Imaging.Effects;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.RhinoCommon.UI.StockDialogs;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.Viewport;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Editing;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Mounting;
using Rasm.Skia.Parts;
using Rasm.Skia.Plotting;
using Rasm.Skia.Styling;
using Rasm.Skia;
using Rhino.Render;
using Rhino.UI;
using Rhino;
using SkiaSharp;
using Wacton.Unicolour;

namespace Darkroom.Interface;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class DarkroomPanes {
    internal static Func<string, Option<Icon>> IconFor { get; } =
        memoUnsafe(static (string name) => Icon.Embedded(typeof(DarkroomPanes).Assembly, name).ToOption());
    private static readonly StyleRole s_tile = new();
    private static readonly StyleRole s_restore = new(s_tile);
    private static readonly StyleRole s_words = new();
    private static readonly StyleRole s_caption = new();
    private static readonly StyleRole s_veil = new();
    private static readonly StyleRole s_focusLine = new();
    private static readonly StyleRole s_focusHalo = new();
    internal static ColorValue.Fixed Black { get; } = new(new Unicolour("#000000"));
    internal static ColorValue.Fixed White { get; } = new(new Unicolour("#FFFFFF"));
    internal static ColorValue.Contrasting StripInk { get; } = new(new ColorValue.Ground(), [White, Black]);

    private static readonly Look s_focus = new(StyleRole.Flex) {
        Rules = new([
            (s_focusHalo, Traced(3f, Black with { Alpha = Fraction.Create(0.51f) })),
            (s_focusLine, Traced(1.1f, White)),
        ]),
    };
    private static readonly Look s_backdrop = new(s_veil) {
        Rules = new([(s_veil, new ViewStyle {
            Backdrop = new Backdrop.Blur(new Metric.Points(40f)) { Saturation = 1.3d },
            Fills = Seq<Material>(new Material.Solid(new ColorValue.Ground { Alpha = Fraction.Create(0.8f) })),
            Lengths = [(StyleLength.Inset, new Metric.Points(34f))],
        })]),
    };
    private static readonly ColorValue s_ink = new ColorValue.Ink(Ink.Strong);
    private static readonly ViewStyle s_pointed = new() {
        Fills = Seq<Material>(new Material.Solid(new ColorValue.Ground { Alpha = Fraction.Create(0.83f) })),
        Opacity = Fraction.MaxValue,
    };
    private static readonly ViewStyle s_focused = new() { Strokes = Seq(new Stroke(s_ink)) };
    internal static Backdrop.Blur Glass { get; } = new(Gap.Group);
    internal static ViewStyle Frost { get; } = ViewStyle.Unpainted with {
        Backdrop = Glass,
        Fills = Seq<Material>(new Material.Solid(new ColorValue.Ground())),
        Text = s_ink,
    };
    private static readonly ViewStyle s_active = ViewStyle.Unpainted with {
        Fills = Seq<Material>(new Material.Solid(s_ink)),
        Text = new ColorValue.Contrasting(s_ink, [new ColorValue.Ground(), s_ink]),
    };
    private static readonly ViewStyle s_action = ViewStyle.Unpainted with {
        Text = StripInk,
        Lengths = [(StyleLength.Radius, Gap.Cell), (StyleLength.Extent, new Metric.Controls(1f)), (StyleLength.Inset, Gap.Inset)],
    };
    private static readonly StyleSheet s_buttons = new([
        (s_tile, ViewStyle.Unpainted with {
            Fills = Seq<Material>(new Material.Solid(new ColorValue.Ground { Alpha = Fraction.Create(0.575f) })),
            Text = s_ink,
            Lengths = [(StyleLength.Radius, new Metric.Points(4f)), (StyleLength.Stroke, new Metric.Points(1f))],
            States = [
                (StyleState.Hovered, s_pointed),
                (StyleState.Pressed, new ViewStyle { Fills = Seq<Material>(new Material.Solid(new ColorValue.Ground())) }),
                (StyleState.Chosen, s_pointed with { Strokes = Seq(new Stroke(DarkroomInterface.Inked(Fraction.Create(0.42f)))) }),
                (StyleState.Focused, s_focused),
            ],
        }),
        (s_restore, new ViewStyle {
            Opacity = Fraction.Create(0.68f),
            States = [(StyleState.Hovered, s_pointed), (StyleState.Focused, s_focused with { Opacity = Fraction.MaxValue })],
        }),
        (s_words, Frost with {
            Lengths = [(StyleLength.Gap, Gap.Cell), (StyleLength.Inset, Gap.Inner), (StyleLength.Radius, Gap.Inset)],
            Within = [
                (s_caption, s_action),
                (StyleRole.Caption, ViewStyle.Unpainted with { Text = StripInk with { Alpha = Fraction.Create(0.76f) } }),
                (StyleRole.Button, s_action with {
                    States = [(StyleState.Primary, s_active), (StyleState.Chosen, s_active),
                        (StyleState.Hovered, s_pointed), (StyleState.Focused, s_focused)],
                }),
            ],
        }),
    ]);
    private static readonly Sizing s_cornerWidth = new Sizing.Fixed(new Metric.Points(150f));
    private static readonly Sizing s_cornerHeight = new Sizing.Fixed(new Metric.Points(102f));
    private static readonly Sizing s_lens = new Sizing.Fixed(new Metric.Points(165f));

    public static Pane<DarkroomState> Tiles { get; } = Overlay(nameof(Tiles), new Place.Floating(UnitPoint.TopTrailing) { Region = Region.Active },
        static (room, state, session, theme) => Some(Rail(room, state.Format.Culture, session, theme))) with {
        Style = new(StyleRole.Flex),
        Tier = Tier.Strip,
        WhileHidden = true,
        Shown = static (_, session) => session.Panel != PanelState.Closed,
    };

    public static Pane<DarkroomState> Title { get; } = Overlay(nameof(Title), new Place.Floating(UnitPoint.Start) { Region = Region.Active },
        static (room, state, session, _) => ViewportNote(room, session, state.Format.Culture).Map<View>(static note => new View.Text(note))) with {
        Tier = Tier.Tag,
        Shown = static (room, session) => session.Panel != PanelState.Closed && !session.Hidden,
    };

    public static Pane<DarkroomState> Focus { get; } = Overlay(nameof(Focus), new Place.Floating(UnitPoint.Center) { Overlaps = true },
        static (room, _, session, theme) =>
            from proof in Proof(room, session)
            from target in session.Stage.Regions.Filter(static region => region.Window.IsNone).Choose(region =>
                room.Picture.Projected(region.Key, proof.Spot).Map(point => new Vector2(region.Frame.Left, region.Frame.Top)
                    + point.Vector * new Vector2(region.Frame.Width, region.Frame.Height))).Head
            let bounds = SKRect.Inflate(session.Stage.Bounds, -theme.Points(Gap.Float), -theme.Points(Gap.Float))
            where bounds.Contains(target.X, target.Y)
            select Lead(bounds, proof.Edge, proof.Frame, target, theme.Control / 2f)) with {
        Width = Sizing.Fill,
        Height = Sizing.Fill,
        Style = new(StyleRole.Flex),
        Shown = static (room, session) => session.Panel == PanelState.Docked && session.Tool == DarkroomInterface.Picture
            && !session.Hidden && room.CanPreview,
    };

    private static Option<(UnitPoint Edge, SKRect Frame, UnitPoint Spot)> Proof(DarkroomState room, SessionView session)
        => from control in session.Hover
           from effect in room.Stack.Effects.Find(effect => effect.On && EffectRows.ProofKey(effect) == control.Key)
           from panel in session.Stage.Panel
           from spot in effect.Kind.Scale == EffectScale.Fine ? Some(room.View.Spot)
               : room.Picture.Reaches.Find(effect.Id).Filter(static reach => reach.Peak > 0f).Map(static reach => reach.Place)
           select (panel.Edge, control.Frame, spot);

    private static View Lead(SKRect bounds, UnitPoint side, SKRect preview, Vector2 target, float radius) {
        Vector2 start = new Vector2(preview.Right, preview.Bottom) - side.Vector * new Vector2(preview.Width, preview.Height);
        Vector2 delta = target - start;
        float reach = delta.Length();
        Vector2 end = reach > radius ? target - delta * (radius / reach) : start;
        Vector2 Unit(Vector2 point) => new((point.X - bounds.Left) / bounds.Width, (bounds.Bottom - point.Y) / bounds.Height);
        Vector2 run = side == UnitPoint.Top || side == UnitPoint.Bottom ? new(0f, end.Y - start.Y) : new(end.X - start.X, 0f);
        Figure.Path path = new(Seq(start, start + 0.36f * run, end - 0.36f * run, end).Map(Unit)) { Interpolation = Interpolation.Natural };
        PlotPlane.Cartesian plane = PlotPlane.Cartesian.Unit;
        Pinned StrokeOf(StyleRole role) => new(plane.Center, new View.Mark(path) { Style = new(role) });
        Pinned Ring(StyleRole role) => new(Unit(target), new View.Layers {
            Style = new(role),
            BoxSizing = new BoxSizing(DarkroomInterface.Fixed(2f * radius), DarkroomInterface.Fixed(2f * radius)),
        }) { Align = UnitPoint.Center };
        return new View.Plotted(plane, StrokeOf(s_focusHalo), Ring(s_focusHalo), StrokeOf(s_focusLine), Ring(s_focusLine)) {
            Style = s_focus,
        }.Grown();
    }

    private static ViewStyle Traced(float width, ColorValue ink)
        => ViewStyle.Unpainted with { Shape = new Shape.Capsule(), Lengths = [(StyleLength.Stroke, new Metric.Points(width))], Strokes = Seq(new Stroke(ink)) };

    public static Pane<DarkroomState> Words { get; } = Overlay(nameof(Words), new Place.Floating(UnitPoint.Bottom) { Region = Region.Active },
        static (room, state, session, theme) => Some<View>(new View.Flex(PhysicalAxis.Horizontal,
            Pill(room, state, session, theme).Filter(row => row.Shown(room)).Map(row => row is Display<DarkroomState>
                ? new View.Layers(Form.Button(row, state)) { Align = UnitPoint.Center, Style = new(s_caption) }
                : Form.Button(row, state))) {
            Align = UnitPoint.Center, Wraps = true, Style = new(s_words) { Rules = s_buttons },
            Spoken = Accessible.Derived with { Role = AccessRole.Toolbar, Orientation = PhysicalAxis.Horizontal },
        })) with {
        Style = new(StyleRole.Flex),
        Tier = Tier.Strip,
        Shown = static (room, session) => session.Panel != PanelState.Closed && !session.Hidden
            && session.Tool != DarkroomInterface.Files && room.HasWordsPill(session)
            && (!room.RenderingPreview || session.Panel == PanelState.Collapsed
                || (session.Tool != DarkroomInterface.Picture && session.Tool != DarkroomInterface.Render)),
    };

    public static Pane<DarkroomState> Corner { get; } = Overlay(nameof(Corner), new Place.Floating(UnitPoint.BottomTrailing) { Region = Region.Active },
        static (room, state, session, _) => room.Picture.Frame.Map<View>(_ => room.StackFor(session).Match<View>(
            Succ: stack => CornerPrint(room, stack, state.Format.Culture),
            Fail: error => GradeRefusal(room, error, state.Format.Culture)))) with {
        Width = s_cornerWidth,
        Height = s_cornerHeight,
        Tier = Tier.Card,
        Shown = static (room, session) => session.Panel == PanelState.Closed && room.Picture.Frame.IsSome,
    };

    public static Pane<DarkroomState> Files { get; } = Veiled(nameof(Files), ProofRows.Exploded,
        static (room, session) => !room.Walled && session.Tool == DarkroomInterface.Files && ProofRows.HasProof(room, session));

    public static Pane<DarkroomState> Wall { get; } = Veiled(nameof(Wall), QueueSession.Wall,
        static (room, _) => !room.View.PlacingCamera && room.Walled);

    private static Pane<DarkroomState> Veiled(string name, Group<DarkroomState> content, Func<DarkroomState, SessionView, bool> visible)
        => new(name, new Place.Floating(UnitPoint.Center) { Region = Region.Active, Overlaps = true }, content) {
            Width = Sizing.Fill, Height = Sizing.Fill, Style = s_backdrop, Tier = Tier.Card,
            Shown = (room, session) => session.Panel != PanelState.Closed && visible(room, session),
        };

    public static Pane<DarkroomState> Loupe { get; } = Overlay(nameof(Loupe), new Place.Pointer { Offset = new Metric.Points(18f) },
        static (room, state, session, _) => from frame in room.Picture.Frame
                                            from center in session.Spot.Bind(room.Picture.Projected)
                                            select room.StackFor(session).Match(
                                                Succ: stack => Lens(room, session, frame, room.Shown(session, stack), center, state.Format.Culture),
                                                Fail: error => GradeRefusal(room, error, state.Format.Culture))) with {
        Tier = Tier.Card,
        Width = s_lens,
        Height = s_lens,
        Shown = static (room, session) => room.View.Loupe && !room.Walled && !room.Walking && !session.Hidden && session.Panel != PanelState.Closed
            && session.Tool != DarkroomInterface.Files,
    };

    private static Pane<DarkroomState> Overlay(string name, Place place, Func<DarkroomState, Snapshot<DarkroomState>, SessionView, SolvedTheme, Option<View>> draw)
        => new(name, place, new Group<DarkroomState> {
            Content = (state, session, theme, _) => [new Display<DarkroomState>((room, _) => draw(room, state, session, theme)) { Key = new Key.Named(name) }],
        });

    // --- [PICTURES]

    internal static string CameraName(DarkroomState room, Option<QueuedRender> pointed = default)
        => (pointed || room.Chosen).Filter(static entry => entry.Name.IsSome || entry.View is not RenderView.Active)
            .Map(static entry => entry.Label).IfNone(() => room.Picture.LiveCameraName.IfNone(room.Now.Label));

    private static Option<string> ViewportNote(DarkroomState room, SessionView session, CultureInfo culture)
        => room.View switch {
            _ when session.Tool == DarkroomInterface.Picture && room.View.Held<PictureTool.Frame>().IsSome => room.Picture.Frame.Map(frame => {
                using RenderSettings settings = room.Document.RenderSettings;
                using SafeFrame safe = settings.SafeFrame;
                QueuedRender entry = room.Now;
                System.Drawing.Size view = room.Picture.LiveCamera.Map(static camera => camera.Pixels).IfNone(frame.Camera.Pixels);
                System.Drawing.Size pixels = entry.Size switch {
                    RenderSize.Fixed { Pixels: var fixedSize } => fixedSize,
                    RenderSize.Viewport => entry.Region.Of(view, safe).Map(static area => area.Size).IfFail(view),
                };
                (double density, UnitSystem unit) = entry.Size is RenderSize.Fixed fixedPrint
                    ? fixedPrint.Print.IfNone((settings.ImageDpi, settings.ImageUnitSystem))
                    : (settings.ImageDpi, settings.ImageUnitSystem);
                double scale = unit is UnitSystem.None or UnitSystem.Unset or UnitSystem.CustomUnits ? 0d : RhinoMath.UnitScale(UnitSystem.Inches, unit);
                return density is > 0d and < double.PositiveInfinity && scale is > 0d and < double.PositiveInfinity
                    ? DarkroomWords.Write(culture, "Frame.PrintTag", ("w", pixels.Width), ("h", pixels.Height),
                        ("printW", (pixels.Width * scale / density).ToString("0.0##", culture)),
                        ("printH", (pixels.Height * scale / density).ToString("0.0##", culture)),
                        ("unit", Localization.UnitSystemName(unit, capitalize: false, singular: true, abbreviate: true)), ("dpi", density))
                    : DarkroomWords.Write(culture, "Frame.Pixels", ("w", pixels.Width), ("h", pixels.Height));
            }),
            { Plain: true } => Some(DarkroomWords.Write(culture, "Picture.AsRhinoMadeIt")),
            _ when room.StoppedBanner => room.Picture.Stopped.Map(stopped => DarkroomWords.Write(culture,
                "Picture.StoppedElapsed", ("span", DarkroomWords.FormatSpan(stopped.State.Elapsed, culture)))),
            _ when room.Run.Running && room.Now is { Frames: > 1 } current => room.Run.TakeOf(current.Id)
                .Map(take => DarkroomWords.Write(culture, "Run.RowFrame", ("current", int.Min(take.Frames.Count + 1, current.Frames)), ("total", current.Frames))),
            _ when ModelReference(room, session) && room.View.Proof.IsNone => Some(DarkroomWords.Write(culture, "Strip.Model")),
            _ when SceneLighting.HasOlderPicture(room) => Some(DarkroomWords.Write(culture, "SceneLight.RenderEarlier")),
            _ => None,
        };

    private static bool ModelReference(DarkroomState room, SessionView session)
        => session.Tool == DarkroomInterface.Picture && room.ShowingModel && room.View.Tool.IsNone;

    private static View.Text GradeRefusal(DarkroomState room, Error error, CultureInfo culture)
        => new View.Text(DarkroomWords.Refusal(error, RhinoQuantities.Of(room.Document), culture)) {
            Role = TypeRole.Note,
            Style = new(StyleRole.Caption) { States = [StyleState.Refused] },
        };

    private static View.Layers CornerPrint(DarkroomState room, EffectChain stack, CultureInfo culture) {
        string caption = CameraName(room);
        string help = DarkroomWords.Write(culture, "Corner.Hint");
        Seq<View> words = [
            new View.Text(caption) { Style = new(StyleRole.OverlayCaption), MaxLines = 1 },
            .. Conversions.Present(!room.Picture.Changes.IsEmpty,
                (View)new View.Text(DarkroomWords.Write(culture, "Picture.ChangesSince", ("count", room.Picture.Changes.Count))) {
                    Style = new(StyleRole.OverlayCaption), Role = TypeRole.Note,
                }).ToSeq(),
        ];
        return new View.Layers(
            new LivePicture(RenderPicture.Thumbnail(room, stack)).Grown(),
            new View.Flex(PhysicalAxis.Vertical, words) { Align = UnitPoint.Bottom }.Grown()) {
            Behavior = Behavior.None with {
                Help = new View.Text(help),
                Part = new Part.Press(static _ => unitIO) {
                    Held = Some<Func<bool, IO<Unit>>>(held => DarkroomState.Write(room.Document, view => view with { CornerHeld = held })),
                    Activated = Some<Func<SKRect, IO<Unit>>>(_ => DarkroomPanel.Interface.Show(room.Document, expand: true).Map(static _ => unit)),
                },
            },
            Spoken = Accessible.Derived with { Role = AccessRole.Button, Label = caption, Help = help },
            BoxSizing = new BoxSizing(s_cornerWidth, s_cornerHeight),
        };
    }

    private static View Lens(DarkroomState room, SessionView session, GradedFrame frame, PictureKind kind, UnitPoint center, CultureInfo culture)
        => room.View.ViewportComparison.IsSome || room.View.CornerHeld || (session.Tool == DarkroomInterface.Views && room.View.ShowViewport)
            || (session.Tool == DarkroomInterface.Picture && !room.View.Plain && ((room.ShowingModel && room.View.Tool.IsNone)
                || room.View.Proof.Exists(static proof => proof is PicturePreview.Layer { Mode: LayerProof.Difference })
                || room.View.Tool.Exists(static tool => tool is PictureTool.Strip or PictureTool.Part or PictureTool.Vary)))
            || kind is PictureKind.Keyed { Against: CompareSide.Model } or PictureKind.Film or PictureKind.ModelCapture
            ? new View.Text(DarkroomWords.Write(culture, "Rail.LoupeSingle")) { Role = TypeRole.Body, Style = new(StyleRole.Caption) }
            : Magnified(room, frame, kind, center);

    private static View.Layers Magnified(DarkroomState room, GradedFrame frame, PictureKind kind, UnitPoint center) {
        Vector2 at = frame.Extent.Point(center.Vector);
        SKPointI pixel = new(int.Min(frame.Extent.Width - 1, (int)at.X), int.Min(frame.Extent.Height - 1, (int)at.Y));
        return new View.Layers(new LivePicture(new ItemPicture.Live((frame, room.Picture.Revision, room.Picture.RegisteredPrevious, kind, pixel),
            _ => RenderPicture.Loupe(room, frame, kind, center))) {
            Rules = new ImageRules { Rendering = ImageRendering.CrispEdges },
        }.Grown()) {
            Style = new Look(StyleRole.Ring) {
                Rules = new([(StyleRole.Ring, ViewStyle.Empty with {
                Clip = Clipping.Content,
                Shape = new Shape.Capsule(),
                Strokes = Seq(new Stroke(s_ink)),
                Lengths = [(StyleLength.Stroke, new Metric.Points(1.5f))],
            })]),
            },
            BoxSizing = new BoxSizing(s_lens, s_lens),
        };
    }

    // --- [RAIL]

    private static View Rail(DarkroomState room, CultureInfo culture, SessionView session, SolvedTheme theme) {
        View bare = Button("Bare", DarkroomWords.Write(culture, session.Hidden ? "Rail.ShowControls" : "Rail.Bare"), Some(ToggleBare(room.Document)), []) with {
            Style = new(s_restore) { Rules = s_buttons },
        };
        bool grading = room.Picture.Frame.IsSome && !room.RenderingPreview && !room.Run.InProgress;
        View Tool<TTool>(string icon, string label, TTool tool, bool docked = false) where TTool : PictureTool
            => Button(icon, DarkroomWords.Write(culture, label),
                room.Picture.Frame.Filter(_ => grading && (!docked || !room.Walking))
                    .Map(_ => DarkroomPanel.Interface.Show(room.Document, expand: docked).Bind(shown =>
                        DarkroomState.Write(room.Document, view => OpenTool(room with { View = view }, tool))
                        >> shown.Session.Show(static state => state with { Layout = state.Layout with { Tool = DarkroomInterface.Picture }, Hidden = false }))),
                room.View.Held<TTool>().IsSome ? [StyleState.Chosen] : [],
                help: (room.Picture.Frame.IsNone, grading, docked && room.Walking) switch {
                    (true, _, _) => Some(DarkroomWords.Write(culture, "Rail.NeedsPicture")),
                    (_, false, _) => Some(DarkroomWords.Write(culture, "Rail.AfterRender")),
                    (_, _, true) => Some(DarkroomWords.Write(culture, "Pill.Back")),
                    _ => None,
                });
        Seq<View> tools = [
            Tool("Light", "Rail.Light", new PictureTool.Light()),
            Tool("Compare", "Rail.Compare", new PictureTool.Compare(new FrameKey.Line(new UnitLine(UnitPoint.Bottom, UnitPoint.Top)), new CompareSide.Plain())),
            Tool("Levels", "Rail.Stops", new PictureTool.Stops()),
            Tool("Layers", "Rail.Layers", new PictureTool.Layers(), docked: true),
            Tool("Frame", "Rail.Frame", new PictureTool.Frame(room.View.Region.IsSome ? new FrameRatio.Crop() : new FrameRatio.Whole())),
        ];
        float separation = theme.Points(Gap.Group);
        float length = (tools.Count + 2) * theme.Control + (tools.Count - 1) * theme.Points(Gap.Inner) + 2f * separation;
        float floatingHeight = session.Stage.Regions.Head.Map(static region => region.Frame.Height).IfNone(session.Stage.Bounds.Height);
        PhysicalAxis axis = floatingHeight < length + 2f * theme.Points(Gap.Float) ? PhysicalAxis.Horizontal : PhysicalAxis.Vertical;
        Operation<DarkroomState> render = RenderRows.Primary(room, culture);
        Seq<Command<Unit>> renderMenu = room.Picture.Frame.IsSome ? [
            Row.Run<Unit>(DarkroomWords.Write(culture, "Rail.Plain"),
                _ => DarkroomState.Write(room.Document, view => view with { Plain = !view.Plain, ModelReference = None })),
            Row.Run<Unit>(DarkroomWords.Write(culture, "Rail.Loupe"),
                _ => DarkroomState.Write(room.Document, view => view with { Loupe = !view.Loupe })),
        ] : [];
        return session.Hidden
            ? new View.Layers(bare) {
                Align = UnitPoint.BottomTrailing,
                BoxSizing = new BoxSizing(axis.Map(horizontal: DarkroomInterface.Fixed(length), vertical: Sizing.Content),
                    axis.Map(horizontal: Sizing.Content, vertical: DarkroomInterface.Fixed(length))),
            }
            : new View.Flex(axis,
            Button("Render", render.Name.IfNone(() => DarkroomWords.Write(culture, "Picture.RenderEmpty")),
                render.Shown(room) ? render.Effect(room).ToOption() : None, room.Run.InProgress || room.RenderingPreview
                    ? [StyleState.Chosen] : [], renderMenu),
            new View.Flex(axis, tools) { Gap = Gap.Inner },
            ModelReference(room, session)
                ? Button("Picture", DarkroomWords.Write(culture, "Rail.ReturnPicture"), Some(DarkroomState.Write(room.Document,
                    static view => view with { ModelReference = None })), [])
                : bare) {
                Style = new(StyleRole.Flex) { Rules = new([(StyleRole.Flex, new ViewStyle { Lengths = [(StyleLength.Gap, new Metric.Points(separation))] })]) },
                Spoken = Accessible.Derived with { Role = AccessRole.Toolbar, Orientation = axis },
            };
    }

    internal static DarkroomView OpenTool<TTool>(DarkroomState room, TTool tool) where TTool : PictureTool
        => (room.Walled ? room.ShutWall() : room).Tooled(room.View.Held<TTool>().IsSome ? None : Some<PictureTool>(tool)).View;

    private static IO<Unit> ToggleBare(RhinoDoc doc) => DarkroomPanel.Interface.Show(doc).Bind(static shown => shown.Session.Show(static state => state with { Hidden = !state.Hidden }));

    private static View.Flex Button(string symbol, string label, Option<IO<Unit>> run, HashSet<StyleState> states,
        Seq<Command<Unit>> menu = default, Option<string> help = default)
        => new(PhysicalAxis.Horizontal, IconFor(symbol).Map<View>(static icon => new View.Glyph(icon)).IfNone(() => new View.Text(label))) {
            Key = new Key.Named(symbol),
            Align = UnitPoint.Center,
            BoxSizing = new BoxSizing(new Sizing.Fixed(new Metric.Controls(1f)), new Sizing.Fixed(new Metric.Controls(1f))),
            Style = new Look(s_tile) { Rules = s_buttons, States = run.IsSome ? states : states.TryAdd(StyleState.Disabled) },
            Behavior = Behavior.None with { Part = run.Map<Part>(held => new Part.Press(_ => held)), Menu = menu, Help = new View.Text(help.IfNone(label)) },
            Spoken = Accessible.Derived with { Role = AccessRole.Button, Label = label, Help = help },
        };

    // --- [WORDS]

    private static Seq<Row<DarkroomState>> Pill(DarkroomState room, Snapshot<DarkroomState> state, SessionView session, SolvedTheme theme) {
        CultureInfo culture = state.Format.Culture;
        return room.View.ViewportComparison.Map(styles => ComparisonStrip.Rows(room, styles, state))
            .IfNone(() => (room.Walking, room.StoppedBanner) switch {
                (true, _) => [
                    Said(DarkroomWords.Write(culture, "Pill.WalkedAway")),
                    ViewRows.AddView with { Name = DarkroomWords.Write(culture, "Pill.AddView") },
                    Row.Run<DarkroomState>(DarkroomWords.Write(culture, "Pill.Back"), static held => held.Picture.Approach(held.Document)),
                ],
                (false, true) => [
                    Said(DarkroomWords.Write(culture, "Pill.Stopped"), DarkroomWords.Write(culture, "Pill.StoppedHint")),
                    Row.Run<DarkroomState>(DarkroomWords.Write(culture, "Pill.Continue"), static held => QueueRun.Act(held.Document, new RunAct.Now(held.Now))),
                    new Operation<DarkroomState>(held => held.Picture.Frame.ToFin(Fault.Of(RhinoReason.Missing, nameof(PictureReading.Frame)))
                        .Map(frame => RenderRows.Keep(held, frame, culture))) { Name = DarkroomWords.Write(culture, "Pill.Keep") },
                ],
                (false, false) => room.View.Tool.Filter(_ => session.Tool == DarkroomInterface.Picture && room.Picture.Active.IsNone).Bind(tool => tool switch {
                    PictureTool.Changes => Some(RenderRows.Changes(room, culture)),
                    PictureTool.Strip strip => Some(ComparisonStrip.Rows(room, strip.Bands, state, theme)),
                    PictureTool.Part mask => room.Stack.Find(mask.Effect).Map(effect => MaskTool.Rows(room, mask, effect)),
                    PictureTool.Vary vary => room.Stack.Find(vary.Effect).Map(effect => VariationTool.Rows(room, vary, effect)),
                    PictureTool.HuePick pick => Some(Seq<Row<DarkroomState>>(Said(DarkroomWords.Write(culture, "Picture.PickHue"),
                        room.Stack.Find(pick.Effect).Map(static effect => effect.Kind.Name)), Done(culture))),
                    PictureTool.Compare compare => Some(CompareControls.Rows(room, compare, state)),
                    PictureTool.Frame frame => Some(FrameControls.Rows(room, frame, state)),
                    PictureTool.Light or PictureTool.Stops or PictureTool.Layers => None,
                }).IfNone(() => RenderRows.ActiveRender(room, culture)),
            });
    }

    internal static Display<DarkroomState> Said(string caption, Option<string> detail = default)
        => Row.Show<DarkroomState>(caption, _ => new View.Flex(PhysicalAxis.Horizontal, Seq<View>(new View.Text(caption) { Role = TypeRole.Body, MaxLines = 1 })
            + detail.Map<View>(static text => new View.Text(text) { Role = TypeRole.Body, Style = new(StyleRole.Caption), MaxLines = 1 }).ToSeq()) {
            Align = UnitPoint.Center, Gap = Gap.Inset,
        });

    internal static Display<DarkroomState> MenuFor(Key key, string label, Seq<Row<DarkroomState>> choices, Snapshot<DarkroomState> state,
        Option<string> detail = default)
        => Row.Show<DarkroomState>(key.Identifier, _ => new View.Opening(
            new View.Flex(PhysicalAxis.Horizontal, [
                new View.Text(label) { Role = TypeRole.Label, MaxLines = 1 },
                .. detail.Map<View>(static note => new View.Text(note) { Role = TypeRole.Body, Style = new(StyleRole.Caption), MaxLines = 1 }).ToSeq(),
                new View.Layers {
                    Style = new(StyleRole.Chevron) { Transform = SKMatrix.CreateRotationDegrees(90f) },
                    BoxSizing = new BoxSizing(DarkroomInterface.Fixed(10f), DarkroomInterface.Fixed(10f)),
                },
            ]) {
                Style = new(StyleRole.Button), Align = UnitPoint.Center, Gap = Gap.Inner,
                Spoken = Accessible.Derived with { Role = AccessRole.PopUpButton, Label = label },
            },
            new Lazy<View>(() => new Menu<DarkroomState>(choices, state))) {
            Side = UnitPoint.Top,
            Spoken = Accessible.Derived with { Role = AccessRole.PopUpButton, Label = label },
        });

    internal static Update<DarkroomState> Done(CultureInfo culture) => Row.Change<DarkroomState>(DarkroomWords.Write(culture, "Pill.Done"), static room => room.Tooled(None));
}

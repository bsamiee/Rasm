using System.Globalization;
using System.Numerics;
using Darkroom.Queue;
using Rasm.Imaging.Effects;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.UI;
using Rasm.UI.Accessibility;
using Rasm.UI.Controls;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Values;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Media;
using Rasm.UI.Mounting;
using Rasm.UI.Parts;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;
using Rhino;
using Rhino.Display;
using Rhino.Render;
using Rhino.UI;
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
    private static readonly Look s_focus = new(StyleRole.Flex) {
        Rules = new([
            (s_focusHalo, Traced(3f, new ColorValue.Fixed(new Unicolour("#000000")) { Alpha = Fraction.Create(0.51f) })),
            (s_focusLine, Traced(1.1f, new ColorValue.Fixed(new Unicolour("#FFFFFF")))),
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
    private static readonly ViewStyle s_pointed = new() { Opacity = Fraction.MaxValue, Strokes = Seq(new Stroke(s_ink)) };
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
    private static readonly ViewStyle s_action = Frost with {
        Fills = Seq<Material>(new Material.Solid(new ColorValue.Ground { Alpha = Fraction.Create(0.68f) })),
        Lengths = [(StyleLength.Radius, Gap.Cell), (StyleLength.Extent, new Metric.Controls(1f)), (StyleLength.Inset, Gap.Inner)],
    };
    private static readonly StyleSheet s_buttons = new([
        (s_tile, ViewStyle.Unpainted with {
            Backdrop = Glass,
            Fills = Seq<Material>(new Material.Solid(new ColorValue.Ground { Alpha = Fraction.Create(0.575f) })),
            Text = s_ink,
            Lengths = [(StyleLength.Radius, new Metric.Points(4f)), (StyleLength.Stroke, new Metric.Points(1f))],
            States = [
                (StyleState.Chosen, s_active),
                (StyleState.Hovered, s_pointed),
                (StyleState.Focused, s_pointed),
            ],
        }),
        (s_restore, new ViewStyle { Opacity = Fraction.Create(0.4f) }),
        (s_words, ViewStyle.Unpainted with {
            Lengths = [(StyleLength.Gap, Gap.Cell)],
            Within = [
                (s_caption, s_action),
                (StyleRole.Button, s_action with {
                    States = [(StyleState.Primary, s_active), (StyleState.Chosen, s_active), (StyleState.Hovered, s_pointed)],
                }),
            ],
        }),
    ]);
    private static readonly UnitLine s_divider = new(UnitPoint.Bottom, UnitPoint.Top);
    private static readonly Sizing s_cornerWidth = new Sizing.Fixed(new Metric.Points(150f));
    private static readonly Sizing s_cornerHeight = new Sizing.Fixed(new Metric.Points(102f));
    private static readonly Sizing s_lens = new Sizing.Fixed(new Metric.Points(165f));

    public static Pane<DarkroomState> Tiles { get; } = new(nameof(Tiles), new Place.Floating(UnitPoint.TopTrailing) { Region = Region.Active },
        new Group<DarkroomState> {
            Content = static (state, session, theme, _) => [
                Row.Show<DarkroomState>(nameof(Tiles), room => Rail(room, state.Format.Culture, session, theme)),
            ],
        }) {
        Style = new(StyleRole.Flex),
        Tier = Tier.Strip,
        WhileHidden = true,
        Shown = static (_, session) => session.Panel != PanelState.Closed,
    };

    public static Pane<DarkroomState> Title { get; } = new(nameof(Title), new Place.Floating(UnitPoint.Start) { Region = Region.Active },
        new Group<DarkroomState> {
            Content = static (state, _, _, _) => [
                new Display<DarkroomState>((room, _) => ViewportNote(room, state.Hovered.Filter(_ => state.Held.IsNone), state.Format.Culture)
                    .Map<View>(static note => new View.Text(note))),
            ],
        }) {
        Tier = Tier.Tag,
        Shown = static (room, session) => session.Panel != PanelState.Closed && !session.Hidden
            && (room.View.Held<PictureTool.Frame>().IsSome || room.CanPreview || room.View.Plain || room.StoppedBanner || (room.Run.Running && room.Now.Frames > 1)),
    };

    public static Pane<DarkroomState> Focus { get; } = new(nameof(Focus), new Place.Floating(UnitPoint.Center) { Overlaps = true },
        new Group<DarkroomState> {
            Content = static (_, session, theme, _) => [
                new Display<DarkroomState>((room, _) => Proof(room, session).Bind(proof =>
                    from region in session.Stage.Regions.Head.Filter(static region => region.Window.IsNone)
                    from point in room.Picture.Projected(region.Key, proof.Spot)
                    let target = new Vector2(region.Frame.Left, region.Frame.Top) + point.Vector * new Vector2(region.Frame.Width, region.Frame.Height)
                    let bounds = SKRect.Inflate(session.Stage.Bounds, -theme.Points(Gap.Float), -theme.Points(Gap.Float))
                    where bounds.Contains(target.X, target.Y)
                    select Lead(bounds, proof.Edge, proof.Frame, target, theme.Control / 2f))),
            ],
        }) {
        Width = Sizing.Fill,
        Height = Sizing.Fill,
        Style = new(StyleRole.Flex),
        Shown = static (room, session) => session.Panel == PanelState.Docked && session.Tool == DarkroomInterface.Picture
            && !session.Hidden && room.CanPreview && Proof(room, session).IsSome,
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

    public static Pane<DarkroomState> Words { get; } = new(nameof(Words), new Place.Floating(UnitPoint.Bottom) { Region = Region.Active },
        new Group<DarkroomState> {
            Content = static (state, session, _, _) => [
                Row.Show<DarkroomState>(nameof(Words), room => new View.Flex(PhysicalAxis.Horizontal,
                    Pill(room, state, session).Filter(row => row.Shown(room)).Map(row => row is Display<DarkroomState>
                        ? Form.Button(row, state) with { Style = new(s_caption) }
                        : Form.Button(row, state))) {
                    Align = UnitPoint.Center,
                    Wraps = true,
                    Style = new(s_words) { Rules = s_buttons },
                    Spoken = Accessible.Derived with { Role = AccessRole.Toolbar, Orientation = PhysicalAxis.Horizontal },
                }),
            ],
        }) {
        Tier = Tier.Strip,
        Shown = static (room, session) => session.Panel != PanelState.Closed && !session.Hidden
            && session.Tool != DarkroomInterface.Files && room.HasWordsPill(session),
    };

    public static Pane<DarkroomState> Corner { get; } = new(nameof(Corner), new Place.Floating(UnitPoint.BottomTrailing) { Region = Region.Active },
        new Group<DarkroomState> {
            Content = static (state, session, _, _) => [
                new Display<DarkroomState>((room, _) => room.Picture.Frame.Map<View>(frame => CornerPrint(room, frame, room.StackFor(session), state.Format.Culture))),
            ],
        }) {
        Width = s_cornerWidth,
        Height = s_cornerHeight,
        Tier = Tier.Card,
        Shown = static (room, session) => session.Panel == PanelState.Closed && room.Picture.Frame.IsSome,
    };

    public static Pane<DarkroomState> Layers { get; } = new(nameof(Layers), new Place.Floating(UnitPoint.Center) { Region = Region.Active, Overlaps = true },
        new Group<DarkroomState> {
            Content = static (state, session, theme, _) =>
                session.Tool == DarkroomInterface.Files ? [FileRows.Exploded] : [EffectRows.Exploded(state, theme,
                    session.Stage.Regions.Head.Map(static region => region.Frame.Size).IfNone(session.Stage.Bounds.Size))],
        }) {
        Width = Sizing.Fill,
        Height = Sizing.Fill,
        Style = s_backdrop,
        Tier = Tier.Card,
        Shown = static (room, session) => session.Panel != PanelState.Closed && !room.Walled && (session.Tool == DarkroomInterface.Files
            || (session.Tool == DarkroomInterface.Picture && room.View.Held<PictureTool.Layers>().IsSome && !room.Walking)),
    };

    public static Pane<DarkroomState> Wall { get; } = new(nameof(Wall), new Place.Floating(UnitPoint.Center) { Region = Region.Active, Overlaps = true },
        ViewRows.Wall) {
        Width = Sizing.Fill,
        Height = Sizing.Fill,
        Style = s_backdrop,
        Tier = Tier.Card,
        Shown = static (room, session) => session.Panel != PanelState.Closed && !room.View.PlacingCamera && room.Walled,
    };

    public static Pane<DarkroomState> Loupe { get; } = new(nameof(Loupe), new Place.Pointer { Offset = new Metric.Points(18f) },
        new Group<DarkroomState> {
            Content = static (_, session, _, _) => [
                new Display<DarkroomState>((room, _) => from frame in room.Picture.Frame
                    from center in session.Spot.Bind(room.Picture.Projected)
                    select (View)Lens(room, frame, room.StackFor(session), center)),
            ],
        }) {
        Tier = Tier.Card,
        Width = s_lens,
        Height = s_lens,
        Shown = static (room, session) => room.View.Loupe && !room.Walled && !room.Walking && !session.Hidden && session.Panel != PanelState.Closed
            && session.Tool != DarkroomInterface.Files && room.Picture.Frame.IsSome && session.Spot.Bind(room.Picture.Projected).IsSome,
    };

    // --- [PICTURES]

    internal static string CameraName(DarkroomState room, Option<QueuedRender> pointed = default)
        => (pointed || room.Chosen).Filter(static entry => entry.Name.IsSome || entry.View is not RenderView.Active)
            .Map(static entry => entry.Label).IfNone(() => room.Document.Views.ActiveView?.ActiveViewport.Name ?? room.Now.Label);

    private static Option<string> ViewportNote(DarkroomState room, Option<Key> pointed, CultureInfo culture) {
        Option<Key> hover = pointed.Filter(_ => room.CanPreview);
        return room.View switch {
            _ when room.View.Held<PictureTool.Frame>().IsSome => room.Picture.Frame.Map(frame => {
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
            _ when room.View.Plain || hover == Some(EffectRows.RenderSourceKey)
                => Some(DarkroomWords.Write(culture, "Picture.AsRhinoMadeIt")),
            _ when room.StoppedBanner => room.Picture.Stopped.Map(stopped => DarkroomWords.Write(culture,
                "Picture.StoppedElapsed", ("span", DarkroomWords.FormatSpan(stopped.State.Elapsed, culture)))),
            _ when room.Run.Running && room.Now is { Frames: > 1 } current => room.Run.TakeOf(current.Id)
                .Map(take => DarkroomWords.Write(culture, "Run.RowFrame", ("current", int.Min(take.Frames.Count + 1, current.Frames)), ("total", current.Frames))),
            _ => EffectRows.Pointed(room, hover).Map(effect => DarkroomWords.Write(culture,
                effect.On ? "Picture.WithoutEffect" : "Picture.EffectOff", ("effect", effect.Kind.Name))),
        };
    }

    private static View.Layers CornerPrint(DarkroomState room, GradedFrame frame, EffectChain stack, CultureInfo culture) {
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
            new LivePicture(new ItemPicture.Live((frame, room.Picture.Revision, stack),
                size => RenderPicture.Frame(PictureCache.Of(room.Document), room, stack, None, size))).Grown(),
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

    private static View.Layers Lens(DarkroomState room, GradedFrame frame, EffectChain stack, UnitPoint center) {
        Vector2 at = frame.Extent.Point(center.Vector);
        SKPointI pixel = new(int.Min(frame.Extent.Width - 1, (int)at.X), int.Min(frame.Extent.Height - 1, (int)at.Y));
        return new View.Layers(new LivePicture(new ItemPicture.Live((frame, room.Picture.Revision, stack, pixel),
            _ => RenderPicture.Loupe(PictureCache.Of(room.Document), room, frame, stack, center))) {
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
        Option<IO<Unit>> toggle = session.Hidden || room.Picture.Frame.IsSome ? Some(ToggleBare(room.Document)) : None;
        View bare = Button("Bare", DarkroomWords.Write(culture, session.Hidden ? "Rail.ShowControls" : "Rail.Bare"), toggle, []);
        View Tool<TTool>(string icon, string label, TTool tool) where TTool : PictureTool
            => Button(icon, DarkroomWords.Write(culture, label),
                room.Picture.Frame.Map(_ => DarkroomPanel.Interface.Show(room.Document).Bind(shown =>
                    DarkroomState.Write(room.Document, view => OpenTool(room with { View = view }, tool))
                    >> shown.Session.Show(static state => state with { Layout = state.Layout with { Tool = DarkroomInterface.Picture } }))),
                room.View.Held<TTool>().IsSome ? [StyleState.Chosen] : []);
        Seq<View> tools = [
            Tool("Light", "Rail.Light", new PictureTool.Light()),
            Tool("Compare", "Rail.Compare", new PictureTool.Compare(new FrameKey.Line(s_divider), new CompareSide.Plain())),
            Tool("Levels", "Rail.Stops", new PictureTool.Stops()),
            Tool("Layers", "Rail.Layers", new PictureTool.Layers()),
            Tool("Frame", "Rail.Frame", new PictureTool.Frame(new FrameRatio.Whole())),
        ];
        float separation = 2f * theme.Points(Gap.Inner) + 4f;
        Operation<DarkroomState> render = EffectRows.RenderAction(room, culture);
        return session.Hidden
            ? new View.Layers(bare with { Style = bare.Style with { Role = s_restore } }) {
                Align = UnitPoint.Bottom,
                BoxSizing = new BoxSizing(Sizing.Content, new Sizing.Fixed(new Metric.Points(
                    (tools.Count + 2) * theme.Control + (tools.Count - 1) * theme.Points(Gap.Inner) + 2f * separation))),
            }
            : new View.Flex(PhysicalAxis.Vertical,
            Button("Render", render.Name.IfNone(() => DarkroomWords.Write(culture, "Picture.RenderEmpty")),
                render.Shown(room) ? render.Effect(room).ToOption() : None, [], [
                Row.Run<Unit>(DarkroomWords.Write(culture, "Rail.Plain"),
                    _ => DarkroomState.Write(room.Document, view => view with { Plain = !view.Plain })),
                Row.Run<Unit>(DarkroomWords.Write(culture, "Rail.Loupe"),
                    _ => DarkroomState.Write(room.Document, view => view with { Loupe = !view.Loupe })),
            ]),
            new View.Flex(PhysicalAxis.Vertical, tools) { Gap = Gap.Inner }, bare) {
                Style = new(StyleRole.Flex) { Rules = new([(StyleRole.Flex, new ViewStyle { Lengths = [(StyleLength.Gap, new Metric.Points(separation))] })]) },
                Spoken = Accessible.Derived with { Role = AccessRole.Toolbar, Orientation = PhysicalAxis.Vertical },
            };
    }

    internal static DarkroomView OpenTool<TTool>(DarkroomState room, TTool tool) where TTool : PictureTool
        => (room.Walled ? room.ShutWall() : room).Tooled(room.View.Held<TTool>().IsSome ? None : Some<PictureTool>(tool)).View;

    private static IO<Unit> ToggleBare(RhinoDoc doc) => DarkroomPanel.Interface.Show(doc).Bind(static shown => shown.Session.Show(static state => state with { Hidden = !state.Hidden }));

    private static View.Flex Button(string symbol, string label, Option<IO<Unit>> run, HashSet<StyleState> states, Seq<Command<Unit>> menu = default)
        => new(PhysicalAxis.Horizontal, IconFor(symbol).Map<View>(static icon => new View.Glyph(icon)).IfNone(() => new View.Text(label))) {
            Key = new Key.Named(symbol),
            Align = UnitPoint.Center,
            BoxSizing = new BoxSizing(new Sizing.Fixed(new Metric.Controls(1f)), new Sizing.Fixed(new Metric.Controls(1f))),
            Style = new Look(s_tile) { Rules = s_buttons, States = run.IsSome ? states : states.TryAdd(StyleState.Disabled) },
            Behavior = Behavior.None with { Part = run.Map<Part>(held => new Part.Press(_ => held)), Menu = menu, Help = new View.Text(label) },
            Spoken = Accessible.Derived with { Role = AccessRole.Button, Label = label },
        };

    // --- [WORDS]

    private static Seq<Row<DarkroomState>> Pill(DarkroomState room, Snapshot<DarkroomState> state, SessionView session) {
        CultureInfo culture = state.Format.Culture;
        return room.View.ViewportComparison.Map(styles => DarkroomStrip.BandWords(room, styles, state.Hovered))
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
                        .Map(frame => Keep(held, frame, culture))) { Name = DarkroomWords.Write(culture, "Pill.Keep") },
                ],
                (false, false) => room.View.Tool.Filter(_ => session.Tool == DarkroomInterface.Picture && room.Picture.Active.IsNone).Bind(tool => tool switch {
                    PictureTool.Changes => Some(Changes(room, culture)),
                    PictureTool.Strip strip => Some(DarkroomStrip.BandWords(room, strip.Bands, state.Hovered)),
                    PictureTool.Part or PictureTool.Vary => Some(PicturePart.Words(room)),
                    PictureTool.HuePick pick => Some(Seq<Row<DarkroomState>>(Said(DarkroomWords.Write(culture, "Picture.PickHue"),
                        room.Stack.Find(pick.Effect).Map(static effect => effect.Kind.Name)), Done(culture))),
                    PictureTool.Compare compare => Some(Compare(room, compare, culture)),
                    PictureTool.Frame frame => Some(Framing(room, frame, state)),
                    PictureTool.Light or PictureTool.Stops or PictureTool.Layers => None,
                }).IfNone(() => ActiveRender(room, culture)),
            });
    }

    internal static Seq<Row<DarkroomState>> ActiveRender(DarkroomState room, CultureInfo culture)
        => room.Picture.Active.Map(active => {
            bool paused = active.State.Status is RenderStatus.Paused;
            Row<DarkroomState> Control(string label, Func<RenderSession, IO<Unit>> act)
                => Row.Run<DarkroomState>(DarkroomWords.Write(culture, label), _ =>
                    RenderSession.Find(active.Id).Bind(found => found.Map(act).IfNone(unitIO)));
            Display<DarkroomState> words = Said(DarkroomWords.Write(culture, paused ? "Pill.Paused" : "Pill.Rendering", ("view", room.Now.Label)),
                DarkroomWords.Write(culture, "Pill.Nowhere"));
            Row<DarkroomState> stop = Control("Pill.Stop", static render => render.Stop);
            return paused || active.State.CanPause
                ? Seq(words, Control(paused ? "Pill.Continue" : "Run.Pause", render => render.SetPaused(!paused)), stop)
                : Seq(words, stop);
        }).IfNone([]);

    private static IO<Unit> Keep(DarkroomState room, GradedFrame frame, CultureInfo culture)
        => from draft in IO.lift(() => room.Now)
           let entry = room.Queue.Equivalent(draft).IfNone(() => draft with { Active = false })
           from saved in KeptFrames.Keep(entry.Id, room.View.Moment, frame, room.Run.Settings.KeptSide, frame.Stamp)
           from added in unless(room.Queue.Entries.Exists(held => held.Id == entry.Id), RenderQueue.Of(room.Document).Write(new Commit<RenderQueue>(
               DarkroomWords.Write(culture, "Undo.View.Added", ("view", entry.Label)),
               queue => queue.Added(entry)))).As()
           from shown in DarkroomState.Write(room.Document, view => view with {
               Entry = Some(entry.Id),
               DismissedStop = room.Picture.Stopped.Map(static stopped => stopped.Id),
           })
           select unit;

    internal static Option<string> ChannelName(RenderChannel channel, CultureInfo culture)
        => channel switch {
            RenderChannel.Standard { Channel: RenderWindow.StandardChannels.NormalXYZ } => Some(DarkroomWords.Write(culture, "Compare.Normal")),
            RenderChannel.Standard { Channel: RenderWindow.StandardChannels.ObjectIds } => Some(DarkroomWords.Write(culture, "Files.Layer.Objects")),
            RenderChannel.Standard { Channel: RenderWindow.StandardChannels.MaterialIds } => Some(DarkroomWords.Write(culture, "Files.Layer.Materials")),
            RenderChannel.Standard or RenderChannel.Custom => None,
        };

    private static Seq<Row<DarkroomState>> Compare(DarkroomState room, PictureTool.Compare compare, CultureInfo culture) {
        string model = DarkroomWords.Write(culture, "Pill.Model");
        Row<DarkroomState> Sided(string name, CompareSide side)
            => Row.Change<DarkroomState>(name, held => held.Tooled(Some<PictureTool>(compare with { Against = side }))) with {
                Emphasis = side == compare.Against || (side is CompareSide.Model && compare.Against is CompareSide.Channel)
                    ? Emphasis.Primary : Emphasis.Standard,
            };
        Seq<RenderChannel> present = room.Picture.Frame.Map(static frame => frame.Channels).IfNone([]);
        Seq<Row<DarkroomState>> channels = present.Choose(channel =>
            ChannelName(channel, culture).Map(label => Sided(label, new CompareSide.Channel(channel))));
        Seq<(string Label, FrameKey Key)> axes = [
            ("Pill.Line", compare.By is FrameKey.Line ? compare.By : new FrameKey.Line(s_divider)),
            ("Pill.Light", compare.By is FrameKey.Light ? compare.By : new FrameKey.Light()),
            .. room.Picture.Frame.Bind(static frame => frame.DepthRange)
            .Map(depth => ("Pill.Distance", Key: compare.By is FrameKey.Distance ? compare.By
                : new FrameKey.Distance(room.Picture.Sample(room.View.Spot).Bind(static sample => sample.Distance)
                    .Filter(distance => distance >= depth.Near && distance <= depth.Far)
                    .IfNone(() => UnitsNet.Length.FromMeters((depth.Near.Meters + depth.Far.Meters) / 2d))))).ToSeq(),
        ];
        return [
            Said(DarkroomWords.Write(culture, "Pill.Compare")),
            Sided(DarkroomWords.Write(culture, "Pill.Render"), new CompareSide.Plain()),
            .. room.Picture.Previous.IsSome ? Seq(Sided(DarkroomWords.Write(culture, "Pill.Last"), new CompareSide.Prior())) : [],
            new Group<DarkroomState>(Sided(model, new CompareSide.Model(DisplayModeDescription.ShadedId)).Cons(channels)) { Name = model },
            .. axes.Map<Row<DarkroomState>>(choice => Row.Change<DarkroomState>(DarkroomWords.Write(culture, choice.Label),
                held => held.Tooled(Some<PictureTool>(compare with { By = choice.Key }))) with {
                Emphasis = choice.Key == compare.By ? Emphasis.Primary : Emphasis.Standard,
            }),
            Done(culture),
        ];
    }

    private static Seq<Row<DarkroomState>> Framing(DarkroomState room, PictureTool.Frame frame, Snapshot<DarkroomState> state) {
        CultureInfo culture = state.Format.Culture;
        Seq<FrameRatio> ratios = [new FrameRatio.Whole(), FrameRatio.ThreeTwo, FrameRatio.SixteenNine, FrameRatio.TwoOne, FrameRatio.Square];
        string safe = DarkroomWords.Write(culture, "Frame.Safe");
        Seq<FrameRatio.Paper> papers = FrameRatio.Regional(FrameRatio.RegionOf(culture));
        string Name(FrameRatio ratio)
            => ratio switch {
                FrameRatio.Whole => DarkroomWords.Write(culture, "Frame.Whole"),
                FrameRatio.Proportion { Wide: 1, Tall: 1 } => DarkroomWords.Write(culture, "Frame.Square"),
                FrameRatio.Proportion { Wide: var wide, Tall: var tall } => DarkroomWords.Write(culture, "Frame.Ratio", ("wide", wide), ("tall", tall)),
                FrameRatio.Paper { Size.Name: var name } => DarkroomWords.Write(culture, "Views.PaperSize", ("sheet", name)),
            };
        System.Drawing.Size view = room.Picture.Frame.Map(static picture => picture.Camera.Pixels).IfNone(System.Drawing.Size.Empty);
        RenderSize chosen = room.Now.Size;
        Option<(double Density, UnitSystem Unit)> print = chosen is RenderSize.Fixed fixedSize ? fixedSize.Print : None;
        double aspect = frame.Ratio.AspectAt(view);
        IO<Unit> Choose(DarkroomState held, FrameRatio ratio)
            => (ratio, held.Now.Size) switch {
                (FrameRatio.Paper paper, _) => Sized(held, paper.RenderSize, culture),
                (_, RenderSize.Fixed current) => Sized(held, current with { Pixels = FrameRatio.Extent(current.Pixels.Width, ratio.AspectAt(view)) }, culture),
                (_, RenderSize.Viewport) => unitIO,
            }
                >> DarkroomState.Write(held.Document, draft => (held with { View = draft }).Tooled(Some<PictureTool>(frame with { Ratio = ratio })).View);
        Seq<Row<DarkroomState>> sizes = FrameRatio.Presets(aspect).Map<Row<DarkroomState>>(preset =>
            Row.Run<DarkroomState>(DarkroomWords.Write(culture, "Frame.Width", ("width", preset.Pixels.Width)), held => Sized(held, preset with { Print = print }, culture)) with {
                Emphasis = chosen is RenderSize.Fixed current && current.Pixels == preset.Pixels ? Emphasis.Primary : Emphasis.Standard,
            });
        Seq<Row<DarkroomState>> sheets = papers.Map<Row<DarkroomState>>(paper => Row.Run<DarkroomState>(Name(paper), held => Choose(held, paper)) with {
            Emphasis = frame.Ratio == paper && chosen == paper.RenderSize ? Emphasis.Primary : Emphasis.Standard,
        });
        Display<DarkroomState> MenuFor(string label, Seq<Row<DarkroomState>> choices)
            => Row.Show<DarkroomState>(label, _ => new View.Opening(
                new View.Layers(new View.Text(label)) { Style = new(StyleRole.Button), Spoken = Accessible.Derived with { Role = AccessRole.PopUpButton } },
                new Lazy<View>(() => new Menu<DarkroomState>(choices, state))) { Side = UnitPoint.Top });
        string size = chosen is RenderSize.Fixed selected
            ? DarkroomWords.Write(culture, "Frame.Width", ("width", selected.Pixels.Width))
            : DarkroomWords.Write(culture, "Frame.Size");
        return [
            Said(DarkroomWords.Write(culture, "Pill.Frame")),
            .. ratios.Map<Row<DarkroomState>>(ratio => Row.Run<DarkroomState>(Name(ratio), held => Choose(held, ratio)) with {
                Emphasis = ratio == frame.Ratio ? Emphasis.Primary : Emphasis.Standard,
            }),
            MenuFor(frame.Ratio is FrameRatio.Paper sheet ? Name(sheet) : DarkroomWords.Write(culture, "Frame.Paper"), sheets),
            MenuFor(size, Seq<Row<DarkroomState>>(Row.Run<DarkroomState>(DarkroomWords.Write(culture, "Frame.ViewportSize"),
                held => Sized(held, new RenderSize.Viewport(), culture)) with {
                Emphasis = chosen is RenderSize.Viewport ? Emphasis.Primary : Emphasis.Standard,
            }) + sizes + sheets),
            Row.Change<DarkroomState>(safe, held => held.Tooled(Some<PictureTool>(frame with { SafeFrames = !frame.SafeFrames }))) with {
                Emphasis = frame.SafeFrames ? Emphasis.Primary : Emphasis.Standard,
            },
            Done(culture),
        ];
    }

    private static IO<Unit> Sized(DarkroomState room, RenderSize size, CultureInfo culture)
        => unless(room.Now.Size == size, room.Chosen.Match(
            Some: entry => RenderQueue.Of(room.Document).Write(new Commit<RenderQueue>(
                DarkroomWords.Write(culture, "Undo.View.Size", ("view", entry.Label), ("size", size switch {
                    RenderSize.Fixed { Pixels: var pixels } => DarkroomWords.Write(culture, "Views.PixelSize", ("w", pixels.Width), ("h", pixels.Height)),
                    RenderSize.Viewport => DarkroomWords.Write(culture, "Frame.ViewportSize"),
                })),
                queue => queue.Replaced(entry with { Size = size }))),
            None: () => DarkroomState.Write(room.Document, view => view with { Size = Some(size) }))).As();

    private static Seq<Row<DarkroomState>> Changes(DarkroomState room, CultureInfo culture) {
        Option<NodaTime.Duration> total = room.Run.Time(room.Now);
        string All()
            => total.Map(span => DarkroomWords.Write(culture, "Pill.RenderAllButton", ("span", DarkroomWords.FormatSpan(span, culture))))
            .IfNone(() => DarkroomWords.Write(culture, "Pill.All"));
        string Patch(UnitRect area)
            => total.Map(span => DarkroomWords.Write(culture, "Pill.PatchButton",
                ("span", DarkroomWords.FormatSpan(span * (area.Low.X.Distance(area.High.X) * area.Low.Y.Distance(area.High.Y)), culture))))
            .IfNone(() => DarkroomWords.Write(culture, "Pill.Patch"));
        Option<(GradedFrame Frame, RenderRegion.Share Region)> patch =
            from frame in room.Picture.Frame
            where room.Now is { Size: RenderSize.Viewport, Overscan: 0d, Region: RenderRegion.Full }
                && !room.Picture.Changes.Global
                    && room.Picture.LiveCamera.Exists(camera => camera.Pixels.Width == frame.Extent.Width && camera.Pixels.Height == frame.Extent.Height)
            from area in RenderRegion.Around(frame.Camera, room.Picture.Changes.Bounds, padPixels: 0, minimumPixels: 1)
            select (frame, area);
        return [
            Said(DarkroomWords.Write(culture, "Pill.ChangesTitle", ("count", room.Picture.Changes.Count))),
            .. patch.Map<Row<DarkroomState>>(plan => Row.Run<DarkroomState>(Patch(plan.Region.Area), held =>
                RenderSettingsSource.Read(held.Document, settings => use(() => settings.SafeFrame)
                    .Bind(safe => IO.lift(plan.Region.Of(new System.Drawing.Size(plan.Frame.Extent.Width, plan.Frame.Extent.Height), safe))).Bracket())
                    .Bind(region => QueueRun.Act(held.Document, new RunAct.Patch(held.Now, region))))).ToSeq(),
            Row.Run<DarkroomState>(All(), static held => QueueRun.Act(held.Document, new RunAct.Now(held.Now with { Region = new RenderRegion.Full() }))),
            Row.Change<DarkroomState>(DarkroomWords.Write(culture, "Pill.Leave"), static held => held.Tooled(None)),
        ];
    }

    private static Display<DarkroomState> Said(string caption, Option<string> detail = default)
        => Row.Show<DarkroomState>(caption, _ => new View.Flex(PhysicalAxis.Horizontal, Seq<View>(new View.Text(caption) { Role = TypeRole.Body })
            + detail.Map<View>(static text => new View.Text(text) { Role = TypeRole.Note }).ToSeq()) { Gap = Gap.Inner });

    private static Update<DarkroomState> Done(CultureInfo culture) => Row.Change<DarkroomState>(DarkroomWords.Write(culture, "Pill.Done"), static room => room.Tooled(None));
}

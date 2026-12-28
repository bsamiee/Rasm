using System.Globalization;
using System.Numerics;
using Darkroom.Filmstrips;
using Darkroom.Grading.Masks;
using Darkroom.Grading;
using Darkroom.Lighting;
using Darkroom.Output.Proofs;
using Darkroom.Pictures;
using Darkroom.Queue.Planning;
using Darkroom.Queue.Runs;
using Darkroom.Queue;
using Rasm.Imaging.Effects;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Controls.Images;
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

namespace Darkroom;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class Overlays {
    internal static Func<string, Option<Icon>> IconFor { get; } =
        memoUnsafe(static (string name) => Icon.Embedded(typeof(Overlays).Assembly, name).ToOption());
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
                (StyleState.Chosen, s_pointed with { Strokes = Seq(new Stroke(PanelInterface.Inked(Fraction.Create(0.42f)))) }),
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

    // --- [OVERLAYS]

    public static Pane<Workspace> Tiles { get; } = Overlay(nameof(Tiles), new Place.Floating(UnitPoint.TopTrailing) { Region = Region.Active },
        static (workspace, state, session, theme) => Some(Rail(workspace, state.Format.Culture, session, theme))) with {
        Style = new(StyleRole.Flex),
        Tier = Tier.Strip,
        WhileHidden = true,
        Shown = static (_, session) => session.Panel != PanelState.Closed,
    };

    public static Pane<Workspace> Title { get; } = Overlay(nameof(Title), new Place.Floating(UnitPoint.Start) { Region = Region.Active },
        static (workspace, state, session, _) => ViewportNote(workspace, session, state.Format.Culture).Map<View>(static note => new View.Text(note))) with {
        Tier = Tier.Tag,
        Shown = static (workspace, session) => session.Panel != PanelState.Closed && !session.Hidden,
    };

    public static Pane<Workspace> Focus { get; } = Overlay(nameof(Focus), new Place.Floating(UnitPoint.Center) { Overlaps = true },
        static (workspace, _, session, theme) =>
            from proof in Proof(workspace, session)
            from target in session.Stage.Regions.Filter(static region => region.Window.IsNone).Choose(region =>
                workspace.Picture.Projected(region.Key, proof.Spot).Map(point => new Vector2(region.Frame.Left, region.Frame.Top)
                    + point.Vector * new Vector2(region.Frame.Width, region.Frame.Height))).Head
            let bounds = SKRect.Inflate(session.Stage.Bounds, -theme.Points(Gap.Float), -theme.Points(Gap.Float))
            where bounds.Contains(target.X, target.Y)
            select Lead(bounds, proof.Edge, proof.Frame, target, theme.Control / 2f)) with {
        Width = Sizing.Fill,
        Height = Sizing.Fill,
        Style = new(StyleRole.Flex),
        Shown = static (workspace, session) => session.Panel == PanelState.Docked && session.Tool == PanelInterface.Picture
            && !session.Hidden && workspace.CanPreview,
    };

    private static Option<(UnitPoint Edge, SKRect Frame, UnitPoint Spot)> Proof(Workspace workspace, SessionView session)
        => from control in session.Hover
           from effect in workspace.Stack.Effects.Find(effect => effect.On && EffectRows.ProofKey(effect) == control.Key)
           from panel in session.Stage.Panel
           from spot in effect.Kind.Scale == EffectScale.Fine ? Some(workspace.View.Spot)
               : workspace.Picture.Reaches.Find(effect.Id).Filter(static reach => reach.Peak > 0f).Map(static reach => reach.Place)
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
            BoxSizing = new BoxSizing(PanelInterface.Fixed(2f * radius), PanelInterface.Fixed(2f * radius)),
        }) { Align = UnitPoint.Center };
        return new View.Plotted(plane, StrokeOf(s_focusHalo), Ring(s_focusHalo), StrokeOf(s_focusLine), Ring(s_focusLine)) {
            Style = s_focus,
        }.Grown();
    }

    private static ViewStyle Traced(float width, ColorValue ink)
        => ViewStyle.Unpainted with { Shape = new Shape.Capsule(), Lengths = [(StyleLength.Stroke, new Metric.Points(width))], Strokes = Seq(new Stroke(ink)) };

    public static Pane<Workspace> Words { get; } = Overlay(nameof(Words), new Place.Floating(UnitPoint.Bottom) { Region = Region.Active },
        static (workspace, state, session, theme) => Some<View>(new View.Flex(PhysicalAxis.Horizontal,
            Pill(workspace, state, session, theme).Filter(row => row.Shown(workspace)).Map(row => row is Display<Workspace>
                ? new View.Layers(Form.Button(row, state)) { Align = UnitPoint.Center, Style = new(s_caption) }
                : Form.Button(row, state))) {
            Align = UnitPoint.Center, Wraps = true, Style = new(s_words) { Rules = s_buttons },
            Spoken = Accessible.Derived with { Role = AccessRole.Toolbar, Orientation = PhysicalAxis.Horizontal },
        })) with {
        Style = new(StyleRole.Flex),
        Tier = Tier.Strip,
        Shown = static (workspace, session) => session.Panel != PanelState.Closed && !session.Hidden
            && session.Tool != PanelInterface.Files && workspace.HasWordsPill(session)
            && (!workspace.RenderingPreview || session.Panel == PanelState.Collapsed
                || (session.Tool != PanelInterface.Picture && session.Tool != PanelInterface.Render)),
    };

    public static Pane<Workspace> Corner { get; } = Overlay(nameof(Corner), new Place.Floating(UnitPoint.BottomTrailing) { Region = Region.Active },
        static (workspace, state, session, _) => workspace.Picture.Frame.Map(_ => workspace.StackFor(session).Match<View>(
            Succ: stack => CornerPrint(workspace, stack, state.Format.Culture),
            Fail: error => GradeRefusal(workspace, error, state.Format.Culture)))) with {
        Width = s_cornerWidth,
        Height = s_cornerHeight,
        Tier = Tier.Card,
        Shown = static (workspace, session) => session.Panel == PanelState.Closed && workspace.Picture.Frame.IsSome,
    };

    public static Pane<Workspace> Files { get; } = Veiled(nameof(Files), ProofRows.Exploded,
        static (workspace, session) => !workspace.Walled && session.Tool == PanelInterface.Files && ProofRows.HasProof(workspace, session));

    public static Pane<Workspace> Wall { get; } = Veiled(nameof(Wall), QueueSession.Wall,
        static (workspace, _) => !workspace.View.PlacingCamera && workspace.Walled);

    private static Pane<Workspace> Veiled(string name, Group<Workspace> content, Func<Workspace, SessionView, bool> visible)
        => new(name, new Place.Floating(UnitPoint.Center) { Region = Region.Active, Overlaps = true }, content) {
            Width = Sizing.Fill, Height = Sizing.Fill, Style = s_backdrop, Tier = Tier.Card,
            Shown = (workspace, session) => session.Panel != PanelState.Closed && visible(workspace, session),
        };

    public static Pane<Workspace> Loupe { get; } = Overlay(nameof(Loupe), new Place.Pointer { Offset = new Metric.Points(18f) },
        static (workspace, state, session, _) => from frame in workspace.Picture.Frame
                                                 from center in session.Spot.Bind(workspace.Picture.Projected)
                                                 select workspace.StackFor(session).Match(
                                                     Succ: stack => Lens(workspace, session, frame, workspace.Shown(session, stack), center, state.Format.Culture),
                                                     Fail: error => GradeRefusal(workspace, error, state.Format.Culture))) with {
        Tier = Tier.Card,
        Width = s_lens,
        Height = s_lens,
        Shown = static (workspace, session) => workspace.View.Loupe && !workspace.Walled && !workspace.Walking && !session.Hidden && session.Panel != PanelState.Closed
            && session.Tool != PanelInterface.Files,
    };

    private static Pane<Workspace> Overlay(string name, Place place, Func<Workspace, Snapshot<Workspace>, SessionView, SolvedTheme, Option<View>> draw)
        => new(name, place, new Group<Workspace> {
            Content = (state, session, theme, _) => [new Display<Workspace>((workspace, _) => draw(workspace, state, session, theme)) { Key = new Key.Named(name) }],
        });

    // --- [PICTURES]

    internal static string CameraName(Workspace workspace, Option<QueuedRender> pointed = default)
        => (pointed || workspace.Chosen).Filter(static entry => entry.Name.IsSome || entry.View is not RenderView.Active)
            .Map(static entry => entry.Label).IfNone(() => workspace.Picture.LiveCameraName.IfNone(workspace.Now.Label));

    private static Option<string> ViewportNote(Workspace workspace, SessionView session, CultureInfo culture)
        => workspace.View switch {
            _ when session.Tool == PanelInterface.Picture && workspace.View.Held<PictureTool.Frame>().IsSome => workspace.Picture.Frame.Map(frame => {
                using RenderSettings settings = workspace.Document.RenderSettings;
                using SafeFrame safe = settings.SafeFrame;
                QueuedRender entry = workspace.Now;
                System.Drawing.Size view = workspace.Picture.LiveCamera.Map(static camera => camera.Pixels).IfNone(frame.Camera.Pixels);
                System.Drawing.Size pixels = entry.Size switch {
                    RenderSize.Fixed { Pixels: var fixedSize } => fixedSize,
                    RenderSize.Viewport => entry.Region.Of(view, safe).Map(static area => area.Size).IfFail(view),
                };
                (double density, UnitSystem unit) = entry.Size is RenderSize.Fixed fixedPrint
                    ? fixedPrint.Print.IfNone((settings.ImageDpi, settings.ImageUnitSystem))
                    : (settings.ImageDpi, settings.ImageUnitSystem);
                double scale = unit is UnitSystem.None or UnitSystem.Unset or UnitSystem.CustomUnits ? 0d : RhinoMath.UnitScale(UnitSystem.Inches, unit);
                return density is > 0d and < double.PositiveInfinity && scale is > 0d and < double.PositiveInfinity
                    ? Wording.Write(culture, "Frame.PrintTag", ("w", pixels.Width), ("h", pixels.Height),
                        ("printW", (pixels.Width * scale / density).ToString("0.0##", culture)),
                        ("printH", (pixels.Height * scale / density).ToString("0.0##", culture)),
                        ("unit", Localization.UnitSystemName(unit, capitalize: false, singular: true, abbreviate: true)), ("dpi", density))
                    : Wording.Write(culture, "Frame.Pixels", ("w", pixels.Width), ("h", pixels.Height));
            }),
            { Plain: true } => Some(Wording.Write(culture, "Picture.AsRhinoMadeIt")),
            _ when workspace.StoppedBanner => workspace.Picture.Stopped.Map(stopped => Wording.Write(culture,
                "Picture.StoppedElapsed", ("span", Wording.FormatSpan(stopped.State.Elapsed, culture)))),
            _ when workspace.Run.Running && workspace.Now is { Frames: > 1 } current => workspace.Run.TakeOf(current.Id)
                .Map(take => Wording.Write(culture, "Run.RowFrame", ("current", int.Min(take.Frames.Count + 1, current.Frames)), ("total", current.Frames))),
            _ when ModelReference(workspace, session) && workspace.View.Proof.IsNone => Some(Wording.Write(culture, "Strip.Model")),
            _ when SceneLighting.HasOlderPicture(workspace) => Some(Wording.Write(culture, "SceneLight.RenderEarlier")),
            _ => None,
        };

    private static bool ModelReference(Workspace workspace, SessionView session)
        => session.Tool == PanelInterface.Picture && workspace.ShowingModel && workspace.View.Tool.IsNone;

    private static View.Text GradeRefusal(Workspace workspace, Error error, CultureInfo culture)
        => new(Wording.Refusal(error, RhinoQuantities.Of(workspace.Document), culture)) {
            Role = TypeRole.Note,
            Style = new(StyleRole.Caption) { States = [StyleState.Refused] },
        };

    private static View.Layers CornerPrint(Workspace workspace, EffectChain stack, CultureInfo culture) {
        string caption = CameraName(workspace);
        string help = Wording.Write(culture, "Corner.Hint");
        Seq<View> words = [
            new View.Text(caption) { Style = new(StyleRole.OverlayCaption), MaxLines = 1 },
            .. Conversions.Present(!workspace.Picture.Changes.IsEmpty,
                (View)new View.Text(Wording.Write(culture, "Picture.ChangesSince", ("count", workspace.Picture.Changes.Count))) {
                    Style = new(StyleRole.OverlayCaption), Role = TypeRole.Note,
                }).ToSeq(),
        ];
        return new View.Layers(
            new LivePicture(RenderPicture.Thumbnail(workspace, stack)).Grown(),
            new View.Flex(PhysicalAxis.Vertical, words) { Align = UnitPoint.Bottom }.Grown()) {
            Behavior = Behavior.None with {
                Help = new View.Text(help),
                Part = new Part.Press(static _ => unitIO) {
                    Held = Some<Func<bool, IO<Unit>>>(held => Workspace.Write(workspace.Document, view => view with { CornerHeld = held })),
                    Activated = Some<Func<SKRect, IO<Unit>>>(_ => FinishingPanel.Interface.Show(workspace.Document, expand: true).Map(static _ => unit)),
                },
            },
            Spoken = Accessible.Derived with { Role = AccessRole.Button, Label = caption, Help = help },
            BoxSizing = new BoxSizing(s_cornerWidth, s_cornerHeight),
        };
    }

    private static View Lens(Workspace workspace, SessionView session, GradedFrame frame, PictureKind kind, UnitPoint center, CultureInfo culture)
        => workspace.View.ViewportComparison.IsSome || workspace.View.CornerHeld || (session.Tool == PanelInterface.Views && workspace.View.ShowViewport)
            || (session.Tool == PanelInterface.Picture && !workspace.View.Plain && ((workspace.ShowingModel && workspace.View.Tool.IsNone)
                || workspace.View.Proof.Exists(static proof => proof is PicturePreview.Layer { Mode: LayerProof.Difference })
                || workspace.View.Tool.Exists(static tool => tool is PictureTool.Strip or PictureTool.Part or PictureTool.Vary)))
            || kind is PictureKind.Keyed { Against: CompareSide.Model } or PictureKind.Film or PictureKind.ModelCapture
            ? new View.Text(Wording.Write(culture, "Rail.LoupeSingle")) { Role = TypeRole.Body, Style = new(StyleRole.Caption) }
            : Magnified(workspace, frame, kind, center);

    private static View.Layers Magnified(Workspace workspace, GradedFrame frame, PictureKind kind, UnitPoint center) {
        Vector2 at = frame.Extent.Point(center.Vector);
        SKPointI pixel = new(int.Min(frame.Extent.Width - 1, (int)at.X), int.Min(frame.Extent.Height - 1, (int)at.Y));
        return new View.Layers(new LivePicture(new ItemPicture.Live((frame, workspace.Picture.Revision, workspace.Picture.RegisteredPrevious, kind, pixel),
            _ => RenderPicture.Loupe(workspace, frame, kind, center))) {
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

    private static View Rail(Workspace workspace, CultureInfo culture, SessionView session, SolvedTheme theme) {
        View bare = Button("Bare", Wording.Write(culture, session.Hidden ? "Rail.ShowControls" : "Rail.Bare"), Some(ToggleBare(workspace.Document)), []) with {
            Style = new(s_restore) { Rules = s_buttons },
        };
        bool grading = workspace.Picture.Frame.IsSome && !workspace.RenderingPreview && !workspace.Run.InProgress;
        View Tool<TTool>(string icon, string label, TTool tool, bool docked = false) where TTool : PictureTool
            => Button(icon, Wording.Write(culture, label),
                workspace.Picture.Frame.Filter(_ => grading && (!docked || !workspace.Walking))
                    .Map(_ => FinishingPanel.Interface.Show(workspace.Document, expand: docked).Bind(shown =>
                        Workspace.Write(workspace.Document, view => OpenTool(workspace with { View = view }, tool))
                        >> shown.Session.Show(static state => state with { Layout = state.Layout with { Tool = PanelInterface.Picture }, Hidden = false }))),
                workspace.View.Held<TTool>().IsSome ? [StyleState.Chosen] : [],
                help: (workspace.Picture.Frame.IsNone, grading, docked && workspace.Walking) switch {
                    (true, _, _) => Some(Wording.Write(culture, "Rail.NeedsPicture")),
                    (_, false, _) => Some(Wording.Write(culture, "Rail.AfterRender")),
                    (_, _, true) => Some(Wording.Write(culture, "Pill.Back")),
                    _ => None,
                });
        Seq<View> tools = [
            Tool("Light", "Rail.Light", new PictureTool.Light()),
            Tool("Compare", "Rail.Compare", new PictureTool.Compare(new FrameKey.Line(new UnitLine(UnitPoint.Bottom, UnitPoint.Top)), new CompareSide.Plain())),
            Tool("Levels", "Rail.Stops", new PictureTool.Stops()),
            Tool("Layers", "Rail.Layers", new PictureTool.Layers(), docked: true),
            Tool("Frame", "Rail.Frame", new PictureTool.Frame(workspace.View.Region.IsSome ? new FrameRatio.Crop() : new FrameRatio.Whole())),
        ];
        float separation = theme.Points(Gap.Group);
        float length = (tools.Count + 2) * theme.Control + (tools.Count - 1) * theme.Points(Gap.Inner) + 2f * separation;
        float floatingHeight = session.Stage.Active.Map(static region => region.Frame.Height).IfNone(session.Stage.Bounds.Height);
        PhysicalAxis axis = floatingHeight < length + 2f * theme.Points(Gap.Float) ? PhysicalAxis.Horizontal : PhysicalAxis.Vertical;
        Rasm.Skia.Interfaces.Operation<Workspace> render = RenderRows.Primary(workspace, culture);
        Seq<Command<Unit>> renderMenu = workspace.Picture.Frame.IsSome ? [
            Row.Run<Unit>(Wording.Write(culture, "Rail.Plain"),
                _ => Workspace.Write(workspace.Document, view => view with { Plain = !view.Plain, ModelReference = None })),
            Row.Run<Unit>(Wording.Write(culture, "Rail.Loupe"),
                _ => Workspace.Write(workspace.Document, view => view with { Loupe = !view.Loupe })),
        ] : [];
        return session.Hidden
            ? new View.Layers(bare) {
                Align = UnitPoint.BottomTrailing,
                BoxSizing = new BoxSizing(axis.Map(horizontal: PanelInterface.Fixed(length), vertical: Sizing.Content),
                    axis.Map(horizontal: Sizing.Content, vertical: PanelInterface.Fixed(length))),
            }
            : new View.Flex(axis,
            Button("Render", render.Name.IfNone(() => Wording.Write(culture, "Picture.RenderEmpty")),
                render.Shown(workspace) ? render.Effect(workspace).ToOption() : None, workspace.Run.InProgress || workspace.RenderingPreview
                    ? [StyleState.Chosen] : [], renderMenu),
            new View.Flex(axis, tools) { Gap = Gap.Inner },
            ModelReference(workspace, session)
                ? Button("Picture", Wording.Write(culture, "Rail.ReturnPicture"), Some(Workspace.Write(workspace.Document,
                    static view => view with { ModelReference = None })), [])
                : bare) {
                Style = new(StyleRole.Flex) { Rules = new([(StyleRole.Flex, new ViewStyle { Lengths = [(StyleLength.Gap, new Metric.Points(separation))] })]) },
                Spoken = Accessible.Derived with { Role = AccessRole.Toolbar, Orientation = axis },
            };
    }

    internal static WorkspaceView OpenTool<TTool>(Workspace workspace, TTool tool) where TTool : PictureTool
        => (workspace.Walled ? workspace.ShutWall() : workspace).Tooled(workspace.View.Held<TTool>().IsSome ? None : Some<PictureTool>(tool)).View;

    private static IO<Unit> ToggleBare(RhinoDoc doc) => FinishingPanel.Interface.Show(doc).Bind(static shown => shown.Session.Show(static state => state with { Hidden = !state.Hidden }));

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

    private static Seq<Row<Workspace>> Pill(Workspace workspace, Snapshot<Workspace> state, SessionView session, SolvedTheme theme) {
        CultureInfo culture = state.Format.Culture;
        return workspace.View.ViewportComparison.Map(styles => ComparisonStrip.Rows(workspace, styles, state, theme.Motion))
            .IfNone(() => (workspace.Walking, workspace.StoppedBanner) switch {
                (true, _) => [
                    Said(Wording.Write(culture, "Pill.WalkedAway")),
                    ViewRows.AddView with { Name = Wording.Write(culture, "Pill.AddView") },
                    Row.Run<Workspace>(Wording.Write(culture, "Pill.Back"), static held => held.Picture.Approach(held.Document)),
                ],
                (false, true) => [
                    Said(Wording.Write(culture, "Pill.Stopped"), Wording.Write(culture, "Pill.StoppedHint")),
                    Row.Run<Workspace>(Wording.Write(culture, "Pill.Continue"), static held => QueueRun.Act(held.Document, new RunAct.Now(held.Now))),
                    new Rasm.Skia.Interfaces.Operation<Workspace>(held => held.Picture.Frame.ToFin(Fault.Of(RhinoReason.Missing, nameof(PictureReading.Frame)))
                        .Map(frame => RenderRows.Keep(held, frame, culture))) { Name = Wording.Write(culture, "Pill.Keep") },
                ],
                (false, false) => workspace.View.Tool.Filter(_ => session.Tool == PanelInterface.Picture && workspace.Picture.Active.IsNone).Bind(tool => tool switch {
                    PictureTool.Changes => Some(RenderRows.Changes(workspace, culture)),
                    PictureTool.Strip strip => Some(ComparisonStrip.Rows(workspace, strip.Bands, state, theme)),
                    PictureTool.Part mask => workspace.Stack.Find(mask.Effect).Map(effect => MaskTool.Rows(workspace, mask, effect)),
                    PictureTool.Vary vary => workspace.Stack.Find(vary.Effect).Map(effect => VariationTool.Rows(workspace, vary, effect)),
                    PictureTool.HuePick pick => Some(Seq<Row<Workspace>>(Said(Wording.Write(culture, "Picture.PickHue"),
                        workspace.Stack.Find(pick.Effect).Map(static effect => effect.Kind.Name)), Done(culture))),
                    PictureTool.Compare compare => Some(CompareControls.Rows(workspace, compare, state)),
                    PictureTool.Frame frame => Some(FrameControls.Rows(workspace, frame, state)),
                    PictureTool.Light or PictureTool.Stops or PictureTool.Layers => None,
                }).IfNone(() => RenderRows.ActiveRender(workspace, culture)),
            });
    }

    internal static Display<Workspace> Said(string caption, Option<string> detail = default)
        => Row.Show<Workspace>(caption, _ => new View.Flex(PhysicalAxis.Horizontal, Seq<View>(new View.Text(caption) { Role = TypeRole.Body, MaxLines = 1 })
            + detail.Map<View>(static text => new View.Text(text) { Role = TypeRole.Body, Style = new(StyleRole.Caption), MaxLines = 1 }).ToSeq()) {
            Align = UnitPoint.Center, Gap = Gap.Inset,
        });

    internal static Display<Workspace> MenuFor(Key key, string label, Seq<Row<Workspace>> choices, Snapshot<Workspace> state,
        Option<string> detail = default)
        => Row.Show<Workspace>(key.Identifier, _ => new View.Opening(
            new View.Flex(PhysicalAxis.Horizontal, [
                new View.Text(label) { Role = TypeRole.Label, MaxLines = 1 },
                .. detail.Map<View>(static note => new View.Text(note) { Role = TypeRole.Body, Style = new(StyleRole.Caption), MaxLines = 1 }).ToSeq(),
                new View.Layers {
                    Style = new(StyleRole.Chevron) { Transform = SKMatrix.CreateRotationDegrees(90f) },
                    BoxSizing = new BoxSizing(PanelInterface.Fixed(10f), PanelInterface.Fixed(10f)),
                },
            ]) {
                Style = new(StyleRole.Button), Align = UnitPoint.Center, Gap = Gap.Inner,
                Spoken = Accessible.Derived with { Role = AccessRole.PopUpButton, Label = label },
            },
            new Lazy<View>(() => new Menu<Workspace>(choices, state))) {
            Side = UnitPoint.Top,
            Spoken = Accessible.Derived with { Role = AccessRole.PopUpButton, Label = label },
        });

    internal static Update<Workspace> Done(CultureInfo culture) => Row.Change<Workspace>(Wording.Write(culture, "Pill.Done"), static workspace => workspace.Tooled(None));
}

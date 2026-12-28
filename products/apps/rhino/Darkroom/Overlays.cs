using System.ComponentModel;
using System.Globalization;
using System.Numerics;
using Darkroom.Filmstrips;
using Darkroom.Grading;
using Darkroom.Grading.Masks;
using Darkroom.Output.Proofs;
using Darkroom.Pictures;
using Darkroom.Queue;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Imaging.Effects;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.Skia;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Figures;
using Rasm.Skia.Input;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Panels;
using Rasm.Skia.Sessions;
using Rasm.Skia.Styling;
using Rhino;
using Rhino.Render;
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

    private static readonly ElementStyle s_focus = new(StyleRole.Flex) {
        Rules = new([
            (s_focusHalo, Traced(3f, Black with { Alpha = Fraction.Create(0.51f) })),
            (s_focusLine, Traced(1.1f, White)),
        ]),
    };
    private static readonly ElementStyle s_backdrop = new(s_veil) {
        Rules = new([(s_veil, new ViewStyle {
            Backdrop = new Backdrop.Blur(new StyleLength(40f)) { Saturation = 1.3d },
            Fills = Seq<Paint>(new ColorValue.Ground { Alpha = Fraction.Create(0.8f) }),
            Lengths = [(LengthProperty.Inset, new StyleLength(34f))],
        })]),
    };
    private static readonly ColorValue s_ink = new ColorValue.Ink(Ink.Strong);
    private static readonly ViewStyle s_pointed = new() {
        Fills = Seq<Paint>(new ColorValue.Ground { Alpha = Fraction.Create(0.83f) }),
        Opacity = Fraction.MaxValue,
    };
    private static readonly ViewStyle s_focused = new() { Strokes = Seq(new Stroke(s_ink)) };
    internal static Backdrop.Blur Glass { get; } = new(Gap.Group);
    internal static ViewStyle Frost { get; } = ViewStyle.Unpainted with {
        Backdrop = Glass,
        Fills = Seq<Paint>(new ColorValue.Ground()),
        Text = s_ink,
    };
    private static readonly ViewStyle s_active = ViewStyle.Contrasting(s_ink);
    private static readonly ViewStyle s_action = ViewStyle.Unpainted with {
        Text = StripInk,
        Lengths = [(LengthProperty.Radius, Gap.Cell), (LengthProperty.Extent, new StyleLength { Controls = 1f }), (LengthProperty.Inset, Gap.Inset)],
    };
    private static readonly StyleSheet s_buttons = new([
        (s_tile, ViewStyle.Unpainted with {
            Fills = Seq<Paint>(new ColorValue.Ground { Alpha = Fraction.Create(0.575f) }),
            Text = s_ink,
            Lengths = [(LengthProperty.Radius, new StyleLength(4f)), (LengthProperty.Stroke, new StyleLength(1f))],
            States = [
                (StyleState.Hovered, s_pointed),
                (StyleState.Pressed, new ViewStyle { Fills = Seq<Paint>(new ColorValue.Ground()) }),
                (StyleState.Chosen, s_pointed with { Strokes = Seq(new Stroke(PanelInterface.Inked(Fraction.Create(0.42f)))) }),
                (StyleState.Focused, s_focused),
            ],
        }),
        (s_restore, new ViewStyle {
            Opacity = Fraction.Create(0.68f),
            States = [(StyleState.Hovered, s_pointed), (StyleState.Focused, s_focused with { Opacity = Fraction.MaxValue })],
        }),
        (s_words, Frost with {
            Lengths = [(LengthProperty.Gap, Gap.Cell), (LengthProperty.Inset, Gap.Inner), (LengthProperty.Radius, Gap.Inset)],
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
    private static readonly BoxSizing s_corner = new(PanelInterface.Fixed(150f), PanelInterface.Fixed(102f));
    private const float LensSide = 165f;
    private static readonly BoxSizing s_lens = new(PanelInterface.Fixed(LensSide), PanelInterface.Fixed(LensSide));

    // --- [OVERLAYS]

    public static Pane<Workspace> Tiles { get; } = new(nameof(Tiles), new Place.Floating(UnitPoint.TopTrailing) { Region = Region.Active },
        static (workspace, state, session, theme) => Some(Rail(workspace, state.Format.Culture, session, theme))) {
        Style = StyleRole.Flex,
        Tier = Tier.Strip,
        WhileHidden = true,
        Shown = static (_, session) => session.Panel != PanelState.Closed,
    };

    public static Pane<Workspace> Title { get; } = new(nameof(Title), new Place.Floating(UnitPoint.Start) { Region = Region.Active },
        static (workspace, state, session, _) => ViewportNote(workspace, session, state.Format.Culture).Map<View>(static note => new View.Text(note))) {
        Tier = Tier.Tag,
        Shown = static (workspace, session) => session.Panel != PanelState.Closed && !session.Hidden,
    };

    public static Pane<Workspace> Focus { get; } = new(nameof(Focus), new Place.Floating(UnitPoint.Center) { Overlaps = true },
        static (workspace, _, session, theme) =>
            from proof in Proof(workspace, session)
            from staged in Staged(workspace, theme, session.Stage.Bounds, session.Stage.Regions.Filter(static region => region.Window.IsNone), proof.Spot)
            select Lead(staged.Bounds, proof.Edge, proof.Frame, staged.At, theme.Control / 2f)) {
        Width = Sizing.Fill,
        Height = Sizing.Fill,
        Style = StyleRole.Flex,
        Shown = static (workspace, session) => session.Panel == PanelState.Docked && session.Tool == PanelInterface.Picture
            && !session.Hidden && workspace.CanPreview,
    };

    private static Option<(UnitPoint Edge, SKRect Frame, UnitPoint Spot)> Proof(Workspace workspace, SessionView session)
        => from control in session.Hover
           from effect in workspace.Stack.Effects.Find(effect => effect.On && EffectRows.ProofKey(effect) == control.Key)
           from panel in session.Stage.Panel
           from spot in effect.Kind.Fine ? Some(workspace.View.Spot) : workspace.Picture.Reached(effect.Id)
           select (panel.Edge, control.Frame, spot);

    [Description("Where a place of the picture stands in the first of these viewports that shows it")]
    private static Option<(SKRect Bounds, Vector2 At)> Staged(Workspace workspace, SolvedTheme theme, SKRect room, Seq<StageRegion> regions, UnitPoint place)
        => from at in regions.Choose(region => workspace.Picture.Projected(region.Key, place).Map(point => new Vector2(region.Frame.Left, region.Frame.Top)
               + point.Vector * new Vector2(region.Frame.Width, region.Frame.Height))).Head
           let bounds = SKRect.Inflate(room, -theme.Points(Gap.Float), -theme.Points(Gap.Float))
           where bounds.Contains(at.X, at.Y)
           select (bounds, at);

    private static Vector2 Shared(SKRect bounds, Vector2 point) => new((point.X - bounds.Left) / bounds.Width, (bounds.Bottom - point.Y) / bounds.Height);

    private static Positioned Ring(StyleRole role, SKRect bounds, Vector2 at, float radius) => new(Shared(bounds, at), new View.Layers {
        Style = role,
        Width = PanelInterface.Fixed(2f * radius), Height = PanelInterface.Fixed(2f * radius),
    }) { Align = UnitPoint.Center };

    private static View Lead(SKRect bounds, UnitPoint side, SKRect preview, Vector2 target, float radius) {
        Vector2 start = new Vector2(preview.Right, preview.Bottom) - side.Vector * new Vector2(preview.Width, preview.Height);
        Vector2 delta = target - start;
        float reach = delta.Length();
        Vector2 end = reach > radius ? target - delta * (radius / reach) : start;
        Vector2 run = side == UnitPoint.Top || side == UnitPoint.Bottom ? new(0f, end.Y - start.Y) : new(end.X - start.X, 0f);
        Figure.Path path = new(Seq(start, start + 0.36f * run, end - 0.36f * run, end).Map(point => Shared(bounds, point))) { Interpolation = Interpolation.Natural };
        Positioned StrokeOf(StyleRole role) => new View.Mark(path) { Style = role };
        return new View.Plotted(PlotPlane.Cartesian.Unit, StrokeOf(s_focusHalo), Ring(s_focusHalo, bounds, target, radius), StrokeOf(s_focusLine), Ring(s_focusLine, bounds, target, radius)) {
            Style = s_focus,
        }.Grown();
    }

    private static ViewStyle Traced(float width, ColorValue ink)
        => ViewStyle.Unpainted with { Shape = new Shape.Capsule(), Lengths = [(LengthProperty.Stroke, new StyleLength(width))], Strokes = Seq(new Stroke(ink)) };

    public static Pane<Workspace> Words { get; } = new(nameof(Words), new Place.Floating(UnitPoint.Bottom) { Region = Region.Active },
        static (workspace, state, session, theme) => Some<View>(new View.Flex(PhysicalAxis.Horizontal,
            Pill(workspace, state, session, theme).Filter(row => row.Shown(workspace)).Map(row => row is Display<Workspace>
                ? new View.Layers(row.Button(state)) { Align = UnitPoint.Center, Style = s_caption }
                : row.Button(state))) {
            Align = UnitPoint.Center, Wraps = true, Style = new(s_words) { Rules = s_buttons },
            Accessibility = new() { Role = AccessibilityRole.Toolbar, Orientation = PhysicalAxis.Horizontal },
        })) {
        Style = StyleRole.Flex,
        Tier = Tier.Strip,
        Shown = static (workspace, session) => session.Panel != PanelState.Closed && !session.Hidden
            && session.Tool != PanelInterface.Files && workspace.HasWordsPill(session)
            && (!workspace.RenderingPreview || session.Panel == PanelState.Collapsed
                || (session.Tool != PanelInterface.Picture && session.Tool != PanelInterface.Render)),
    };

    public static Pane<Workspace> Corner { get; } = new(nameof(Corner), new Place.Floating(UnitPoint.BottomTrailing) { Region = Region.Active },
        static (workspace, state, session, _) => workspace.Picture.Frame.Map(_ => workspace.StackFor(session).Match<View>(
            Succ: stack => CornerPrint(workspace, stack, state.Format.Culture),
            Fail: error => GradeRefusal(workspace, error, state.Format.Culture)))) {
        Width = s_corner.Width,
        Height = s_corner.Height,
        Tier = Tier.Card,
        Shown = static (workspace, session) => session.Panel == PanelState.Closed && workspace.Picture.Frame.IsSome,
    };

    public static Pane<Workspace> Files { get; } = Veiled(nameof(Files), ProofRows.Exploded,
        static (workspace, session) => !workspace.ShowsSheet && session.Tool == PanelInterface.Files && ProofRows.HasProof(workspace, session));

    public static Pane<Workspace> Sheet { get; } = Veiled(nameof(Sheet), new Group<Workspace>(),
        static (workspace, _) => !workspace.View.PlacingCamera && workspace.ShowsSheet) with {
        Groups = [],
        Composed = Some<Func<Snapshot<Workspace>, SessionView, SolvedTheme, Seq<Group<Workspace>>>>(static (snapshot, session, theme) => [QueueSession.Sheet(snapshot, session, theme)]),
    };

    private static Pane<Workspace> Veiled(string name, Group<Workspace> content, Func<Workspace, SessionView, bool> visible)
        => new(name, new Place.Floating(UnitPoint.Center) { Region = Region.Active, Overlaps = true }, content) {
            Width = Sizing.Fill, Height = Sizing.Fill, Style = s_backdrop, Tier = Tier.Card,
            Shown = (workspace, session) => session.Panel != PanelState.Closed && visible(workspace, session),
        };

    public static Pane<Workspace> Loupe { get; } = new(nameof(Loupe), new Place.Pointer { Offset = new StyleLength(18f) },
        static (workspace, state, session, _) => session.Spot.Bind(workspace.Picture.Projected).Bind(center => Lens(workspace, session, state, center))) {
        Tier = Tier.Card,
        Width = s_lens.Width,
        Height = s_lens.Height,
        Shown = Magnifies,
    };

    [Description("The loupe over the place that is held, while the pointer is on a control or a control is dragged")]
    public static Pane<Workspace> HeldLoupe { get; } = new(nameof(HeldLoupe), new Place.Floating(UnitPoint.Center) { Region = Region.Active, Overlaps = true },
        static (workspace, state, session, theme) =>
            from away in Conversions.Present(session.Spot.Bind(workspace.Picture.Projected).IsNone, unit)
            from region in session.Stage.Active
            from staged in Staged(workspace, theme, SKRect.Intersect(region.Frame, region.Window.IfNone(session.Stage.Bounds)), Seq(region), workspace.View.Spot)
            from lens in Lens(workspace, session, state, workspace.View.Spot)
            let apart = theme.Points(Gap.Group) + LensSide / 2f
            let right = staged.At.X + apart + LensSide / 2f <= staged.Bounds.Right
            let below = staged.At.Y + apart + LensSide / 2f <= staged.Bounds.Bottom
            select (View)new View.Plotted(PlotPlane.Cartesian.Unit,
                Ring(s_focusHalo, staged.Bounds, staged.At, theme.Control / 4f), Ring(s_focusLine, staged.Bounds, staged.At, theme.Control / 4f),
                new Positioned(Shared(staged.Bounds, staged.At + new Vector2(right ? apart : -apart, below ? apart : -apart)), new View.Layers(lens) { BoxSizing = s_lens }) { Align = UnitPoint.Center }) {
                Style = s_focus,
            }.Grown()) {
        Width = Sizing.Fill,
        Height = Sizing.Fill,
        Style = StyleRole.Flex,
        Shown = Magnifies,
    };

    private static bool Magnifies(Workspace workspace, SessionView session)
        => workspace.View.Loupe && !workspace.ShowsSheet && !workspace.Walking && !session.Hidden && session.Panel != PanelState.Closed && session.Tool != PanelInterface.Files;

    // --- [PICTURES]

    internal static string CameraName(Workspace workspace, Option<QueuedRender> pointed = default)
        => (pointed || workspace.Chosen).Filter(static entry => entry.Name.IsSome || entry.View != RenderView.Active)
            .Map(static entry => entry.Label).IfNone(() => workspace.Picture.LiveCameraName.IfNone(workspace.Now.Label));

    private static Option<string> ViewportNote(Workspace workspace, SessionView session, CultureInfo culture)
        => workspace.View switch {
            _ when session.Tool == PanelInterface.Picture && workspace.View.Held<PictureTool.Frame>().IsSome => workspace.Picture.Frame.Map(frame => {
                using RenderSettings settings = workspace.Document.RenderSettings;
                using SafeFrame safe = settings.SafeFrame;
                QueuedRender entry = workspace.Now;
                System.Drawing.Size view = workspace.Picture.LiveCamera.Map(static camera => camera.Pixels).IfNone(frame.Camera.Pixels);
                System.Drawing.Size pixels = entry.Size.Pixels.IfNone(() => entry.Region.Map(region => region.Of(view, safe).Map(static area => area.Size).IfFail(view)).IfNone(view));
                return Wording.PrintSize(pixels, Some(entry.Print.IfNone(() => PrintResolution.Of(settings))), culture);
            }),
            { Plain: true } => Some(Wording.Write(culture, "Picture.AsRhinoMadeIt")),
            _ when workspace.StoppedBanner => workspace.Picture.Stopped.Map(stopped => Wording.Write(culture,
                "Picture.StoppedElapsed", ("span", Wording.FormatSpan(stopped.State.Elapsed, culture)))),
            _ when workspace.Run.Running && workspace.Now is { Frames: > 1 } current => workspace.Run.JobOf(current.Id)
                .Map(job => Wording.Write(culture, "Run.RowFrame", ("current", int.Min(job.Job.Saved + 1, current.Frames)), ("total", current.Frames))),
            _ when session.Tool == PanelInterface.Picture && workspace.ShowsModel(session) => Some(Wording.Write(culture, "Strip.Model")),
            _ when SceneLighting.HasOlderPicture(workspace) => Some(Wording.Write(culture, "SceneLight.RenderEarlier")),
            _ => workspace.Chosen.Filter(_ => session.Tool == PanelInterface.Picture).Bind(entry => entry.Look.Bind(workspace.Looks.FindStack)
                .Map(look => Wording.Write(culture, "Picture.OwnLook", ("view", entry.Label), ("look", look.DisplayName(culture))))),
        };

    private static View.Text GradeRefusal(Workspace workspace, Error error, CultureInfo culture)
        => new(Wording.Refusal(error, RhinoQuantities.Of(workspace.Document), culture)) {
            Role = TypeRole.Note,
            Style = new(StyleRole.Caption) { States = [StyleState.Refused] },
        };

    private static View.Layers CornerPrint(Workspace workspace, EffectChain stack, CultureInfo culture) {
        string caption = CameraName(workspace);
        string help = Wording.Write(culture, "Corner.Hint");
        Seq<View> words = [
            new View.Text(caption) { Style = StyleRole.OverlayCaption, MaxLines = 1 },
            .. Conversions.Present(!workspace.Picture.Changes.IsEmpty,
                (View)new View.Text(Wording.Write(culture, "Picture.ChangesSince", ("count", workspace.Picture.Changes.Count))) {
                    Style = StyleRole.OverlayCaption, Role = TypeRole.Note,
                }).ToSeq(),
        ];
        return new View.Layers(
            new LivePicture(RenderPicture.Thumbnail(workspace, stack)).Grown(),
            new View.Flex(PhysicalAxis.Vertical, words) { Align = UnitPoint.Bottom }.Grown()) {
            Behavior = Behavior.None with {
                Help = new View.Text(help),
                Interaction = new Interaction.Press(static _ => unitIO) {
                    Held = Some<Func<bool, IO<Unit>>>(held => Workspace.Write(workspace.Document, view => view with { CornerHeld = held })),
                    Activated = Some<Func<SKRect, IO<Unit>>>(_ => FinishingPanel.Interface.Show(workspace.Document, expand: true).Map(static _ => unit)),
                },
            },
            Accessibility = new() { Role = AccessibilityRole.Button, Label = caption, Help = help },
            BoxSizing = s_corner,
        };
    }

    [Description("A place of the picture in its own pixels. Over a strip it shows the band a person points at, there or among the buttons")]
    private static Option<View> Lens(Workspace workspace, SessionView session, Snapshot<Workspace> state, UnitPoint center)
        => workspace.Picture.Frame.Map(frame => workspace.StackFor(session).Match<View>(
            Succ: stack => workspace.View.Held<PictureTool.Strip>().Filter(_ => session.Tool == PanelInterface.Picture).Match(
                    Some: strip => ComparisonStrip.Pointed(workspace, strip.Bands, state.Hovered).Map<PictureKind>(static shown => new PictureKind.Graded(shown)),
                    None: () => Some(workspace.Shown(session, stack)).Filter(kind => workspace.View.ViewportComparison.IsNone && !workspace.View.CornerHeld && !workspace.ShowsModel(session)
                        && kind is not PictureKind.Keyed { Against: CompareSide.Model }
                        && (session.Tool != PanelInterface.Picture || workspace.View.Plain
                            || !workspace.View.Proof.Exists(static proof => proof is PicturePreview.Layer { Mode: LayerProof.Difference }))))
                .Map<View>(kind => Magnified(workspace, frame, kind, center))
                .IfNone(() => new View.Text(Wording.Write(state.Format.Culture, "Rail.LoupeSingle")) { Role = TypeRole.Body, Style = StyleRole.Caption }),
            Fail: error => GradeRefusal(workspace, error, state.Format.Culture)));

    private static View.Layers Magnified(Workspace workspace, GradedFrame frame, PictureKind kind, UnitPoint center) {
        Vector2 at = frame.Extent.Point(center.Vector);
        SKPointI pixel = new(int.Min(frame.Extent.Width - 1, (int)at.X), int.Min(frame.Extent.Height - 1, (int)at.Y));
        return new View.Layers(new LivePicture(new ItemPicture.Live((frame, workspace.Picture.Revision, workspace.Picture.RegisteredPrevious, kind, pixel),
            _ => RenderPicture.Loupe(workspace, frame, kind, center))) {
            Rules = new ImageRules { Rendering = ImageRendering.CrispEdges },
        }.Grown()) {
            Style = new ElementStyle(StyleRole.Ring) {
                Rules = new([(StyleRole.Ring, ViewStyle.Empty with {
                Clips = true,
                Shape = new Shape.Capsule(),
                Strokes = Seq(new Stroke(s_ink)),
                Lengths = [(LengthProperty.Stroke, new StyleLength(1.5f))],
            })]),
            },
            BoxSizing = s_lens,
        };
    }

    // --- [TOOLS]

    internal sealed record RailTool(string Icon, Command<Workspace>.Run Row, Func<WorkspaceView, bool> Open);

    internal static RailTool Light { get; } = Opening("Light", "Rail.Light", static _ => new PictureTool.Light());
    private static RailTool Compare { get; } = Opening("Compare", "Rail.Compare",
        static _ => new PictureTool.Compare(new FrameKey.Line(new UnitLine(UnitPoint.Bottom, UnitPoint.Top)), new CompareSide.Plain()));
    internal static RailTool Levels { get; } = Opening("Levels", "Rail.Stops", static _ => new PictureTool.Stops());
    internal static RailTool Layers { get; } = Opening("Layers", "Rail.Layers", static _ => new PictureTool.Layers(), docked: true);
    private static RailTool Frame { get; } = Opening("Frame", "Rail.Frame",
        static workspace => new PictureTool.Frame(workspace.View.Region.IsSome ? new FrameRatio.Crop() : new FrameRatio.Whole()));

    private static RailTool Opening<TTool>(string icon, string label, Func<Workspace, TTool> tool, bool docked = false) where TTool : PictureTool {
        return new(icon, Row.Run<Workspace>(Wording.Write(LocalText.Culture, label), workspace =>
            from framed in Ready(workspace, workspace.Picture.Frame.IsSome, "Rail.NeedsPicture")
            from idle in Ready(workspace, !workspace.RenderingPreview && !workspace.Run.InProgress, "Rail.AfterRender")
            from standing in Ready(workspace, !workspace.Walking, "Picture.ReturnToCamera")
            select FinishingPanel.Interface.Show(workspace.Document, expand: docked).Bind(shown => workspace.Write(live => live.Toggled(tool(live)))
                >> shown.Arrange(static layout => layout with { Tool = PanelInterface.Picture })
                >> shown.Session.Show(static state => state with { Hidden = false }))).Styled(icon: IconFor(icon)), Open);

        static bool Open(WorkspaceView view) => view.Held<TTool>().IsSome;

        static Fin<Unit> Ready(Workspace workspace, bool ready, string refusal)
            => guard<Error>(ready || Open(workspace.View), () => Wording.Reason(LocalText.Culture, refusal)).ToFin();
    }

    [Description("How the picture is looked at and what opens over it, stated once for the keyboard, the search and a macro")]
    internal static Seq<Row<Workspace>> Commands => [
        Entry, Row.Of(static (Workspace workspace) => workspace.View.Plain).Styled(keys: Some<Shortcut>(new Shortcut.Held('\\') { Modifiers = KeyModifiers.None })),
        Row.Of(static (Workspace workspace) => workspace.View.Loupe).Styled(keys: Some<Shortcut>(new Shortcut.Held('z') { Modifiers = KeyModifiers.Option })),
        Row.Of<Workspace, Fraction>("Across", static workspace => Some(workspace.View.Spot.X), static (workspace, share) => At(workspace, new UnitPoint(share, workspace.View.Spot.Y))),
        Row.Of<Workspace, Fraction>("Down", static workspace => Some(workspace.View.Spot.Y), static (workspace, share) => At(workspace, new UnitPoint(workspace.View.Spot.X, share))),
        Row.Of(static (Workspace workspace) => workspace.View.Scope),
        Light.Row, Compare.Row, Levels.Row, Layers.Row, Frame.Row, .. Filmstrip.Commands, Done(LocalText.Culture) with { Shown = static workspace => workspace.View.Tool.IsSome },
    ];

    [Description("The view a person works on, so a macro can grade one view alone")]
    private static Field<Workspace, Option<Guid>> Entry
        => new Field<Workspace, Option<Guid>>(new Property<Workspace, Option<Guid>>(new Key.Named(nameof(QueuedRender.View)), Wording.Write(LocalText.Culture, "Picture.View"), static workspace => Some(workspace.View.Entry)) {
            Write = Some<Func<Workspace, Option<Guid>, Fin<Workspace>>>(static (workspace, entry) => workspace with {
                View = entry.Match(Some: id => workspace.View.At(id, 0, atFrame: false), None: () => workspace.View with { Entry = None }) with { Pinned = None },
            }),
            Domain = static workspace => new Domain<Option<Guid>>.Offered([None, .. workspace.Queue.Entries.Map(static entry => Some(entry.Id))]),
        }) {
            Face = static (workspace, held) => new Item<Option<Guid>>(held.Bind(id => workspace.Queue.Entries.Find(entry => entry.Id == id)).Map(static entry => entry.Label)
                .IfNone(static () => Wording.Write(LocalText.Culture, "Camera.Active"))),
        }.Styled(control: ControlKind.Menu);

    [Description("Moves the held place by a pixel, or with Shift by all the loupe shows")]
    internal static Seq<Row<Workspace>> Steps => Seq((ConsoleKey.LeftArrow, "Rail.StepLeft", -Vector2.UnitX), (ConsoleKey.RightArrow, "Rail.StepRight", Vector2.UnitX),
            (ConsoleKey.UpArrow, "Rail.StepUp", -Vector2.UnitY), (ConsoleKey.DownArrow, "Rail.StepDown", Vector2.UnitY))
        .Bind(static way => Seq((KeyModifiers.Option, 1), (KeyModifiers.Option | KeyModifiers.Shift, RenderPicture.LoupeSide)).Map<Row<Workspace>>(step =>
            Row.Change<Workspace>(Wording.Write(LocalText.Culture, way.Item2, ("count", step.Item2)), workspace => workspace.Picture.RequiredFrame.Map(frame =>
                At(workspace, UnitPoint.Clamped(workspace.View.Spot.Vector + step.Item2 * way.Item3 / new Vector2(frame.Extent.Width, frame.Extent.Height)))))
                .Styled(keys: Some<Shortcut>(new Shortcut.Pressed(way.Item1) { Modifiers = step.Item1 })) with { Shown = static workspace => workspace.View.Loupe }));

    internal static Workspace At(Workspace workspace, UnitPoint place) => workspace with { View = workspace.View with { Spot = place } };

    internal static CommandDefinition Command { get; } = new("DarkroomPicture", static run => run.Edit(Wording.Write(LocalText.Culture, "Command.Picture"),
        Workspace.Of(run.Document), static _ => [], Commands)) { Refusal = GradeCommands.Refused };

    // --- [RAIL]

    private static View Rail(Workspace workspace, CultureInfo culture, SessionView session, SolvedTheme theme) {
        View bare = Button("Bare", Wording.Write(culture, session.Hidden ? "Rail.ShowControls" : "Rail.Bare"), ToggleBare(workspace.Document)) with {
            Style = new(s_restore) { Rules = s_buttons },
        };
        Seq<View> tools = Seq(Light, Compare, Levels, Layers, Frame).Map<View>(tool =>
            Button(tool.Icon, tool.Row.Name.IfNone(tool.Icon), tool.Row.Effect(workspace), tool.Open(workspace.View)));
        float separation = theme.Points(Gap.Group);
        float length = (tools.Count + 2) * theme.Control + (tools.Count - 1) * theme.Points(Gap.Inner) + 2f * separation;
        float floatingHeight = session.Stage.Active.Map(static region => region.Frame.Height).IfNone(session.Stage.Bounds.Height);
        PhysicalAxis axis = floatingHeight < length + 2f * theme.Points(Gap.Float) ? PhysicalAxis.Horizontal : PhysicalAxis.Vertical;
        Command<Workspace>.Run render = RenderRows.Primary(workspace, culture);
        Seq<Command<Unit>> renderMenu = workspace.Picture.Frame.IsSome ? [
            Row.Run<Unit>(Wording.Write(culture, "Rail.Plain"),
                _ => Workspace.Write(workspace.Document, view => view with { Plain = !view.Plain, ModelReference = None })),
            Row.Run<Unit>(Wording.Write(culture, "Rail.Loupe"),
                _ => Workspace.Write(workspace.Document, view => view with { Loupe = !view.Loupe })),
        ] : [];
        return session.Hidden
            ? new View.Layers(bare) {
                Align = UnitPoint.BottomTrailing,
                Width = axis.Map(horizontal: PanelInterface.Fixed(length), vertical: Sizing.Content), Height = axis.Map(horizontal: Sizing.Content, vertical: PanelInterface.Fixed(length)),
            }
            : new View.Flex(axis,
            Button("Render", render.Name.IfNone(() => Wording.Write(culture, "Picture.RenderEmpty")),
                guard<Error>(render.Shown(workspace), () => Wording.Reason(culture, "Rail.AfterRender")).ToFin().Bind(_ => render.Effect(workspace)),
                workspace.Run.InProgress || workspace.RenderingPreview, renderMenu),
            new View.Flex(axis, tools) { Gap = Gap.Inner },
            session.Tool == PanelInterface.Picture && workspace.ShowsModel(session)
                ? Button("Picture", Wording.Write(culture, "Rail.ReturnPicture"), Workspace.Write(workspace.Document,
                    static view => view with { ModelReference = None }))
                : bare) {
                Gap = Gap.Group,
                Accessibility = new() { Role = AccessibilityRole.Toolbar, Orientation = axis },
            };
    }

    private static IO<Unit> ToggleBare(RhinoDoc doc) => FinishingPanel.Interface.Show(doc).Bind(static shown => shown.Session.Show(static state => state with { Hidden = !state.Hidden }));

    private static View.Layers Button(string symbol, string label, Fin<IO<Unit>> run, bool chosen = false, Seq<Command<Unit>> menu = default) {
        (Option<Interaction> press, AccessibilityProperties spoken) = run.Match<(Option<Interaction>, AccessibilityProperties)>(
            Succ: static work => (new Interaction.Press(_ => work), AccessibilityProperties.Empty),
            Fail: static error => (None, new AccessibilityProperties { Refused = error }));
        View.Layers tile = Buttons.Pressable([IconFor(symbol).Map<View>(static icon => new View.Glyph(icon)).IfNone(() => new View.Text(label))],
            press, spoken with { Label = label }, chosen ? [StyleState.Chosen] : [], s_tile);
        return tile with {
            Key = new Key.Named(symbol),
            Align = UnitPoint.Center,
            Width = new Sizing.Fixed(new StyleLength { Controls = 1f }),
            Height = new Sizing.Fixed(new StyleLength { Controls = 1f }),
            Style = tile.Style with { Rules = s_buttons },
            Behavior = tile.Behavior with { Menu = menu },
        };
    }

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
                    Row.Run<Workspace>(Wording.Write(culture, "Pill.Continue"), static held => RenderPreview.Render(held.Document, held.Now)),
                    new Command<Workspace>.Run(held => held.Picture.RequiredFrame.Map(frame => RenderRows.Keep(held, frame, culture))) { Name = Wording.Write(culture, "Pill.Keep") },
                ],
                (false, false) => workspace.View.Tool.Filter(_ => session.Tool == PanelInterface.Picture && workspace.Picture.Active.IsNone).Bind(tool => tool switch {
                    PictureTool.Changes => Some(RenderRows.Changes(workspace, culture)),
                    PictureTool.Strip strip => Some(ComparisonStrip.Rows(workspace, strip.Bands, state, theme)),
                    PictureTool.Part mask => workspace.Stack.Find(mask.Effect).Map(effect => MaskTool.Rows(workspace, mask, effect)),
                    PictureTool.Vary vary => workspace.Stack.Find(vary.Effect).Map(effect => VariationTool.Rows(workspace, vary, effect)),
                    PictureTool.HuePick pick => Some(Seq<Row<Workspace>>(Said(Wording.Write(culture, "Picture.PickHue"),
                        workspace.Stack.Find(pick.Effect).Map(static effect => effect.Kind.Name)), Done(culture))),
                    PictureTool.Compare compare => Some(compare.Rows(workspace, culture)),
                    PictureTool.Frame frame => Some(frame.Rows(workspace, culture)),
                    PictureTool.Light or PictureTool.Stops or PictureTool.Layers or PictureTool.Styles or PictureTool.Sheet or PictureTool.Results => None,
                }).IfNone(() => RenderRows.ActiveRender(workspace, culture)),
            });
    }

    internal static Display<Workspace> Said(string caption, Option<string> detail = default)
        => Row.Show<Workspace>(caption, _ => new View.Flex(PhysicalAxis.Horizontal, Seq<View>(new View.Text(caption) { Role = TypeRole.Body, MaxLines = 1 })
            + detail.Map<View>(static text => new View.Text(text) { Role = TypeRole.Body, Style = StyleRole.Caption, MaxLines = 1 }).ToSeq()) {
            Align = UnitPoint.Center, Gap = Gap.Inset,
        });

    internal static Group<Workspace> Folded(string key, string name, Seq<Row<Workspace>> rows)
        => new(rows) { Key = new Key.Named(key), Name = name, Folded = true, Shown = _ => !rows.IsEmpty };

    extension<TState>(Command<TState> command) where TState : notnull {
        internal Row<TState> Chosen(bool chosen) => command with { Emphasis = chosen ? Emphasis.Primary : Emphasis.Standard };
    }

    internal static Command<Workspace>.Change Done(CultureInfo culture) => Row.Change<Workspace>(Wording.Write(culture, "Pill.Done"), static workspace => workspace.Tooled(None));
}

using Darkroom.Interface.Files;
using Darkroom.Interface.Views;
using Darkroom.Interface.Filmstrips;
using Darkroom.Interface.Grading;
using Darkroom.Interface.Lighting;
using Darkroom.Interface.Picture;
using Darkroom.Output;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.PlugIns;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.UI.Notices;
using Rasm.RhinoCommon.UI.Views;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Widgets.Hosts;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Editing;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Mounting;
using Rasm.Skia.Parts;
using Rasm.Skia.Styling;
using Rasm.Skia;
using Rasm.Storage.Files;
using Rhino;
using SkiaSharp;
using System.Globalization;
using System.Runtime.InteropServices;
using UnitsNet;
using Wacton.Unicolour;

namespace Darkroom.Interface;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class DarkroomInterface {
    private static readonly PlugInReference.Named s_materials = new("MaterialStudio");
    private static readonly StyleRole s_search = new();
    private static readonly StyleRole s_render = new(StyleRole.Button);
    private static readonly StyleSheet s_dock = Rules(Inked(Fraction.MaxValue));
    private static readonly StyleSheet s_tintedDock = Rules(new ColorValue.Hue(PaletteHue.Accent));

    internal static TimingCurve.Eased Move { get; } = new(NodaTime.Duration.FromMilliseconds(460), Easing.Validated(0.22d, 0.8d, 0.24d, 1d).ThrowIfFail());

    internal static Key Picture { get; } = new Key.Named(nameof(Picture));
    internal static Key Render { get; } = new Key.Named(nameof(Render));
    internal static Key Views { get; } = new Key.Named(nameof(Views));
    internal static Key Files { get; } = new Key.Named(nameof(Files));

    internal static Key KeyOf(Guid id) => new Key.Named(id.ToString("D"));

    internal static Fin<Guid> IdOf(Key key) => key is Key.Named { Name: var name } && Guid.TryParseExact(name, "D", out Guid id) ? id : Fault.Of(DarkroomReason.Missing, key);

    private static IO<Unit> OpenMaterials(RhinoDoc document, CultureInfo culture)
        => IO.lift(static () => InstalledPlugIns.Identity(s_materials).ToOption()).OnMainThread.Bind(plugIn => plugIn.Match(
            Some: id => InstalledPlugIns.Load(id, new())
                .Bind(_ => CommandInvocation.Execute(document, s_materials.Name))
                .Bind(static result => IO.lift(result.ToFin(s_materials))),
            None: () => Contents.ShowMaterials(document)
                >> Notify(document, DarkroomWords.Write(culture, "Picture.InstallMaterials", ("package", s_materials.Name)))));

    internal static IO<Unit> InspectMaterials(RhinoDoc document, Seq<Guid> ids, CultureInfo culture)
        => IO.lift(() => ids.Filter(id => document.RenderMaterials.Find(id) is not null).Strict()).OnMainThread.Bind(found => found switch {
            [] => Notify(document, DarkroomWords.Write(culture, "Part.MissingMaterials")),
            _ => Contents.ShowMaterials(document, found),
        });

    private static IO<Unit> Notify(RhinoDoc document, string message)
        => new Notice.Toast(document, new ViewportSet.One(new ViewportTarget.Active()), message).Show().Map(unit);

    internal static Arrangement.Sheets Sheets { get; } = new(
        new SKMatrix(0.86f, -0.60f, 0f, 0.19f, 0.36f, 0f, 0.02f, -0.06f, 1f),
        new Metric.Points(470f),
        Factor.Unit,
        new Limits(Some<Metric>(new Metric.Points(36f)), Some<Metric>(new Metric.Points(94f)))) {
        Callout = Side.Far,
    };

    internal static Arrangement.Gallery Gallery { get; } = new() {
        Tile = new Sizing.Share(Fraction.Half), Spacing = new Metric.Points(4f),
        RowHeight = Some<Func<int, Metric>>(static span => new Metric.Points(span is 1 ? 55f : 92f)),
    };

    internal static Rasm.Skia.Interfaces.Operation<DarkroomState> Find { get; } = Row.Run<DarkroomState>(DarkroomWords.Write(LocalText.Culture, "Picture.Search"),
        static room => DarkroomPanel.Interface.Show(room.Document, expand: true).Bind(static shown => shown.Session.Show(static session => {
            SessionLayout look = session.Layout with { Tool = Picture };
            return session with {
                Layout = look with { Queries = look.Queries.TryAdd(look.Query, "") },
                Hidden = false,
                Focused = look.Query,
            };
        }))) with {
        Keys = Some<Shortcut>(new Shortcut.Pressed('k') { Modifiers = KeyModifiers.Primary | KeyModifiers.Option }),
        Shown = static room => !room.RenderingPreview && room.View.Naming.IsNone,
    };

    public static Interface<DarkroomState> Definition { get; } = new(
        new Tool<DarkroomState>(DarkroomWords.Write(LocalText.Culture, "Files.Layer.Render"), RenderRows.Render) {
            Key = Render,
        },
        new Tool<DarkroomState>(DarkroomWords.Write(LocalText.Culture, "Picture.Look"), EffectGallery.Groups) {
            Key = Picture,
        },
        new Tool<DarkroomState>(DarkroomWords.Write(LocalText.Culture, "Views.CountTitle"), QueuePlanning.Groups) {
            Key = Views, Actions = [ViewRows.Settings],
        },
        new Tool<DarkroomState>(DarkroomWords.Write(LocalText.Culture, "Files.Title"), FileRows.Groups) {
            Key = Files, Actions = [FileRows.Export, FileRows.Marked],
        }) {
        Start = Some(Picture),
        Panel = Some(Panel),
        Panes = [
            DarkroomPanes.Files, DarkroomPanes.Wall, DarkroomPanes.Tiles, DarkroomPanes.Title,
            DarkroomPanes.Words, DarkroomPanes.Corner, DarkroomPanes.Loupe, Filmstrip.Pane, DarkroomPanes.Focus,
        ],
        Switcher = new Arrangement.Tabs(),
        SearchArrangement = Some<Arrangement>(Gallery),
        Messages = DarkroomWords.Catalog,
        Commands = [
            Find,
            Row.Of(static (DarkroomState room) => room.View.Plain) with { Keys = Some<Shortcut>(new Shortcut.Held('\\') { Modifiers = KeyModifiers.None }) },
            Row.Of(static (DarkroomState room) => room.View.Loupe) with { Keys = Some<Shortcut>(new Shortcut.Held('z') { Modifiers = KeyModifiers.Option }) },
        ],
        Hide = Some<Shortcut>(new Shortcut.Pressed('/') { Modifiers = KeyModifiers.None }),
        Cancel = static (room, session, unhide) => room.Cancelled(session, unhide, change => DarkroomState.Write(room.Document, change)),
        Dropped = Some<Func<DarkroomState, Seq<FileSystemInfo>, Fin<IO<Unit>>>>(static (room, files) =>
            files.Traverse(static file => FilePath.From(file.FullName)).As().Bind(room.Taking)),
        Theme = static host => host with {
            Rules = host.Rules.Combine(StyleSheet.Hueless).Combine(s_dock),
            Metrics = host.Metrics with { Control = 30f, Stated = [(Gap.Row, 0f), (Gap.Inner, 3f), (Gap.Group, 10f), (Gap.Float, 8f), (Gap.Inset, 6f)] },
            TypeScale = host.TypeScale with {
                Stated = host.TypeScale.Stated
                    .AddOrUpdate(TypeRole.Title, new TypeStyle(4, (int)SKFontStyleWeight.Normal, Ink.Strong))
                    .AddOrUpdate(TypeRole.Heading, TypeRole.Heading.Default with { Weight = (int)SKFontStyleWeight.Medium })
                    .AddOrUpdate(TypeRole.Figure, TypeRole.Figure.Default with { Step = 11, Weight = (int)SKFontStyleWeight.ExtraLight }),
            },
            Rounding = host.Rounding with { Share = 0.1f, Most = new Metric.Points(3f) },
            Timing = host.Timing with {
                Tone = new TimingCurve.Eased(NodaTime.Duration.FromMilliseconds(160), Move.Easing),
                Move = Move,
            },
            Tiers = host.Tiers.Map((tier, style) => tier == Tier.Strip || tier == Tier.Tag || tier == Tier.Card
                ? style with {
                    Backdrop = DarkroomPanes.Glass,
                    Surface = Some(new Unicolour(ColourSpace.Rgb, 24d / byte.MaxValue)),
                    LightSurface = Some(new Unicolour(ColourSpace.Rgb, 252d / byte.MaxValue)),
                    LightOpacity = Fraction.Create(0.62f),
                    Most = Fraction.Create(0.8f),
                    Least = Fraction.Create(0.42f),
                }
                : tier == Tier.Panel ? style with { AccentFloor = host.Palette.Dark ? 8.5d : 4.6d } : style),
        },
    };

    // --- [PANEL]

    private static View Panel(SessionView session, Tool<DarkroomState> page, Option<View> tabs, Option<TextField> search, Form<DarkroomState> form) {
        SKSize size = session.Stage.Panel.Map(static panel => panel.Frame.Size).IfNone(session.Stage.Bounds.Size);
        CultureInfo culture = form.State.Format.Culture;
        bool look = page.Key == Picture;
        bool finding = search.Exists(static entry => entry.Value.Value.IsSome);
        Option<Angle> accent = form.State.Targets.Head.Bind(static room => room.Picture.Accent)
            .Filter(_ => !form.State.Held.Exists(static key => key.Within(LightPoint.Warmth.Key)
                || key.Within(LightPoint.Kelvin.Key) || key.Within(LightPoint.Tint.Key)));
        bool layers = look && !finding && form.State.Targets.Head.Exists(static room =>
            !room.RenderingPreview && !room.Walking && room.Picture.Frame.IsSome && room.View.Held<PictureTool.Layers>().IsSome);
        bool field = look && !layers && form.State.Targets.Head.Exists(room => !room.RenderingPreview && room.View.Naming.IsNone
            && (finding || room.Picture.Frame.IsSome));
        bool across = size.Width >= 560f && (session.Stage.PanelAxis == Some(PhysicalAxis.Horizontal)
            || (session.Panel == PanelState.Undocked && size.Width > size.Height));
        PhysicalAxis axis = across ? PhysicalAxis.Horizontal : PhysicalAxis.Vertical;
        (PhysicalAxis Axis, float Height) layout = (axis, size.Height);
        Seq<View> header = tabs.Map(static view => view with {
            BoxSizing = new BoxSizing(Sizing.Fill, new Sizing.Fixed(new Metric.Controls(1f))),
        }).ToSeq();
        View rail = new View.Flex(PhysicalAxis.Vertical, [
            .. header,
            .. header.IsEmpty ? [] : Seq(Rule(PhysicalAxis.Horizontal)),
            .. search.Filter(_ => field).Map(entry => SearchEntry(culture, entry, form.State)).ToSeq(),
        ]) { Gap = Gap.Inner }.Stretched(PhysicalAxis.Horizontal);
        View body = form.State.Targets.Head.Map(room => ViewportStyleEditor.Body(room, layout, form).IfNone(() => page.Key switch {
            var key when key == Views => QueuePlanning.Body(room, layout, form),
            var key when key == Files => FileRows.Body(room, layout, form),
            _ when room.RenderingPreview => RenderPanel(room, form.State, look ? new Form<DarkroomState>(form.State, new Group<DarkroomState>(RenderRows.Rendering(room, culture))) {
                Layout = form.Layout, Relaid = form.Relaid, Pictures = form.Pictures,
            } : form),
            _ when !look => RenderPanel(room, form.State, new View.Flex(PhysicalAxis.Vertical,
                room.Picture.Frame.IsSome ? form : EmptyPicture(room, form.State, look: false),
                Form.Button(Row.Run<DarkroomState>(DarkroomWords.Write(culture, "Picture.Materials"), room => OpenMaterials(room.Document, culture)), form.State),
                new SceneLightPanel(room, form).Drawn()) { Gap = Gap.Group }),
            _ when finding && room.View.Naming.IsNone => new View.Scroll(PhysicalAxis.Vertical, form).Grown(),
            _ when room.Picture.Frame.IsNone => RenderPanel(room, form.State, EmptyPicture(room, form.State, look: true)),
            _ when layers => new EffectLayers(room, form).Grown(),
            _ => GradePanel.Of(room, form, axis),
        })).IfNone(static () => new View.Layers());
        return new View.Flex(PhysicalAxis.Vertical, rail, body with { Key = page.Key }) {
            Gap = Gap.Group,
            Style = new(StyleRole.Panel) { Tint = accent, Rules = accent.IsSome ? s_tintedDock : StyleSheet.Empty },
            Spoken = Accessible.Derived with { Role = AccessRole.Group, Label = page.Name },
        }.Grown();
    }

    private static View.Flex SearchEntry(CultureInfo culture, TextField search, Snapshot<DarkroomState> state) {
        string prompt = DarkroomWords.Write(culture, "Picture.Search");
        string dismiss = DarkroomWords.Write(culture, "Picture.CloseSearch");
        Sizing.Fixed close = new(new Metric.Controls(0.75f));
        return new View.Flex(PhysicalAxis.Horizontal, [
            search with {
                Spoken = search.Spoken with { Shortcut = Find.Keys },
                Value = search.Value with { Name = prompt, Domain = new Domain<string>.Text(new TextRules { Placeholder = prompt }) },
                Submitted = Some<Func<string, IO<Unit>>>(text => state.Targets.Head
                    .Map(room => EffectGallery.Submit(room, search.Value, text, culture)).IfNone(unitIO)),
                BoxSizing = new BoxSizing(Sizing.Fill, Sizing.Content),
            },
            .. search.Value.Value.Map<View>(_ => new View.Layers {
                Style = new(StyleRole.Dismiss),
                BoxSizing = new BoxSizing(close, close),
                Spoken = Accessible.Derived with { Role = AccessRole.Button, Label = dismiss },
                Behavior = Behavior.None with {
                    Help = new View.Text(dismiss),
                    Part = new Part.Press(_ => search.Value.Write(EditPhase.Cancel, "") >> state.Targets.Head
                        .Map(room => DarkroomState.Write(room.Document, static view => view with { Preview = None })).IfNone(unitIO)),
                },
            }).ToSeq(),
        ]) {
            Style = new(s_search),
            Align = UnitPoint.Center,
            BoxSizing = new BoxSizing(Sizing.Fill, new Sizing.Fixed(new Metric.Controls(1f))),
        };
    }

    private static View.Flex EmptyPicture(DarkroomState room, Snapshot<DarkroomState> state, bool look) {
        CultureInfo culture = state.Format.Culture;
        return new View.Flex(PhysicalAxis.Vertical, [
            new View.Text(look ? DarkroomWords.Write(culture, "Picture.Empty") : DarkroomPanes.CameraName(room)) {
                Role = TypeRole.Title,
                Spoken = Accessible.Derived with { Role = AccessRole.Heading },
            },
            new View.Text(DarkroomWords.Write(culture, look ? "Picture.EmptyHint" : "Picture.RenderHint")) { Role = TypeRole.Note },
            .. look ? Seq(Form.Button(Find with { Name = DarkroomWords.Write(culture, "Picture.Browse"), Icon = DarkroomPanes.IconFor("Looks") }, state))
                : [],
        ]) { Gap = Gap.Inset };
    }

    private static View RenderPanel(DarkroomState room, Snapshot<DarkroomState> state, View content) {
        CultureInfo culture = state.Format.Culture;
        Option<Rasm.Skia.Interfaces.Operation<DarkroomState>> next = Conversions.Present(room.Run.InProgress || room.CanRender, RenderRows.Primary(room, culture));
        return new View.Flex(PhysicalAxis.Vertical, [
            new View.Scroll(PhysicalAxis.Vertical, content).Grown(),
            .. next.Map(operation => {
                View action = Form.Button(operation, state);
                return Seq(Rule(PhysicalAxis.Horizontal), action with {
                    Style = action.Style with { Role = s_render },
                    BoxSizing = new BoxSizing(Sizing.Fill, new Sizing.Fixed(new Metric.Controls(1f))),
                });
            }).IfNone([]),
        ]) { Gap = Gap.Group }.Grown();
    }

    internal static Sizing.Fixed Fixed(float points) => new(new Metric.Points(points));

    internal static View Rule(PhysicalAxis axis) => new View.Layers {
        Spoken = Accessible.Derived with { Role = AccessRole.Separator },
        BoxSizing = new BoxSizing(axis.Map(horizontal: Sizing.Fill, vertical: new Sizing.Fixed(new Metric.Stems(1f))),
            axis.Map(horizontal: new Sizing.Fixed(new Metric.Stems(1f)), vertical: Sizing.Fill)),
        Style = new(StyleRole.Divider) { Rules = new([(StyleRole.Divider, new ViewStyle { Fills = Seq<Material>(new Material.Solid(Inked(Fraction.Create(0.15f)))) })]) },
    };

    // --- [THEME]

    internal static ColorValue.Ink Inked(Fraction opacity) => new(Ink.Strong) { Alpha = opacity };

    private static StyleSheet Rules(ColorValue accent) {
        Metric.Points none = new(0f);
        ViewStyle clear = ViewStyle.Unpainted with { Lengths = [(StyleLength.Inset, none), (StyleLength.Gap, none), (StyleLength.Extent, none)] };
        ColorValue ink = new ColorValue.Ink(Ink.Strong);
        ViewStyle chosen = new() {
            Fills = Seq<Material>(new Material.Solid(accent)),
            Shape = new Shape.Placed(new Shape.Rounded(), new SKRect(0f, 0.95f, 1f, 1f)),
            Text = accent,
            States = [(StyleState.WithoutColor, ViewStyle.Unpainted with {
                Fills = Seq<Material>(new Material.Solid(ink)), Text = ink,
            })],
        };
        ViewStyle focus = new() { Fills = Seq<Material>(new Material.Solid(Inked(Fraction.Create(0.084f)))) };
        ViewStyle renderEdge = new() { Strokes = Seq(new Stroke(ink)) };
        ViewStyle focused = new() {
            Shape = new Shape.Rounded(),
            Fills = Seq<Material>(),
            Strokes = Seq(new Stroke(accent)),
            Lengths = [(StyleLength.Stroke, new Metric.Stems(1f)), (StyleLength.Radius, new Metric.Points(4f))],
            States = [(StyleState.WithoutColor, renderEdge)],
        };
        ColorValue warning = new ColorValue.Hue(PaletteHue.Failed);
        ViewStyle remove = new() {
            Text = Inked(Fraction.Create(0.92f)),
            Strokes = Seq(new Stroke(Inked(Fraction.Create(0.31f)))),
            Lengths = [
                (StyleLength.Radius, new Metric.Points(5f)), (StyleLength.Stroke, new Metric.Points(1f)),
                (StyleLength.Extent, new Metric.Points(27f)), (StyleLength.Icon, new Metric.Points(14f)),
                (StyleLength.Gap, new Metric.Points(5f)), (StyleLength.Inset, new Metric.Points(6f)),
            ],
            States = [(StyleState.Hovered, ViewStyle.Unpainted with { Text = warning, Strokes = Seq(new Stroke(warning)) })],
        };
        return new([
            (StyleRole.Panel, new ViewStyle {
                Lengths = [(StyleLength.Inset, new Metric.Points(16f)), (StyleLength.Icon, new Metric.Points(16f))],
                Within = [
                    (StyleRole.TabList, clear with { Lengths = [(StyleLength.Gap, Gap.Inner)] }),
                    (StyleRole.Tab, clear with {
                        Text = new ColorValue.Ink(Ink.Soft),
                        Lengths = [(StyleLength.Inset, Gap.Inset)],
                        States = [(StyleState.Hovered, focus), (StyleState.Chosen, chosen), (StyleState.Focused, focused)],
                    }),
                    (StyleRole.ListRow, clear with { States = [(StyleState.Chosen, clear), (StyleState.Hovered, clear)] }),
                    (StyleRole.Button, clear with {
                        Lengths = [(StyleLength.Inset, new Metric.Points(3f)), (StyleLength.Icon, new Metric.Points(16f))],
                        States = [(StyleState.Hovered, focus), (StyleState.Chosen, chosen), (StyleState.Focused, focused), (StyleState.Destructive, remove)],
                    }),
                    (s_render, clear with {
                        Text = ink,
                        Face = new() { Weight = SKFontStyleWeight.Medium },
                        Shape = new Shape.Rounded(),
                        Strokes = Seq(new Stroke(Inked(Fraction.Create(0.31f)))),
                        Lengths = [(StyleLength.Radius, new Metric.Points(4f)), (StyleLength.Stroke, new Metric.Points(1f))],
                        States = [
                            (StyleState.Hovered, renderEdge), (StyleState.Focused, focused), (StyleState.MoreContrast, renderEdge),
                            (StyleState.Pressed, renderEdge with { Fills = Seq<Material>(new Material.Solid(Inked(Fraction.Create(0.145f)))) }),
                        ],
                    }),
                    (s_search, new ViewStyle {
                        Shape = new Shape.Capsule(),
                        Fills = Seq<Material>(new Material.Solid(Inked(Fraction.Create(0.052f)))),
                        Lengths = [(StyleLength.Inset, new Metric.Points(5f))],
                        States = [(StyleState.HoverWithin, focus), (StyleState.FocusWithin, focused with { Shape = new Shape.Capsule(), Fills = focus.Fills })],
                        Within = [(StyleRole.Field, clear with { States = [(StyleState.FocusWithin, clear)] })],
                    }),
                ],
            }),
        ]);
    }
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[Guid("4ec27339-5b71-4c7e-91f0-86a34cf050d3")]
public sealed class DarkroomPanel(RhinoDoc document) : DefinedPanel<DarkroomPanel>(document), IDefined<HostView.Panel> {
    internal static RhinoInterface<DarkroomState> Interface { get; } =
        new(typeof(DarkroomPanel), DarkroomInterface.Definition, DarkroomState.Mounted) {
            Placement = new DockPlacement.Beside(Rhino.UI.PanelIds.Layers),
            Clock = DarkroomPlugIn.Clock, Model = DarkroomModel.Of, ModelRequirements = WidgetNeeds.Keys,
            Observe = static (doc, shown) => Scopes.Released(OutputProof.Cancel(doc)) >> DeliveryReading.Observe(doc, shown),
        };

    public static HostView.Panel Definition { get; } = Interface.Panel with {
        Presentation = Interface.Panel.Presentation with { Name = nameof(Darkroom), Caption = nameof(Darkroom) },
    };

    internal static CommandDefinition Open { get; } = new(nameof(Darkroom), new CommandInput.Document(static run => Interface.Show(run.Document, expand: true).Map(unit)));

    internal static IO<Unit> Page(DarkroomState room, Key page, Func<DarkroomView, DarkroomView>? change = null)
        => from shown in Interface.Show(room.Document, expand: true)
           from closed in DarkroomState.Write(room.Document, view => {
               DarkroomView closed = (room with { View = view }).ShutWall().View;
               return change is null ? closed : change(closed);
           })
           from opened in shown.Session.Show(state => state with { Layout = state.Layout with { Tool = page } })
           select unit;

    internal static IO<Unit> Asked<TAnswer>(RhinoDoc doc, Question<TAnswer> question, Func<TAnswer, IO<Unit>> accepted) where TAnswer : notnull
        => IO.lift(() => ignore(Session.StartAsync(Interface.Show(doc)
            .Bind(shown => shown.Session.Ask(question).OnMainThread)
            .Bind(answer => answer.Match(Some: accepted, None: static () => unitIO)).Bracket(), question.Title)));
}

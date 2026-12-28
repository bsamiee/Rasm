using System.Diagnostics.Tracing;
using System.Linq.Expressions;
using NodaTime;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Collections;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Controls.Navigation;
using Rasm.Skia.Controls.Timelines;
using Rasm.Skia.Figures;
using Rasm.Skia.Input;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Panels;
using Rasm.Skia.Sessions;
using Rasm.Skia.Styling;
using Rasm.Skia.Tests.Rendering;
using SkiaSharp;
using Wacton.Unicolour;
using Wacton.Unicolour.Datasets;
using Xunit;
using static Rasm.Skia.Tests.Rendering.RasterFixture;

namespace Rasm.Skia.Tests.Controls;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class CatalogTests(RasterFixture raster) {
    internal sealed record Settings(
        bool Switch, double Amount, (double Low, double High) Span, UnitPoint At, UnitLine Line, UnitRect Region, StepSize StepSize,
        Option<double> Optional, HashSet<StepSize> StepSizes, Unicolour Color, ColorRamp Ramp, ResponseCurve Curve, string Text,
        FileInfo File, LocalDate Date, Shortcut Chord, Seq<string> Items);

    private static readonly Settings s_settings = new(
        Switch: true, Amount: 0.5d, Span: (0.25d, 0.75d), At: UnitPoint.Center, Line: new UnitLine(UnitPoint.Start, UnitPoint.Center),
        Region: new UnitRect(UnitPoint.Start, UnitPoint.Center), StepSize: StepSize.Normal, Optional: Some(0.5d), StepSizes: [StepSize.Fine, StepSize.Coarse],
        Color: Colourmaps.Viridis.Map(0.5d), Ramp: new ColorRamp.Mapped(Colourmaps.Viridis), Curve: ResponseCurve.Identity, Text: "Oak",
        File: new FileInfo("oak.exr"), Date: new LocalDate(2026, 12, 27), Chord: new Shortcut.Pressed(ConsoleKey.K), Items: ["Ash", "Oak", "Yew"]);

    [Fact]
    public void EveryControlAPersonCanActOnSaysItsName() {
        Snapshot<Settings> state = new([s_settings], static (_, _) => unitIO);
        Catalog catalog = new(Exhibits(state)) { Tiers = [Tier.Panel], States = [StyleState.Rest], Headers = false };
        Seq<AccessibilityNode> acted = raster.Open(catalog, new SKSize(1200f, 2400f)).Accessibility[Pane].Flattened.Filter(static node => node.Focusable).Strict();

        Assert.NotEmpty(acted);
        Assert.Empty(acted.Filter(static node => node.Name().ForAll(string.IsNullOrWhiteSpace)).Map(static node => $"{node.Role} at {node.FullPath}"));
    }

    // --- [CONTROLS]

    private static Seq<Exhibit> Exhibits(Snapshot<Settings> state) {
        Seq<string> items = s_settings.Items;
        Seq<Key> keys = items.Map(Named).Strict();
        Seq<Group<Settings>> groups = Group.Derived<Settings>();
        Seq<Row<Settings>> rows = groups.Bind(static group => group.Rows).Strict();
        Bound<Selection> chosen = Held(nameof(Selection), (Selection)new Selection.One(keys.Head));
        Bound<Key> opened = Held("Opened", keys[0]);
        Seq<Destination> pages = items.Map(static item => new Destination(Named(item), new Item<Key>(item), () => new View.Text(item))).Strict();
        CollectionView<string> collection = new(Bind(static held => held.Items), static item => new Item<string>(item), Named) { Chosen = chosen, Numbered = true };
        Seq<ComparisonMode> modes = [
            new ComparisonMode.SideBySide(), new ComparisonMode.Wipe(Held(nameof(ComparisonMode.Wipe), Fraction.Half)), new ComparisonMode.Difference(), new ComparisonMode.Slices(),
        ];
        Seq<Arrangement> arrangements = [
            new Arrangement.List(), new Arrangement.Outline(), new Arrangement.Gallery(), new Arrangement.Icons(), new Arrangement.Line(), new Arrangement.Table(), new Arrangement.Tabs(),
            new Arrangement.Frames(), new Arrangement.Sheets(SKMatrix.Identity, new StyleLength { Controls = 1f }, Factor.Unit, Limits.Open) { Callout = Side.Trailing },
        ];
        return [
            new("Form", new Form<Settings>(state)),
            new("Sentence", new Form<Settings>(state, new Group<Settings>(Row.Of(static (Settings held) => held.Text), Row.Of(static (Settings held) => held.Amount))
                .Styled(arrangement: new Arrangement.Sentence()))),
            new("ToolPanel", new ToolPanel<Settings>(new Interface<Settings>(new Tool<Settings>("Timber", groups)), state, opened)),
            new("EdgeHandle", new EdgeHandle(Held("Panel", PanelState.Docked), UnitPoint.Leading)),
            new("Notices", new Notices(items.Map(static item => (Named(item), new Toast(item) { Action = ("Show", unitIO) }, NodaTime.Duration.FromSeconds(4))), static _ => unitIO)),
            new("Toolbar", new Toolbar<Settings>(rows, state)),
            new("Menu", new Menu<Settings>(rows, state)),
            new("Tokens", new ChoiceField<string>(Bind(static held => held.Items))),
            new("PickerField", new PickerField<string>(Held("Timber", items.Head), _ => IO.pure(items.Head))),
            .. Kinds(static held => held.Switch, static (bound, kind) => new Toggle(bound) { Kind = kind }, ControlKind.ToggleSwitch, ControlKind.Check, ControlKind.Momentary, ControlKind.Button),
            .. Kinds(static held => held.Amount, static (bound, kind) => new Slider<double>(bound) { Kind = kind },
                ControlKind.Bar, ControlKind.Dial, ControlKind.Scrub, ControlKind.Stepper, ControlKind.Meter, ControlKind.Text),
            .. toSeq(CaptionPlace.Items).Map((place, index) => new Exhibit($"Caption {index}", new Slider<double>(Bind(static held => held.Amount)).Styled(new SliderStyle { Caption = place }))),
            .. Kinds(static held => held.Color, static (bound, kind) => new ColorPicker(bound) { Kind = kind, Swatches = [s_settings.Color] }, ControlKind.Bar, ControlKind.Wheel, ControlKind.Swatches),
            .. Kinds(static held => held.StepSize, static (bound, kind) => new ChoiceField<StepSize>(bound) { Kind = kind },
                ControlKind.Menu, ControlKind.Text, ControlKind.Radio, ControlKind.Radial),
            .. Kinds(static held => held.Text, static (bound, kind) => new TextField(bound) { Kind = kind, Clears = true },
                ControlKind.Text, ControlKind.Paragraph, ControlKind.Search, ControlKind.Secret, ControlKind.Code),
            .. Seq(CellTool.Pen, CellTool.Part).Map((tool, index) => new Exhibit($"Cells {index}", new CellEditor<bool>(
                Held("Threading", CellGrid.Marked(CellLine.Column, items.Count, items.Map(static (_, at) => Some(at)))),
                Held("Pen", new CellPen<bool>(Kind: true) { Tool = tool }), Ground: false) { Kinds = Seq(true, false), Alone = CellLine.Column })),
            new("Collapsed search", new TextField(Bind(static held => held.Text)) { Kind = ControlKind.Search, Collapses = true }),
            new("Disclosure", new Disclosure("Grain", Held("Grain", value: true), static () => new View.Text("Rings"))),
            new("Accordion", new Accordion(pages, Held("Sections", HashSet(keys[0])))),
            new("Tabs", new Tabs(pages, opened)),
            new("Steps", new Steps(pages, opened, unitIO)),
            new("Breadcrumbs", new Breadcrumbs(pages, static _ => unitIO)),
            new("Split", new Split(PhysicalAxis.Horizontal, items.Map<View>(static item => new View.Text(item)), Held("Widths", items.Map(static _ => Factor.Unit)))),
            new("Log", new Log(items.Map(static item => new LogEntry(Named(item), NodaConstants.UnixEpoch, EventLevel.Warning, item))) { Chosen = chosen }),
            .. arrangements.Map(arrangement => new Exhibit($"Collection as {arrangement.GetType().Name}", collection with { Arrangement = arrangement })),
            .. modes.Map(mode => new Exhibit($"Comparison as {mode.GetType().Name}", new ImageComparison(items.Map(static item =>
                new ComparedPicture(new ItemPicture.Drawn(ColorPicker.Patch(s_settings.Color))) { Name = item })) { Shown = mode })),
            new("Timeline", new Timeline<string>(new Key.Named("Timeline"), "Growth", PlotPlane.Track.Unit(PhysicalAxis.Horizontal), items, Named, static _ => new Cue.Point(0.5f)) with { Chosen = chosen }),
        ];

        static Key Named(string item) => new Key.Named(item);
        static Bound<T> Held<T>(string name, T value) where T : notnull => new(Named(name), name, Some(value), static _ => unitIO) { Settable = true };
        Bound<T> Bind<T>(Expression<Func<Settings, T>> member) where T : notnull => Property.Of(member).In(state);
        Seq<Exhibit> Kinds<T>(Expression<Func<Settings, T>> member, Func<Bound<T>, ControlKind, View> draw, params Seq<ControlKind> kinds) where T : notnull {
            Bound<T> value = Bind(member);
            return kinds.Map((kind, index) => new Exhibit($"{value.Name} {index}", draw(value, kind)));
        }
    }
}

using System.Globalization;
using Rasm.RhinoCommon.UI.StockDialogs;
using Rasm.Skia;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Mounting;
using Rasm.Skia.Parts;
using Rasm.Skia.Styling;
using SkiaSharp;
using Wacton.Unicolour;

namespace MaterialStudio.Interface;

// --- [APPEARANCE] ----------------------------------------------------------------------

internal static class MaterialLayout {
    private static readonly StyleRole s_context = new(StyleRole.Toolbar);
    private static readonly StyleRole s_swatch = new();
    private static readonly Backdrop.Blur s_frost = new(new Metric.Points(20f)) { Saturation = 1.16d };
    private static readonly ColorValue.Ink s_ink = new(Ink.Strong);
    private static readonly ViewStyle s_primary = ViewStyle.Unpainted with {
        Fills = Seq<Paint>(new Paint.Solid(s_ink)),
        Text = new ColorValue.Contrasting(s_ink, [new ColorValue.Ground(), s_ink]),
    };
    private static readonly ViewStyle s_action = ViewStyle.Unpainted with {
        Text = s_ink,
        Lengths = [(LengthProperty.Radius, Gap.Inset), (LengthProperty.Inset, Gap.Cell)],
        States = [
            (StyleState.Hovered, new ViewStyle { Fills = Seq<Paint>(new Paint.Solid(s_ink with { Alpha = Fraction.Create(0.12f) })) }),
            (StyleState.Chosen, s_primary), (StyleState.Primary, s_primary),
            (StyleState.Pressed, s_primary), (StyleState.Focused, new ViewStyle { Strokes = Seq(new Stroke(s_ink)) }),
        ],
    };
    private static readonly StyleSheet s_rules = new([
        (s_context, ViewStyle.Unpainted with {
            Backdrop = s_frost,
            Fills = Seq<Paint>(new Paint.Solid(new ColorValue.Ground())),
            Text = s_ink,
            Lengths = [(LengthProperty.Gap, Gap.Inner), (LengthProperty.Inset, Gap.Cell), (LengthProperty.Radius, Gap.Group)],
            Within = [
                (StyleRole.Strip, ViewStyle.Unpainted),
                (StyleRole.Button, s_action with {
                    Lengths = [(LengthProperty.Inset, Gap.Inset), (LengthProperty.Extent, new Metric.Controls(1f)), (LengthProperty.Radius, Gap.Inset)],
                }),
            ],
        }),
        (StyleRole.Menu, new ViewStyle {
            Lengths = [(LengthProperty.Inset, Gap.Cell), (LengthProperty.Radius, Gap.Group)],
            Within = [(StyleRole.ListRow, s_action)],
        }),
        (StyleRole.TabList, ViewStyle.Unpainted with {
            Lengths = [(LengthProperty.Gap, Gap.Inner)],
            Within = [(StyleRole.Tab, s_action)],
        }),
    ]);

    internal static Theme Appearance(Theme host) => host with {
        Rules = host.Rules.Combine(StyleSheet.Hueless).Combine(s_rules),
        Metrics = host.Metrics with {
            Control = 30f,
            Stated = [(Gap.Row, 2f), (Gap.Inner, 4f), (Gap.Cell, 5f), (Gap.Group, 12f), (Gap.Float, 10f), (Gap.Inset, 8f)],
        },
        TypeScale = host.TypeScale with {
            Stated = host.TypeScale.Stated
                .AddOrUpdate(TypeRole.Title, new TypeStyle(5, (int)SKFontStyleWeight.Medium, Ink.Strong))
                .AddOrUpdate(TypeRole.Heading, TypeRole.Heading.Default with { Weight = (int)SKFontStyleWeight.Medium }),
        },
        Rounding = host.Rounding with { Share = 0.2f, Most = new Metric.Points(7f) },
        Tiers = host.Tiers.Map((tier, style) => tier == Tier.Strip || tier == Tier.Menu || tier == Tier.Card || tier == Tier.Tag
            ? style with {
                Backdrop = s_frost,
                Surface = Some(new Unicolour(ColourSpace.Rgb, 0.095d, 0.101d, 0.105d)),
                LightSurface = Some(new Unicolour(ColourSpace.Rgb, 0.982d, 0.978d, 0.966d)),
                LightOpacity = Fraction.Create(0.62f),
                Least = Fraction.Create(0.42f),
                Most = Fraction.Create(0.8f),
            }
            : style),
    };

    // --- [PANEL]

    internal static View Panel(SessionView session, Tool<MaterialCatalog> page, Option<View> tabs, Option<TextField> search, Form<MaterialCatalog> form) {
        SKSize size = session.Stage.Panel.Map(static panel => panel.Frame.Size).IfNone(session.Stage.Bounds.Size);
        bool edit = page.Key == MaterialEditor.Edit.Key;
        bool model = page.Key == MaterialEditor.Model.Key;
        bool finding = search.Exists(static entry => entry.Value.Value.Exists(static query => !string.IsNullOrWhiteSpace(query)));
        bool across = edit && !finding && size.Width >= 580f && (size.Width > size.Height || session.Stage.PanelAxis == Some(PhysicalAxis.Horizontal));
        string prompt = edit ? "Find a setting" : model ? "Find a material or tag" : $"Search {page.Name}";
        View navigation = new View.Flex(PhysicalAxis.Vertical, [
            .. tabs.Map(static view => view with { BoxSizing = new BoxSizing(Sizing.Fill, new Sizing.Fixed(new Metric.Controls(1f))) }).ToSeq(),
            .. search.Map<View>(entry => new View.Flex(PhysicalAxis.Horizontal, [
                entry with {
                    Value = entry.Value with { Name = prompt, Domain = new Domain<string>.Text(new TextRules { Placeholder = prompt }) },
                    BoxSizing = new BoxSizing(Sizing.Fill, Sizing.Content),
                },
                .. entry.Value.Value.Map<View>(_ => new View.Layers {
                    Style = new(StyleRole.Dismiss),
                    BoxSizing = new BoxSizing(new Sizing.Fixed(new Metric.Controls(0.75f)), new Sizing.Fixed(new Metric.Controls(0.75f))),
                    Spoken = Accessible.Derived with { Role = AccessRole.Button, Label = "Close search" },
                    Behavior = Behavior.None with { Part = new Part.Press(_ => entry.Value.Write(EditPhase.Cancel, "")) },
                }).ToSeq(),
            ]) { Gap = Gap.Cell, Align = UnitPoint.Center }).ToSeq(),
        ]) { Gap = Gap.Cell }.Stretched(PhysicalAxis.Horizontal);
        Seq<View> summary = form.State.Targets.Head.Filter(_ => !finding).Map(catalog => Heading(catalog, page)).ToSeq();
        Seq<Row<MaterialCatalog>> actions = page.Actions.Filter(action => form.State.Targets.Head.Exists(action.Shown))
            .Map(static Row<MaterialCatalog> (action) => action);
        View body = across
            ? new View.Flex(PhysicalAxis.Horizontal,
                new View.Scroll(PhysicalAxis.Vertical, new View.Flex(PhysicalAxis.Vertical, [
                    .. summary, form with { Groups = form.Groups.Take(1) },
                ]) { Gap = Gap.Group }.Stretched(PhysicalAxis.Horizontal)) {
                    BoxSizing = new BoxSizing(new Sizing.Share(Fraction.Create(0.4f)), Sizing.Fill),
                },
                View.Divider(PhysicalAxis.Horizontal),
                new View.Scroll(PhysicalAxis.Vertical, form with { Groups = form.Groups.Skip(1) }).Grown()) { Gap = Gap.Inset }.Grown()
            : new View.Scroll(PhysicalAxis.Vertical,
                new View.Flex(PhysicalAxis.Vertical, [.. summary, form]) { Gap = Gap.Group }.Stretched(PhysicalAxis.Horizontal)).Grown();
        return new View.Flex(PhysicalAxis.Vertical, [
            navigation,
            body with { Key = page.Key },
            .. actions.IsEmpty ? [] : Seq(View.Divider(PhysicalAxis.Vertical), new Strip<MaterialCatalog>(actions, form.State) {
                Axis = PhysicalAxis.Horizontal, Gap = Gap.Cell, Labels = LabelPresentation.Labeled, Align = UnitPoint.Center,
            }.Stretched(PhysicalAxis.Horizontal)),
        ]) { Gap = Gap.Inset, Style = new(StyleRole.Panel) }.Grown();
    }

    private static View Heading(MaterialCatalog catalog, Tool<MaterialCatalog> page) {
        bool model = page.Key == MaterialEditor.Model.Key;
        bool editing = page.Key == MaterialEditor.Edit.Key;
        (string title, string description) = (model, editing) switch {
            (true, _) => (catalog.Assigned.Map(static entry => entry.Name).IfNone(() => catalog.Used.Count switch {
                0 when catalog.Targets.IsEmpty => "In this model",
                0 => "No assigned material",
                1 => "Mixed selection",
                var count => string.Create(CultureInfo.CurrentCulture, $"{count} materials on selection"),
            }), MaterialEditor.Selection(catalog)),
            (_, true) => (catalog.Title, catalog.Subject.IsSome ? "Shared · Edits affect every use in the model" : "Draft · Apply or add to the model to keep"),
            _ => page.Help.Match(
                Some: static help => ("Surfaces", help),
                None: () => (catalog.Sample.IsSome ? catalog.Title : "Object textures", "Choose a material or bake textures from a mapped object.")),
        };
        return new View.Flex(PhysicalAxis.Horizontal, [
            .. editing ? Swatch(catalog).ToSeq() : [],
            new View.Flex(PhysicalAxis.Vertical,
                new View.Text(title) { Role = TypeRole.Title, MaxLines = 1 },
                new View.Text(description) { Role = TypeRole.Note, MaxLines = 2 }) { Gap = Gap.Row }.Stretched(PhysicalAxis.Horizontal),
        ]) { Align = UnitPoint.Leading, Gap = Gap.Inset }.Stretched(PhysicalAxis.Horizontal);
    }

    private static Option<View> Swatch(MaterialCatalog catalog)
        => catalog.Physical.Map<View>(static material => new View.Layers {
            BoxSizing = new BoxSizing(new Sizing.Fixed(new Metric.Controls(1.25f)), new Sizing.Fixed(new Metric.Controls(1.25f))),
            Style = Look.Styled(s_swatch, ViewStyle.Unpainted with {
                Fills = Seq<Paint>(new Paint.Solid(new ColorValue.Fixed(ValueKind.Unicolour.Made(material.BaseColor)))),
                Strokes = Seq(new Stroke(s_ink with { Alpha = Fraction.Create(0.18f) })),
                Lengths = [(LengthProperty.Radius, Gap.Inset)],
            }),
            Spoken = Accessible.Derived with { Label = "Base color" },
        });

    // --- [VIEWPORT]

    internal static Pane<MaterialCatalog> Context { get; } = Pane.Overlay<MaterialCatalog>("Material placement",
        new Place.Floating(UnitPoint.Bottom) { Region = Region.Active, Movable = true }, Actions) with {
        Tier = Tier.Strip,
        Style = new(StyleRole.Flex),
        Shown = static (catalog, session) => !session.Hidden && session.Panel != PanelState.Closed
            && ((session.Tool == MaterialEditor.Edit.Key && catalog.Sample.IsSome)
                || (session.Tool == MaterialEditor.Model.Key && !catalog.Targets.IsEmpty)),
    };

    private static Option<View> Actions(MaterialCatalog catalog, Snapshot<MaterialCatalog> state, SessionView session, SolvedTheme _) {
        bool edit = session.Tool == MaterialEditor.Edit.Key;
        Seq<Row<MaterialCatalog>> choices = edit
            ? [MaterialEditor.Preview, MaterialEditor.Original, MaterialEditor.Measure, MaterialEditor.Place, MaterialEditor.Apply]
            : [MaterialEditor.Sample, MaterialEditor.Follow];
        string caption = edit ? catalog.Title : catalog.Assigned.Map(static entry => entry.Name).IfNone("Selection");
        string note = catalog.Setup.Original ? "Original" : MaterialEditor.Selection(catalog);
        Strip<MaterialCatalog> strip = new(choices, state) {
            Axis = PhysicalAxis.Horizontal, Gap = Gap.Inner, Labels = LabelPresentation.Labeled, Align = UnitPoint.Center,
            Grouping = GroupPresentation.Dropdown, CollapseFrom = CollapseEnd.Start, Pinned = toHashSet(MaterialEditor.Apply.Key.ToSeq()),
        };
        View full = new View.Flex(PhysicalAxis.Horizontal, [
            .. edit ? Swatch(catalog).ToSeq() : [],
            new View.Flex(PhysicalAxis.Vertical,
                new View.Text(caption) { Role = TypeRole.Heading, MaxLines = 1 },
                new View.Text(note) { Role = TypeRole.Note, MaxLines = 1 }) {
                Gap = Gap.Row, BoxSizing = new BoxSizing(new Sizing.Fixed(new Metric.Controls(5f)), Sizing.Content),
            },
            View.Divider(PhysicalAxis.Horizontal), strip,
        ]) { Align = UnitPoint.Center, Gap = Gap.Inset };
        return Some<View>(new View.Fitted(full, strip) {
            Style = new(s_context),
            Along = PhysicalAxis.Horizontal,
            Spoken = Accessible.Derived with { Role = AccessRole.Toolbar, Label = caption, Orientation = PhysicalAxis.Horizontal },
        });
    }
}

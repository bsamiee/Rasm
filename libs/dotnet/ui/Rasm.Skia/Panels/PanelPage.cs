using System.ComponentModel;
using Rasm.Editing;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Skia.Panels;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record PanelPage(Option<View> Heading, Seq<View> Sections) : View.Component {
    [Description("Vertical stacks the sections and spreads them over the columns that fit. Horizontal gives each a column and scrolls sideways")]
    public PhysicalAxis Axis { get; init; } = PhysicalAxis.Vertical;
    public bool StickyHeading { get; init; }
    public Option<Sizing> HeadingWidth { get; init; }
    [Description("Width of a column. Its least width decides how many stand side by side")]
    public Option<Sizing> ColumnWidth { get; init; }
    public Seq<View> HeaderExtras { get; init; }
    public Seq<View> Footer { get; init; }
    public Option<View> Hint { get; init; }
    public Option<StyleRole> FooterRole { get; init; } = StyleRole.Toolbar;
    public StyleLength Gap { get; init; } = Styling.Gap.Group;

    public override View Build(BuildContext context) {
        bool sideways = Axis == PhysicalAxis.Horizontal;
        Seq<View> heading = Heading.Map(head => (sideways ? HeadingWidth : None)
            .Fold(head, static (view, sized) => view with { BoxSizing = view.BoxSizing with { Width = sized } })).ToSeq();
        Seq<View> scrolling = StickyHeading ? Sections : heading + Sections;
        int columns = Columns(context, ColumnWidth, Sections.Count);
        View content = (sideways, columns) switch {
            (true, _) => new Scroll(Axis, new Flex(Axis, scrolling.Map(Sized)) { Align = UnitPoint.Start, Gap = Gap }.Stretched(PhysicalAxis.Vertical)),
            (false, 1) => new Scroll(Axis, Stacked(scrolling)),
            (false, _) => new Flex(PhysicalAxis.Horizontal, Balanced(context, scrolling, columns).Map(column => Column(Stacked(column), ColumnWidth.IfNone(Sizing.Fill)))) { Gap = Gap },
        };
        return new Flex(PhysicalAxis.Vertical, [
            .. StickyHeading ? heading : [],
            .. HeaderExtras,
            content.Grown(),
            .. Footer.IsEmpty ? [] : Seq<View>(Divider(PhysicalAxis.Vertical), new Flex(PhysicalAxis.Horizontal, Footer) {
                Key = new Key.Named(nameof(Footer)),
                Align = UnitPoint.Center,
                Style = new(FooterRole),
                Spoken = Accessible.Derived with { Role = AccessRole.Toolbar },
            }.Stretched(PhysicalAxis.Horizontal)),
            .. Hint.ToSeq(),
        ]).Grown();

        View Sized(View section)
            => section.BoxSizing.Width is Sizing.Fixed ? section : Column(section.Stretched(PhysicalAxis.Horizontal), ColumnWidth.IfNone(static () => new Sizing.Fixed(new StyleLength { Controls = 12f })));

        View Stacked(Seq<View> views)
            => views is [var only] ? only : new Flex(PhysicalAxis.Vertical, views) { Align = UnitPoint.Start, Gap = Gap }.Stretched(PhysicalAxis.Horizontal);

        static View Column(View view, Sizing width) => new Scroll(PhysicalAxis.Vertical, view) { BoxSizing = new BoxSizing(width, Sizing.Fill) };
    }

    // --- [COLUMNS]

    internal static int Columns(BuildContext context, Option<Sizing> width, int sections)
        => width.Map(stated => stated.Based(0f, context.Width, context.Theme)).Filter(static least => least > 0f).Map(least => {
            float gap = context.Theme.Points(Styling.Gap.Group);
            return int.Clamp(int.CreateSaturating((context.Width + gap) / (least + gap)), 1, int.Max(1, sections));
        }).IfNone(1);

    private Seq<Seq<View>> Balanced(BuildContext context, Seq<View> sections, int columns) {
        float gap = context.Theme.Points(Gap);
        SKSize room = new((context.Width - gap * (columns - 1)) / columns, float.PositiveInfinity);
        Seq<float> ends = sections.Map(section => context.Measure(section, room).Height + gap).Scan(0f, static (sum, height) => sum + height).Strict();
        Seq<(View View, float Start, float End)> placed = sections.Zip(ends.Zip(ends.Tail), static (view, span) => (view, span.First, span.Second)).Strict();
        return toSeq((from start in ends from end in ends where end > start select end - start).AsEnumerable().Order())
            .Map(Filled).Find(filled => filled.Count <= columns).IfNone([sections]);

        Seq<Seq<View>> Filled(float most)
            => placed.Fold((Columns: Seq<Seq<View>>(), Start: 0f), (held, section) => held.Columns.IsEmpty || section.End - held.Start > most
                ? (held.Columns.Add([section.View]), section.Start)
                : (held.Columns.Init.Add(held.Columns[^1].Add(section.View)), held.Start)).Columns;
    }
}

using System.ComponentModel;
using Rasm.Editing.Values;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Skia.Panels;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Stacks sections, or spreads them over as many columns as fit, balanced by height")]
internal sealed record PanelPage(Seq<View> Sections) : View.Component {
    [Description("Width of a column. Its least width decides how many stand side by side")]
    internal Option<Sizing> ColumnWidth { get; init; }

    public override View Build(BuildContext context)
        => (Columns(context, ColumnWidth, Sections.Count) switch {
            1 => (View)new Scroll(PhysicalAxis.Vertical, Stacked(Sections)),
            var columns => new Flex(PhysicalAxis.Horizontal, Balanced(context, Sections, columns).Map(View (column) => new Scroll(PhysicalAxis.Vertical, Stacked(column)) {
                BoxSizing = new BoxSizing(ColumnWidth.IfNone(Sizing.Fill), Sizing.Fill),
            })) { Gap = Gap.Group },
        }).Grown();

    private static View Stacked(Seq<View> views)
        => views is [var only] ? only : new Flex(PhysicalAxis.Vertical, views) { Align = UnitPoint.Start, Gap = Gap.Group }.Stretched(PhysicalAxis.Horizontal);

    // --- [COLUMNS]

    internal static int Columns(BuildContext context, Option<Sizing> width, int sections)
        => width.Map(stated => stated.Based(0f, context.Width, context.Theme)).Filter(static least => least > 0f).Map(least => {
            float gap = context.Theme.Points(Gap.Group);
            return int.Clamp(int.CreateSaturating((context.Width + gap) / (least + gap)), 1, int.Max(1, sections));
        }).IfNone(1);

    private static Seq<Seq<View>> Balanced(BuildContext context, Seq<View> sections, int columns) {
        float gap = context.Theme.Points(Gap.Group);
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

using Rasm.Skia.Figures;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Text;
using Rasm.Typography;
using SkiaSharp;

namespace Rasm.Skia.Rendering;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class TextInk {
    internal static Unit Draw(SKCanvas canvas, PaintPass pass, LayoutNode.Text text, PaintContext context)
        => context.Color(text.Style.Text, text).Map(color => pass.Entering(text.Path)
            .Match(Some: session => Drafted(canvas, pass, text, context, color, session.Selection),
                None: () => (text.View.Traced.Bind(static figure => figure is Figure.Label label ? Some(label) : None)
                    .Map(label => Marks.Label(canvas, pass, text, context, label, color))
                    || text.Inking.Outline.Map(width => Outlined(canvas, pass, text, color, width)))
                    .IfNone(() => Paint(canvas, text.Typeset, text.Inking, text.Origin, color, pass.Cache, pass.Resources)))).IfNone(unit);

    private static Unit Drafted(SKCanvas canvas, PaintPass pass, LayoutNode.Text text, PaintContext context, SKColorF color, TextSelection draft) {
        (TextLayout set, Inking inking, TextLayout caretSet) = pass.Cache.Draft(pass.Resources, text, draft);
        _ = Paint(canvas, set, inking, text.Origin, color, pass.Cache, pass.Resources);
        return draft.Caret.Map(index => caretSet.Caret(index, draft.Affinity)).Iter(caret => {
            Pen pen = context.Pen(text.Style);
            SKPaint paint = pass.Cache.Stroke(pass.Resources, new Stroke(text.Style.Text) { Cap = SKStrokeCap.Butt }, color, pen.Stroke, 0u, 0f, None);
            SKRect stem = caret.Primary;
            Line(stem.Left, stem.Top, stem.Left, stem.Bottom);
            caret.Secondary.Iter(secondary => {
                Line(stem.Left, stem.Top, stem.Left + (caret.IsRtl ? -1f : 1f) * stem.Height / 5f, stem.Top);
                Line(secondary.Left, secondary.MidY, secondary.Left, secondary.Bottom);
            });

            void Line(float startX, float startY, float endX, float endY) {
                (SKPoint from, SKPoint to) = pen.Snapped(new(Inside(startX), text.Origin.Y + startY), new(Inside(endX), text.Origin.Y + endY));
                canvas.DrawLine(from, to, paint);
            }

            float Inside(float x) => float.Clamp(text.Origin.X + x, pen.Stroke / 2f, float.Max(pen.Stroke, text.Frame.Width) - pen.Stroke / 2f);
        });
    }

    private static Unit Outlined(SKCanvas canvas, PaintPass pass, LayoutNode.Text text, SKColorF color, float width) {
        using CanvasScope placed = new(canvas);
        canvas.Translate(text.Origin);
        canvas.DrawPath(pass.Cache.TextOutlines.GetOrAdd(pass.Resources, text.Typeset, () => text.Typeset.Outline()),
            pass.Cache.Stroke(pass.Resources, new Stroke(text.Style.Text), color, width, 0u, 0f, None));
        return unit;
    }

    private static Unit Paint(SKCanvas canvas, TextLayout set, Inking inking, SKPoint origin, SKColorF tint, PaintCache cache, ResourceLease resources) {
        using CanvasScope restore = new(canvas);
        canvas.Translate(origin);
        set.Boxes.Iter(held => inking.Of(held.Run).Ground.Iter(ground => canvas.DrawRect(held.Box, cache.Solid(resources, ground, None))));
        inking.Selection.Filter(static selection => selection.Range.Start < selection.Range.End).Iter(selection => {
            SKPaint highlight = cache.Solid(resources, selection.Color, None);
            set.Selection(selection.Range.Start, selection.Range.End).Iter(rect => canvas.DrawRect(rect, highlight));
        });
        if (inking.Plain.Halo.IsSome || inking.Spans.Exists(static ink => ink.Halo.IsSome))
            set.Draw(canvas, SKPoint.Empty, run => inking.Of(run).Halo.Map(halo => cache.GlyphPaint(resources, halo.Color, halo.Width, halo.Blur)).ValueUnsafe(),
                surface: cache.Properties);
        return set.Draw(canvas, SKPoint.Empty, run => cache.Solid(resources, Letters(inking.Of(run)), None),
            run => cache.Solid(resources, inking.Of(run).UnderlineColor.IfNone(() => Letters(inking.Of(run))), None), cache.Properties);

        SKColorF Letters(GlyphInk ink) => ink.InheritsColor ? tint : ink.Color;
    }
}

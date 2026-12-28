using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Plotting;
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
        if (inking.Plain.Ground.IsSome || inking.Spans.Exists(static ink => ink.Ground.IsSome))
            (from line in set.Lines
             from held in line.Runs
             where held.Run.Kind is not RunKind.Ellipsis && held.Run.Width > 0f
             from ground in inking.Of(held.Run).Ground.ToSeq()
             select (Frame: line.Box(held), Color: ground))
                .Iter(held => canvas.DrawRect(held.Frame, cache.Solid(resources, held.Color, None)));

        inking.Selection.Filter(static selection => selection.Range.Start < selection.Range.End).Iter(selection => {
            SKPaint highlight = cache.Solid(resources, selection.Color, None);
            set.Selection(selection.Range.Start, selection.Range.End).Iter(rect => canvas.DrawRect(rect, highlight));
        });
        return set.Glyphs.AsIterable().Iter((held, index) => cache.Blob(resources, held.Run).Iter(blob => {
            GlyphInk ink = inking.Of(held.Run);
            Inked(canvas, set, index, held.Run, ink, ink.InheritsColor ? tint : ink.Color, blob, held.Origin, cache, resources);
        }));
    }

    private static void Inked(SKCanvas canvas, TextLayout set, int index, GlyphRun run, GlyphInk ink, SKColorF color, SKTextBlob blob, SKPoint at, PaintCache cache, ResourceLease resources) {
        ink.Halo.Iter(halo => canvas.DrawText(blob, at.X, at.Y, cache.GlyphPaint(resources, halo.Color, halo.Width, halo.Blur)));
        canvas.DrawText(blob, at.X, at.Y, cache.Solid(resources, color, None));
        _ = run.Kind is RunKind.Normal && run.Width > 0f && (ink.StrikeThrough is not StrikeThroughStyle.None || ink.Underline is not UnderlineStyle.None)
            ? Ruled()
            : unit;

        Unit Ruled()
            => cache.TextRules.GetOrAdd(resources, (set, index, ink.Underline, ink.StrikeThrough), () => run.Rules(ink.Underline, ink.StrikeThrough)).Iter(rule => {
                ink.Halo.Iter(halo => Draw(cache.GlyphPaint(resources, halo.Color, halo.Width, halo.Blur)));
                Draw(cache.Solid(resources, rule.Under ? ink.UnderlineColor.IfNone(color) : color, None));

                void Draw(SKPaint paint) => rule.Strokes.Iter(stroke => {
                    stroke.Offset(at);
                    canvas.DrawRect(stroke, paint);
                });
            });
    }
}

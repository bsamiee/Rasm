using System.ComponentModel;
using System.Drawing;
using System.Numerics;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Files;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Reconstruction;
using Rasm.Traversals;

namespace Rasm.Imaging.Effects;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Windows a picture too large to draw at once is drawn in, each as far past the part it gives as the effects read")]
public sealed record EffectWindows {
    private const long DrawnPixels = 1L << 26;
    private const long HeldBytes = 1L << 30;

    private readonly PixelExtent _largest;
    private readonly long _margin;
    private readonly long _side;

    private EffectWindows(PixelExtent extent, EffectReach reach, PixelExtent largest) {
        (Extent, Reach, _largest, _margin) = (extent, reach, largest, 2L * (reach.Pixels + reach.Grid - 1L));
        _side = long.Min(long.Min(largest.Width, largest.Height), long.Max((long)double.Sqrt(DrawnPixels), _margin + _margin / 2L));
    }

    [Description("Size of the whole picture")]
    public PixelExtent Extent { get; }
    public EffectReach Reach { get; }

    [Description("Refused where one window would be larger than a renderer draws at once")]
    public static Fin<EffectWindows> Of(PixelExtent extent, EffectReach reach, PixelExtent largest) {
        EffectWindows windows = new(extent, reach, largest);
        return Fault.Unless(windows._side > windows._margin, ImagingReason.Oversize, reach).Map(_ => windows);
    }

    [Description("Whether a picture is small enough to be drawn at once")]
    public static bool Fits(PixelExtent extent, PixelExtent largest) => (long)extent.Width * extent.Height <= DrawnPixels && extent.Width <= largest.Width && extent.Height <= largest.Height;

    [Description("Parts that cover one without overlap, each small enough for one window")]
    public Seq<Rectangle> Cells(Rectangle part) {
        int down = (int)((part.Height - 1L) / (_side - _margin) + 1L);
        int height = (part.Height - 1) / down + 1;
        int width = (int)(long.Min(_largest.Width, _side * _side / (height + _margin)) - _margin);
        return toSeq(from top in Enumerable.Sequence(part.Top, part.Bottom - 1, height)
                     from left in Enumerable.Sequence(part.Left, part.Right - 1, width)
                     select Rectangle.Intersect(part, new Rectangle(left, top, width, height))).Strict();
    }

    [Description("The window a part is drawn in, which starts on the grid of the effects")]
    public Rectangle Around(Rectangle part)
        => Rectangle.FromLTRB(
            int.Max(0, part.Left - Reach.Pixels) / Reach.Grid * Reach.Grid, int.Max(0, part.Top - Reach.Pixels) / Reach.Grid * Reach.Grid,
            (int)long.Min(Extent.Width, ((long)part.Right + Reach.Pixels + Reach.Grid - 1L) / Reach.Grid * Reach.Grid),
            (int)long.Min(Extent.Height, ((long)part.Bottom + Reach.Pixels + Reach.Grid - 1L) / Reach.Grid * Reach.Grid));

    [Description("Pictures drawn together as they are read, by a function that is given a part and the window around it. Where windows overlap far, more rows are drawn at once than are asked for")]
    public Fin<Seq<PixelStream>> Streams(Rectangle shown, Seq<PixelContent> contents, Func<Rectangle, Rectangle, IO<Seq<PixelFrame>>> draw) {
        Atom<Option<(Rectangle Part, Seq<PixelFrame> Frames)>> latest = Atom(Option<(Rectangle Part, Seq<PixelFrame> Frames)>.None);
        int ahead = int.Max(1, (int)long.Min(2L * Reach.Pixels, HeldBytes / (16L * shown.Width * int.Max(1, contents.Count))));
        return contents.Map((content, index) => new PixelStream(Extent, shown, content, region =>
            from drawn in latest.ValueIO
            from frames in drawn.Filter(row => row.Part.Contains(region)).Match(
                Some: static row => IO.pure(row.Frames),
                None: () => {
                    Rectangle part = region with { Height = int.Clamp(ahead, region.Height, shown.Bottom - region.Y) };
                    return Joined(part).Bind(made => latest.SwapIO(_ => Some((part, made))).Map(_ => made));
                })
            select frames[index]).Rebased()).Traverse(identity).As().Map(static streams => streams.Strict());

        IO<Seq<PixelFrame>> Joined(Rectangle part)
            => from size in IO.lift(PixelExtent.Validated(part.Width, part.Height))
               from rows in Cells(part).MapM(cell => draw(cell, Around(cell)).Map(frames => (Cell: cell, Frames: frames)))
               select contents.Map((content, index) => new PixelFrame(part.Location, size, Extent, content, block => rows.Iter(row =>
                   row.Frames[index].View.Span.CopyTo(MemoryMarshal.Cast<float, Vector4>(block).AsSpan2D(size.Height, size.Width)
                       .Slice(row.Cell.Y - part.Y, row.Cell.X - part.X, row.Cell.Height, row.Cell.Width))))).Strict();
    }
}

[Description("A picture read from its source in windows, beside a small one of all of it for effects that read far")]
file sealed record WindowedPicture(PixelStream Whole, (Picture Input, PixelExtent Extent) Overview, IRenderer Renderer, EffectFiles Files) {
    private ColorEncoding Stated { get; } = Whole.Content.Encoding.IfNone(ColorEncoding.Srgb);

    private EffectContext Start => new(Whole.Extent, Stated.Gamut, DisplayDevice.Srgb) {
        Denoiser = Some<Func<GuidePrefilter, Fin<EffectReach>>>(Renderer.Reach), Reads = Some<Func<PictureStep, Fin<EffectReach>>>(Renderer.Reach),
    };

    [Description("The picture after a chain, in the encoding its file states, or as the next effect finds it")]
    internal IO<PixelStream> Through(EffectChain chain, bool finished)
        => !finished && chain.Effects.IsEmpty ? IO.pure(Whole.Converted(Start.Encoding))
            : from settled in chain.Settled(Renderer, before => Through(before, finished: false))
              from graph in settled.Graph(Lit(new Picture.Frame()), Start, Files)
              from reach in IO.lift(graph.Reach.ToFin(Fault.Of(ImagingReason.Unsupported, graph.Unbounded.Map(static effect => effect.Kind.Key).Distinct().Strict())))
              from windows in IO.lift(EffectWindows.Of(Whole.Extent, reach, Renderer.Largest))
              let ended = finished && !graph.Context.DisplayReferred ? Stated : graph.Context.Encoding
              let content = Shown(graph, ended, Whole.Window).Content.Encoded(Some(ended))
              from streams in IO.lift(windows.Streams(Whole.Window, [content], (part, window) => Drawn(settled, ended, part, window)))
              select streams[0];

    private IO<Seq<PixelFrame>> Drawn(EffectChain chain, ColorEncoding ended, Rectangle part, Rectangle window)
        => from size in IO.lift(PixelExtent.Validated(window.Width, window.Height))
           from shown in IO.lift(PixelExtent.Validated(part.Width, part.Height))
           from pixels in Whole.Cut(window)
           from graph in chain.Graph(Lit(Picture.Of(pixels.Rebased())), Start with {
               Extent = size,
               Window = Some((Whole.Extent, window.Location)),
               Overview = Some((Lit(Overview.Input), Start with { Extent = Overview.Extent })),
           }, Files)
           from drawn in Renderer.Rendered(Shown(graph, ended, part with { X = part.X - window.X, Y = part.Y - window.Y }), shown)
           select Seq(drawn.As(drawn.Content.Encoded(Some(ended))));

    private Picture Lit(Picture picture) => new Picture.Point(picture, Stated.To(Start.Encoding));

    private static Picture Shown(EffectGraph graph, ColorEncoding ended, Rectangle part) => new Picture.Filtered(graph.Root.Converted(graph.Context.Encoding, ended), new ImageFilter.Crop(part));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class PixelStreamEffects {
    extension(PixelStream picture) {
        [Description("The picture through effects, drawn a window at a time as it is read, so one larger than memory is cleaned, graded and saved. An effect that needs all of it at once is refused by its key")]
        public IO<PixelStream> With(IRenderer renderer, params Seq<IEffect> effects) => picture.With(renderer, EffectCatalog.Standard.Chain(effects));

        public IO<PixelStream> With(IRenderer renderer, Fin<EffectChain> chain)
            => from effects in IO.lift(chain)
               from whole in IO.lift(picture.Rebased())
               from size in IO.lift(EffectContext.OverviewOf(whole.Extent))
               from small in IO.lift(whole.Reduced(size))
               from key in IO.lift(static () => MemoryMarshal.Read<UInt128>(Guid.NewGuid().ToByteArray()))
               from drawn in new WindowedPicture(whole, (Picture.Of(small, key), size), renderer, EffectFiles.Create()).Through(effects, finished: true)
               select drawn;
    }
}

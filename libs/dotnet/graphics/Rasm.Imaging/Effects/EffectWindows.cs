using System.ComponentModel;
using System.Drawing;
using System.IO.Hashing;
using System.Numerics;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Files;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Reconstruction;
using Rasm.Storage.Digests;
using Rasm.Traversals;

namespace Rasm.Imaging.Effects;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Windows a picture too large to draw at once is drawn in, each as far past the part it gives as the effects read. Parts of a picture made smaller each way count its pixels")]
internal sealed record EffectWindows {
    private const long HeldBytes = 1L << 30;

    private readonly PixelExtent _largest;
    private readonly long _margin;
    private readonly long _side;

    private EffectWindows(PixelExtent extent, EffectReach reach, PixelExtent largest, int reduction) {
        (Extent, Reach, Reduction, _largest, _margin) = (extent, reach, reduction, largest, 2L * (reach.Pixels + reach.Grid - 1L));
        _side = long.Min(long.Min(largest.Width, largest.Height), long.Max((long)double.Sqrt(WindowedPicture.DrawnPixels), _margin + _margin / 2L));
    }

    [Description("Size of the whole picture")]
    internal PixelExtent Extent { get; }

    [Description("Every part of it")]
    internal Rectangle Parts => new(0, 0, (Extent.Width + Reduction - 1) / Reduction, (Extent.Height + Reduction - 1) / Reduction);
    internal EffectReach Reach { get; }
    internal int Reduction { get; }

    [Description("Refused where one window would be larger than a renderer draws at once")]
    internal static Fin<EffectWindows> Of(PixelExtent extent, EffectReach reach, PixelExtent largest, int reduction = 1) {
        EffectWindows windows = new(extent, reach | new EffectReach(0, reduction), largest, reduction);
        return Fault.Unless(windows._side - windows._margin >= reduction, ImagingReason.Oversize, reach).Map(_ => windows);
    }

    [Description("Parts that cover one without overlap, each small enough for one window")]
    internal Seq<Rectangle> Cells(Rectangle part) {
        int down = (int)((part.Height - 1L) / ((_side - _margin) / Reduction) + 1L);
        int height = (part.Height - 1) / down + 1;
        int width = (int)((long.Min(_largest.Width, _side * _side / ((long)height * Reduction + _margin)) - _margin) / Reduction);
        return toSeq(from top in Enumerable.Sequence(part.Top, part.Bottom - 1, height)
                     from left in Enumerable.Sequence(part.Left, part.Right - 1, width)
                     select Rectangle.Intersect(part, new Rectangle(left, top, width, height))).Strict();
    }

    [Description("The window a part is drawn in, which starts on the grid of the effects")]
    internal Rectangle Around(Rectangle part)
        => Rectangle.FromLTRB(
            Before(part.Left), Before(part.Top),
            (int)long.Min(Extent.Width, After(part.Right)), (int)long.Min(Extent.Height, After(part.Bottom)));

    [Description("Place of a part in its window")]
    internal Rectangle Within(Rectangle part, Rectangle window) => part with { X = part.X - window.X / Reduction, Y = part.Y - window.Y / Reduction };

    private int Before(int side) => int.Max(0, side * Reduction - Reach.Pixels) / Reach.Grid * Reach.Grid;

    private long After(int side) => ((long)side * Reduction + Reach.Pixels + Reach.Grid - 1L) / Reach.Grid * Reach.Grid;

    [Description("Pictures drawn together as they are read, by a function that is given a part and the window around it. Where windows overlap far, more rows are drawn at once than are asked for")]
    internal Fin<Seq<PixelReader>> Streams(Rectangle shown, Seq<PixelContent> contents, Func<Rectangle, Rectangle, IO<Seq<PixelFrame>>> draw) {
        Atom<Option<(Rectangle Part, Seq<PixelFrame> Frames)>> latest = Atom(Option<(Rectangle Part, Seq<PixelFrame> Frames)>.None);
        int ahead = int.Max(1, (int)long.Min(2L * Reach.Pixels, HeldBytes / (16L * shown.Width * int.Max(1, contents.Count))));
        return from whole in PixelExtent.Validated(Parts.Width, Parts.Height)
               from streams in contents.Map((content, index) => new PixelReader(whole, shown, content, region => Read(whole, region).Map(frames => frames[index])).Rebased()).Traverse(identity).As()
               select streams.Strict();

        IO<Seq<PixelFrame>> Read(PixelExtent whole, Rectangle region)
            => latest.ValueIO.Bind(drawn => drawn.Filter(row => row.Part.Contains(region)).Match(
                Some: static row => IO.pure(row.Frames),
                None: () => {
                    Rectangle part = region with { Height = int.Clamp(ahead, region.Height, shown.Bottom - region.Y) };
                    return Joined(whole, part).Bind(made => latest.SwapIO(_ => Some((part, made))).Map(_ => made));
                }));

        IO<Seq<PixelFrame>> Joined(PixelExtent whole, Rectangle part)
            => from size in IO.lift(PixelExtent.Validated(part.Width, part.Height))
               from rows in Cells(part).MapM(cell => draw(cell, Around(cell)).Map(frames => (Cell: cell, Frames: frames)))
               select contents.Map((content, index) => new PixelFrame(part.Location, size, whole, content, block => {
                   Span2D<Vector4> pixels = MemoryMarshal.Cast<float, Vector4>(block).AsSpan2D(size.Height, size.Width);
                   foreach ((Rectangle cell, Seq<PixelFrame> frames) in rows)
                       frames[index].View.Span.CopyTo(pixels.Slice(cell.Y - part.Y, cell.X - part.X, cell.Height, cell.Width));
               })).Strict();
    }
}

[Description("A picture of any size that a chain of effects draws in windows, which come out as they do in the whole. Open gives what the chain starts from in a window: the picture, what is known of it and its pixels. Without a window it gives that for all of the picture, whose pixels nothing reads. Read gives the picture as its first effect finds it")]
public sealed record WindowedPicture(PixelExtent Extent, IRenderer Renderer, EffectFiles Files,
    Func<Option<Rectangle>, IO<(Picture Input, EffectContext Context, FramePixels Pixels)>> Open, IO<PixelReader> Read) {
    internal const long DrawnPixels = 1L << 26;

    private static readonly PixelContent s_numbers = new PixelContent.Values();

    private Rectangle Whole => new(0, 0, Extent.Width, Extent.Height);

    [Description("Whether a picture is small enough to be drawn at once")]
    public static bool Fits(PixelExtent extent, IRenderer renderer)
        => (long)extent.Width * extent.Height <= DrawnPixels && extent.Width <= renderer.Largest.Width && extent.Height <= renderer.Largest.Height;

    [Description("Refuses a chain one of whose effects needs all of the picture at once, and names it")]
    public IO<Unit> Accepts(EffectChain chain) => Planned(chain, None).Map(static _ => unit);

    [Description("Part of the picture after a chain, as the pictures chosen of its graph. Each is drawn a window at a time as it is read")]
    public IO<(Seq<PixelReader> Pictures, T Value)> Through<T>(EffectChain chain, Rectangle part, Func<EffectGraph, Fin<(Seq<(Picture Pass, ColorEncoding Encoding)> Pictures, T Value)>> choose)
        => from accepted in Accepts(chain)
           from name in IO.lift(static () => MemoryMarshal.Read<UInt128>(Guid.NewGuid().ToByteArray()))
           let sweeps = Sweeping(name, Atom(HashMap<UInt128, Seq<PixelFrame>>()))
           from settled in chain.Settled(Renderer, before => !before.Effects.Exists(static effect => effect.Runs) ? Read
               : Through(before, Whole, static graph => Fin.Succ((Seq((graph.Root, graph.Context.Encoding)), unit))).Map(static through => through.Pictures[0]))
           from planned in Planned(settled, sweeps)
           from chosen in IO.lift(choose(planned.Graph))
           from streams in IO.lift(planned.Windows.Streams(part, chosen.Pictures.Map(picture => Cut(picture.Pass, part).Content.Encoded(Some(picture.Encoding))).Strict(), (cell, window) =>
               Drawn(settled, window, planned.Windows.Within(cell, window), sweeps, graph => choose(graph).Map(static found => found.Pictures.Map(static picture => (picture.Pass, Some(picture.Encoding)))))))
           select (streams, chosen.Value);

    // --- [WINDOWS]

    private IO<(EffectGraph Graph, EffectWindows Windows)> Planned(EffectChain chain, Option<Func<EffectGraph, UInt128, EffectSweep, Seq<Picture>>> sweeps, Option<EffectSweep> made = default)
        => from opened in Open(None)
           from graph in chain.Graph(opened.Input, Known(opened.Context, sweeps), Files)
           from reach in IO.lift(graph.Reach.ToFin(Fault.Of(ImagingReason.Unsupported, graph.Unbounded.Map(static effect => effect.Kind.Key).Distinct().Strict())))
           from windows in IO.lift(EffectWindows.Of(Extent, made.Fold(reach, static (held, sweep) => held + sweep.Reach), Renderer.Largest, made.Map(static sweep => sweep.Reduction).IfNone(1)))
           select (graph, windows);

    private EffectContext Known(EffectContext context, Option<Func<EffectGraph, UInt128, EffectSweep, Seq<Picture>>> sweeps)
        => context with {
            Reads = Some<Func<PictureStep, Fin<EffectReach>>>(step => Renderer.Reach(step, Extent)),
            Denoiser = Some<Func<GuidePrefilter, Fin<EffectReach>>>(Renderer.Reach),
            Sweeps = sweeps,
        };

    [Description("What a step makes of all of the picture, as pictures that are drawn part by part once a window reads them, and then kept for the others")]
    private Option<Func<EffectGraph, UInt128, EffectSweep, Seq<Picture>>> Sweeping(UInt128 name, Atom<HashMap<UInt128, Seq<PixelFrame>>> held) {
        Option<Func<EffectGraph, UInt128, EffectSweep, Seq<Picture>>> sweeps = Some<Func<EffectGraph, UInt128, EffectSweep, Seq<Picture>>>(Swept);
        return sweeps;

        Seq<Picture> Swept(EffectGraph graph, UInt128 key, EffectSweep sweep) {
            UInt128 named = new XxHash128().Integer(name).Integer(key).Integer(sweep.Reduction).GetCurrentHashAsUInt128();
            return toSeq(Range(0, sweep.Count)).Map(Picture (index) => new Picture.Image(new PixelSource.Deferred(
                new XxHash128().Integer(named).Integer(index).GetCurrentHashAsUInt128(), s_numbers, Kept(graph, named, sweep).Map(frames => (PixelReader)frames[index])))).Strict();
        }

        IO<Seq<PixelFrame>> Kept(EffectGraph graph, UInt128 named, EffectSweep sweep)
            => held.ValueIO.Bind(known => known.Find(named).Match(Some: IO.pure, None: () => Made(graph, sweep).Bind(frames => held.SwapIO(kept => kept.AddOrUpdate(named, frames)).Map(_ => frames))));

        IO<Seq<PixelFrame>> Made(EffectGraph graph, EffectSweep sweep)
            => from planned in Planned(graph.Before, sweeps, Some(sweep))
               let windows = planned.Windows
               from streams in IO.lift(windows.Streams(windows.Parts, toSeq(Enumerable.Repeat(s_numbers, sweep.Count)).Strict(), (cell, window) =>
                   Drawn(graph.Before, window, windows.Within(cell, window), sweeps, before =>
                       from found in before.Standing(graph.Context.Number)
                       from pictures in sweep.Made(found.Input, found.Context)
                       select pictures.Map(static picture => (picture, Option<ColorEncoding>.None)))))
               from frames in streams.MapM(static stream => stream.Cut())
               select frames;
    }

    private IO<Seq<PixelFrame>> Drawn(EffectChain chain, Rectangle window, Rectangle shown, Option<Func<EffectGraph, UInt128, EffectSweep, Seq<Picture>>> sweeps,
        Func<EffectGraph, Fin<Seq<(Picture Pass, Option<ColorEncoding> Encoding)>>> choose)
        => from size in IO.lift(PixelExtent.Validated(shown.Width, shown.Height))
           from opened in Open(Some(window))
           from graph in chain.Graph(opened.Input, Known(opened.Context, sweeps), Files)
           from pictures in IO.lift(choose(graph))
           from frames in pictures.MapM(picture => Renderer.Rendered(Cut(picture.Pass, shown), opened.Pixels with { Extent = size }).Map(frame => frame.As(frame.Content.Encoded(picture.Encoding))))
           select frames;

    private static Picture Cut(Picture pass, Rectangle part) => new Picture.Filtered(pass, new ImageFilter.Crop(part));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class PixelReaderEffects {
    extension(PixelReader picture) {
        [Description("The picture through effects, drawn a window at a time as it is read, so one larger than memory is cleaned, graded and saved. An effect that needs all of it at once is refused by its key")]
        public IO<PixelReader> With(IRenderer renderer, params Seq<IEffect> effects) => picture.With(renderer, EffectCatalog.Standard.Chain(effects));

        public IO<PixelReader> With(IRenderer renderer, Fin<EffectChain> chain) {
            return from effects in IO.lift(chain)
                   from whole in IO.lift(picture.Rebased())
                   let stated = whole.Content.Encoding.IfNone(ColorEncoding.Srgb)
                   let start = new EffectContext(whole.Extent, stated.Gamut, DisplayDevice.Srgb)
                   from size in IO.lift(EffectContext.OverviewOf(whole.Extent))
                   from small in IO.lift(whole.Reduced(size))
                   from key in IO.lift(static () => MemoryMarshal.Read<UInt128>(Guid.NewGuid().ToByteArray()))
                   let known = start with { Overview = Some((Lit(Picture.Of(small, key), stated, start), start with { Extent = size })) }
                   from drawn in new WindowedPicture(whole.Extent, renderer, EffectFiles.Create(), window => window.Match(
                       Some: area => Opened(whole, stated, known, area),
                       None: () => IO.pure((Lit(new Picture.Frame(), stated, start), start, new FramePixels(whole.Extent)))), IO.pure(whole.Converted(start.Encoding)))
                       .Through(effects, whole.Window, graph => {
                           ColorEncoding ended = graph.Context.DisplayReferred ? graph.Context.Encoding : stated;
                           return Fin.Succ((Seq((graph.Root.Converted(graph.Context.Encoding, ended), ended)), unit));
                       })
                   select drawn.Pictures[0];

            static IO<(Picture Input, EffectContext Context, FramePixels Pixels)> Opened(PixelReader whole, ColorEncoding stated, EffectContext known, Rectangle area)
                => from size in IO.lift(PixelExtent.Validated(area.Width, area.Height))
                   from pixels in whole.Cut(area)
                   select (Lit(new Picture.Frame(), stated, known), known with { Extent = size, Window = Some((whole.Extent, area.Location)) }, new FramePixels(size) { Frame = pixels.Rebased() });

            static Picture Lit(Picture given, ColorEncoding stated, EffectContext start) => new Picture.Transformed(given, stated.To(start.Encoding));
        }
    }
}

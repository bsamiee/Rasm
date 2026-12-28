using System.ComponentModel;
using System.Drawing;
using System.Numerics;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Buffers;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Documents;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.Frames;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class FramePlanes {
    public static PixelContent Light(Gamut working) => new PixelContent.Colors(AlphaConvention.Associated, new ColorEncoding(working, new Transfer.Linear()));

    extension(ChannelReader reader) {
        [Description("Part of a channel read straight into the frame. A lone value fills all three colors, and what holds no alpha is opaque")]
        public Fin<PixelFrame> Plane(RenderChannel.Standard channel, PixelContent content, Rectangle area)
            => from whole in PixelExtent.Validated(reader.Size.Width, reader.Size.Height)
               from part in PixelExtent.Validated(area.Width, area.Height)
               from read in Try.lift(() => new PixelFrame(area.Location, part, whole, content, block => {
                   int lanes = channel.PixelBytes / sizeof(float);
                   int count = area.Width * area.Height;
                   using MemoryOwner<float>? packed = lanes is 4 ? null : MemoryOwner<float>.Allocate(count * lanes);
                   Span<float> samples = packed is null ? block : packed.Span;
                   ignore(reader.Read(channel, area, samples.AsSpan2D(area.Height, area.Width * lanes)).ThrowIfFail());
                   if (packed is not null) Woven(samples.AsSpan2D(count, lanes), block.AsSpan2D(count, 4));
               })).Run()
               select read;
    }

    private static void Woven(Span2D<float> samples, Span2D<float> rgba) {
        samples.GetColumn(0).CopyTo(rgba.GetColumn(0));
        samples.GetColumn(samples.Width is 1 ? 0 : 1).CopyTo(rgba.GetColumn(1));
        samples.GetColumn(samples.Width - 1).CopyTo(rgba.GetColumn(2));
        rgba.GetColumn(3).Fill(1f);
    }

    extension(IRenderedFrame frame) {
        [Description("Gamut the light was saved or captured in, none for one Rhino still holds")]
        public Option<Gamut> Working => frame.Source switch { FrameSource source => source.Working, FrameArchive archive => archive.Working, _ => None };

        [Description("Part of a channel, placed where it lies in the whole picture")]
        public IO<PixelFrame> Plane(RenderChannel.Standard channel, PixelContent content, Option<Rectangle> region = default)
            => from size in frame.Size
               from area in IO.lift(RenderRegion.Within(size, region))
               from extent in IO.lift(PixelExtent.Validated(size.Width, size.Height))
               from part in IO.lift(PixelExtent.Validated(area.Width, area.Height))
               from read in frame switch {
                   FrameSource source => IO.lift(source.Plane(channel.Channel).Map(plane => area == plane.Window ? plane.As(content)
                       : new PixelFrame(area.Location, part, extent, content, pixels => plane.View.Span.Slice(area.Y, area.X, area.Height, area.Width)
                           .CopyTo(MemoryMarshal.Cast<float, Vector4>(pixels))))),
                   FrameArchive archive => archive.Plane(channel, area).Map(plane => plane.As(content)),
                   RenderFrame live => live.Read(reader => reader.Plane(channel, content, area)),
                   _ => from pixels in frame.Read(channel.Channel, area)
                        from aligned in guard<Error>(pixels.Height == area.Height && pixels.Width == 4 * area.Width,
                            () => Fault.Of(RhinoReason.Mismatched, (channel, area, pixels.Width, pixels.Height)))
                        select new PixelFrame(area.Location, part, extent, content, block => pixels.Span.CopyTo(block)),
               }
               select read;

        internal IO<Memory2D<float>> Samples(RenderWindow.StandardChannels channel, Option<Rectangle> region)
            => frame.Plane(new RenderChannel.Standard(channel), new PixelContent.Values(), region)
                .Map(static plane => new Memory2D<float>(plane.Block.ToArray(), plane.Size.Height, 4 * plane.Size.Width));

        [Description("A channel read a part at a time")]
        public IO<PixelStream> Stream(RenderChannel.Standard channel, PixelContent content)
            => from size in frame.Size
               from extent in IO.lift(PixelExtent.Validated(size.Width, size.Height))
               select PixelStream.Declared(extent, content) with { Read = region => frame.Plane(channel, content, region) };
    }
}

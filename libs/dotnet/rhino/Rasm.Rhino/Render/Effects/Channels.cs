using System.Drawing;
using System.Runtime.Versioning;
using CommunityToolkit.HighPerformance;
using Metal;
using ObjCRuntime;
using Rhino.Display;
using Rhino.Render;
using Rhino.Render.PostEffects;

namespace Rasm.Rhino.Render.Effects;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Channels {

    // --- [IDENTITY]

    public static Rectangle Extent(PostEffectPipeline pipeline) => new(default, pipeline.Dimensions());

    public static Guid[] Required(Seq<RenderWindow.StandardChannels> channels) =>
        [.. RenderWindow.StandardChannels.RGBA.Cons(channels).Distinct().Map(RenderWindow.ChannelId)];

    public static Seq<RenderWindow.StandardChannels> Components(RenderWindow.StandardChannels channel) =>
        channel switch {
            RenderWindow.StandardChannels.None => [],
            RenderWindow.StandardChannels.RGBA => [RenderWindow.StandardChannels.Red, RenderWindow.StandardChannels.Green, RenderWindow.StandardChannels.Blue, RenderWindow.StandardChannels.Alpha],
            RenderWindow.StandardChannels.RGB => [RenderWindow.StandardChannels.Red, RenderWindow.StandardChannels.Green, RenderWindow.StandardChannels.Blue],
            RenderWindow.StandardChannels.NormalXYZ => [RenderWindow.StandardChannels.NormalX, RenderWindow.StandardChannels.NormalY, RenderWindow.StandardChannels.NormalZ],
            RenderWindow.StandardChannels.AlbedoRGB => [RenderWindow.StandardChannels.AlbedoRed, RenderWindow.StandardChannels.AlbedoGreen, RenderWindow.StandardChannels.AlbedoBlue],
            _ => [channel],
        };

    // --- [TEXTURES]

    [SupportedOSPlatform("macos27.0")]
    public static Fin<IMTLTexture> Texture(PostEffectChannel channel) {
        using RenderWindow.ChannelGPU? gpu = channel.GPU();
        return from held in Conversions.Required(gpu, subject: channel.Id)
               from metal in Fault.Unless(held.DisplayTechnology is DisplayTechnology.Metal, RhinoReason.Unsupported, (channel.Id, held.DisplayTechnology))
               from texture in Conversions.Required(Runtime.GetINativeObject<IMTLTexture>(held.TextureHandleMetal(), owns: true), subject: channel.Id)
               select texture;
    }

    // --- [PIXELS]

    public static Fin<Memory2D<float>> Read(RenderWindow.Channel cpu, Rectangle rect) {
        int size = cpu.PixelSize();
        int components = size / sizeof(float);
        return from order in size switch {
            sizeof(float) => Fin.Succ(ComponentOrders.Irrelevant),
            3 * sizeof(float) => ComponentOrders.RGB,
            4 * sizeof(float) => ComponentOrders.RGBA,
            _ => Fault.Of(RhinoReason.Unsupported, size),
        }
               from inside in Fault.Unless(
                   rect is { Width: > 0, Height: > 0 } && Rectangle.Intersect(new Rectangle(0, 0, cpu.Width, cpu.Height), rect) == rect
                       && (long)rect.Width * rect.Height <= System.Array.MaxLength / components && rect.Width <= int.MaxValue / (components * sizeof(float)),
                   RhinoReason.Outside, (rect, cpu.Width, cpu.Height))
               select Copied(cpu, rect, components, order);
    }

    public static Memory2D<float> Widened(ReadOnlySpan2D<float> native, int width) {
        float[] rgba = GC.AllocateUninitializedArray<float>(4 * width * native.Height);
        Span2D<float> rows = new(rgba, native.Height, 4 * width);
        int components = native.Width / width;
        for (int y = 0; y < native.Height; y++) {
            Span2D<float> pixels = rows.GetRowSpan(y).AsSpan2D(width, 4);
            native.GetRowSpan(y).AsSpan2D(width, components).CopyTo(pixels[.., ..components]);
            Widen(pixels, components);
        }
        return new Memory2D<float>(rgba, native.Height, 4 * width);
    }

    internal static void Widen(Span2D<float> pixels, int components) {
        if (components is 1) {
            pixels[.., ..1].CopyTo(pixels[.., 1..2]);
            pixels[.., ..1].CopyTo(pixels[.., 2..3]);
        }
        if (components < 4) pixels[.., 3..].Fill(1f);
    }

    private static Memory2D<float> Copied(RenderWindow.Channel cpu, Rectangle rect, int components, ComponentOrders order) {
        float[] block = GC.AllocateUninitializedArray<float>(components * rect.Width * rect.Height);
        cpu.GetValues(rect, rect.Width * components * sizeof(float), order, ref block);
        return new Memory2D<float>(block, rect.Height, components * rect.Width);
    }
}

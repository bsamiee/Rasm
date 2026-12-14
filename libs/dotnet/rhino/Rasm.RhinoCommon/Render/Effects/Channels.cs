using System.Drawing;
using System.Runtime.CompilerServices;
using System.Runtime.Versioning;
using CommunityToolkit.HighPerformance;
using Metal;
using ObjCRuntime;
using Rasm.RhinoCommon.Render.Sessions;
using Rhino.Display;
using Rhino.Render;
using Rhino.Render.PostEffects;

namespace Rasm.RhinoCommon.Render.Effects;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Channels {

    // --- [IDENTITY]

    internal static Guid Rgba { get; } = RenderWindow.ChannelId(RenderWindow.StandardChannels.RGBA);

    internal static Seq<(RenderWindow.StandardChannels Channel, Guid Id)> Standard { get; } =
        toSeq(Enum.GetValues<RenderWindow.StandardChannels>())
            .Filter(static channel => channel is not RenderWindow.StandardChannels.None)
            .Map(static channel => (channel, RenderWindow.ChannelId(channel)))
            .Strict();

    public static Guid[] Required(Seq<Guid> channels) => [.. Rgba.Cons(channels).Distinct()];

    public static Seq<RenderWindow.StandardChannels> Components(RenderWindow.StandardChannels channel)
        => channel switch {
            RenderWindow.StandardChannels.None => [],
            RenderWindow.StandardChannels.RGBA => [RenderWindow.StandardChannels.Red, RenderWindow.StandardChannels.Green, RenderWindow.StandardChannels.Blue, RenderWindow.StandardChannels.Alpha],
            RenderWindow.StandardChannels.RGB => [RenderWindow.StandardChannels.Red, RenderWindow.StandardChannels.Green, RenderWindow.StandardChannels.Blue],
            RenderWindow.StandardChannels.NormalXYZ => [RenderWindow.StandardChannels.NormalX, RenderWindow.StandardChannels.NormalY, RenderWindow.StandardChannels.NormalZ],
            RenderWindow.StandardChannels.AlbedoRGB => [RenderWindow.StandardChannels.AlbedoRed, RenderWindow.StandardChannels.AlbedoGreen, RenderWindow.StandardChannels.AlbedoBlue],
            _ => [channel],
        };

    // --- [TEXTURES]

    [SupportedOSPlatform("macos")]
    public static Fin<IMTLTexture> Texture(PostEffectChannel channel) {
        using RenderWindow.ChannelGPU? gpu = channel.GPU();
        return from held in Conversions.Required(gpu, subject: channel.Id)
               from metal in Fault.Unless(held.DisplayTechnology is DisplayTechnology.Metal, RhinoReason.Unsupported, (channel.Id, held.DisplayTechnology))
               from texture in Conversions.Required(Runtime.GetINativeObject<IMTLTexture>(held.TextureHandleMetal(), owns: true), subject: channel.Id)
               select texture;
    }

    // --- [PIXELS]

    [SupportedOSPlatform("macos")]
    internal static unsafe Fin<Memory2D<byte>> Read(PostEffectChannel channel, RenderChannel.Custom declared, Rectangle region)
        => PixelBlocks.Read<byte>(declared, region, declared.PixelSize, (buffer, pixels) => {
            rasm_rhino_status status = NativeMethods.rasm_rhino_post_effect_channel_read((void*)ChannelPointer(channel), buffer, pixels);
            GC.KeepAlive(channel);
            return status;
        });

    public static Fin<Memory2D<float>> Read(RenderWindow.Channel cpu, Rectangle rect)
        => from inside in Fault.Unless(
               rect is { X: >= 0, Y: >= 0, Width: > 0, Height: > 0 } && (long)rect.X + rect.Width <= cpu.Width && (long)rect.Y + rect.Height <= cpu.Height,
               RhinoReason.OutOfRange, (rect, cpu.Width, cpu.Height))
           from pixel in cpu.PixelSize() switch {
               sizeof(float) => Fin.Succ((Bytes: sizeof(float), Order: ComponentOrders.Irrelevant)),
               3 * sizeof(float) => (3 * sizeof(float), ComponentOrders.RGB),
               4 * sizeof(float) => (4 * sizeof(float), ComponentOrders.RGBA),
               var size => Fault.Of(RhinoReason.Unsupported, size),
           }
           from samples in OperatingSystem.IsMacOSVersionAtLeast(27) && Session.Native.IsSucc
               ? NativeSamples(cpu, rect, pixel.Bytes)
               : PortableSamples(cpu, rect, pixel.Bytes, pixel.Order)
           select samples;

    [SupportedOSPlatform("macos")]
    private static unsafe Fin<Memory2D<float>> NativeSamples(RenderWindow.Channel cpu, Rectangle rect, int pixelBytes)
        => PixelBlocks.Read<float>(rect, rect, pixelBytes, (buffer, pixels) => {
            rasm_rhino_status status = NativeMethods.rasm_rhino_render_channel_read((void*)ConstPointer(cpu), buffer, pixels);
            GC.KeepAlive(cpu);
            return status;
        });

    private static Fin<Memory2D<float>> PortableSamples(RenderWindow.Channel cpu, Rectangle rect, int pixelBytes, ComponentOrders order) {
        int width = rect.Width * (pixelBytes / sizeof(float));
        float[] samples = GC.AllocateUninitializedArray<float>(checked(width * rect.Height));
        cpu.GetValues(rect, rect.Width * pixelBytes, order, ref samples);
        return new Memory2D<float>(samples, rect.Height, width);
    }

    // --- [INTEROP]

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "get_CppPointer")]
    private static extern nint ChannelPointer(PostEffectChannel channel);

    [UnsafeAccessor(UnsafeAccessorKind.Method)]
    private static extern nint ConstPointer(RenderWindow.Channel channel);
}

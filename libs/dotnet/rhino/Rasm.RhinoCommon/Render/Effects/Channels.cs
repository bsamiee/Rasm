using System.Drawing;
using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Helpers;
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

    // --- [BLOCKS]

    internal delegate rasm_rhino_status PixelRead(rasm_rhino_pixel_buffer* buffer, byte* pixels);

    [SupportedOSPlatform("macos")]
    internal static unsafe Fin<Memory2D<byte>> Read(PostEffectChannel channel, RenderChannel.Custom declared, Rectangle region)
        => ReadBlock<byte>(declared, region, declared.PixelSize, (buffer, pixels) => {
            rasm_rhino_status status = NativeMethods.rasm_rhino_post_effect_channel_read((void*)ChannelPointer(channel), buffer, pixels);
            GC.KeepAlive(channel);
            return status;
        });

    [SupportedOSPlatform("macos")]
    internal static unsafe Fin<Memory2D<T>> ReadBlock<T>(object subject, Rectangle region, int pixelBytes, PixelRead read) where T : unmanaged
        => from valid in Fault.Unless(region is { X: >= 0, Y: >= 0, Width: > 0, Height: > 0 } && pixelBytes > 0, RhinoReason.OutOfRange, (region, pixelBytes))
           let stride = (long)region.Width * pixelBytes
           let width = stride / sizeof(T)
           from bounded in Fault.Unless(stride <= int.MaxValue && width <= System.Array.MaxLength / region.Height, RhinoReason.OutOfRange, (region, pixelBytes))
           let block = GC.AllocateUninitializedArray<T>((int)width * region.Height)
           from copied in Native.Invoke<Unit>(subject, (_, _) => {
               rasm_rhino_pixel_buffer buffer = Buffer(region, pixelBytes, (int)stride, stride * region.Height);
               fixed (T* first = block)
                   return read(&buffer, (byte*)first);
           })
           select new Memory2D<T>(block, region.Height, (int)width);

    internal static rasm_rhino_pixel_buffer Buffer(Rectangle region, int pixelBytes, int stride, long count) => new() {
        region = new rasm_rhino_pixel_region { x = region.X, y = region.Y, width = region.Width, height = region.Height },
        pixel_size = (uint)pixelBytes,
        stride = (nuint)stride,
        count = (nuint)count,
    };

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "get_CppPointer")]
    private static extern nint ChannelPointer(PostEffectChannel channel);

    [UnsafeAccessor(UnsafeAccessorKind.Method)]
    private static extern nint ConstPointer(RenderWindow.Channel channel);

    // --- [SAMPLES]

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
        => ReadBlock<float>(rect, rect, pixelBytes, (buffer, pixels) => {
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

    // --- [LANES]

    internal static Fin<Memory2D<float>> Widened(Seq<(Memory2D<float> Native, int Width)> parts)
        => from first in parts.Head.ToFin(Fault.Of(RhinoReason.Missing, parts.Count))
           let height = first.Native.Height
           let width = first.Width
           from aligned in Fault.Unless(
               parts.ForAll(part => (part.Native.Height, part.Width) == (height, width)),
               RhinoReason.Invalid, parts.Map(static part => (part.Native.Height, part.Width)))
           from sized in Fault.Unless((long)width * height <= System.Array.MaxLength / 4, RhinoReason.OutOfRange, (width, height))
           let lanes = parts.Bind(static part => toSeq(Enumerable.Range(0, part.Native.Width / part.Width)).Map(offset => new Lane(part.Native, offset, part.Native.Width / part.Width))).Strict()
           from pixels in lanes switch {
               [{ Step: 4 }, _, _, _] => Fin.Succ(first.Native),
               [var red, var green, var blue, var alpha] => Interleaved(red, green, blue, alpha, width),
               [var red, var green, var blue] => Interleaved(red, green, blue, Opaque(height), width),
               [var grey] => Interleaved(grey, grey, grey, Opaque(height), width),
               _ => Fault.Of(RhinoReason.Unsupported, lanes.Count),
           }
           select pixels;

    private static Lane Opaque(int height) => new(new Memory2D<float>([.. Enumerable.Repeat(1f, height)], height, 1), Offset: 0, Step: 0);

    private static Memory2D<float> Interleaved(Lane red, Lane green, Lane blue, Lane alpha, int width) {
        Memory2D<float> pixels = new(GC.AllocateUninitializedArray<float>(4 * width * red.Samples.Height), red.Samples.Height, 4 * width);
        ParallelHelper.For(0, pixels.Height, new Interleaving(red, green, blue, alpha, pixels));
        return pixels;
    }

    private readonly record struct Lane(Memory2D<float> Samples, int Offset, int Step) {
        public ReadOnlySpan<float> Row(int y) => Samples.Span.GetRowSpan(y)[Offset..];
    }

    private readonly struct Interleaving(Lane red, Lane green, Lane blue, Lane alpha, Memory2D<float> pixels) : IAction {
        public void Invoke(int i) {
            Span<Vector4> row = MemoryMarshal.Cast<float, Vector4>(pixels.Span.GetRowSpan(i));
            ReadOnlySpan<float> r = red.Row(i);
            ReadOnlySpan<float> g = green.Row(i);
            ReadOnlySpan<float> b = blue.Row(i);
            ReadOnlySpan<float> a = alpha.Row(i);
            for (int x = 0; x < row.Length; x++)
                row[x] = new Vector4(r[red.Step * x], g[green.Step * x], b[blue.Step * x], a[alpha.Step * x]);
        }
    }
}

using System.Drawing;
using System.Runtime.CompilerServices;
using System.Runtime.Versioning;
using CommunityToolkit.HighPerformance;
using Metal;
using ObjCRuntime;
using Rasm.Rhino.Render.Sessions;
using Rhino.Display;
using Rhino.Render;
using Rhino.Render.PostEffects;

namespace Rasm.Rhino.Render.Effects;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Channels {

    // --- [IDENTITY]

    public static Guid[] Required(Seq<Guid> channels)
        => [.. RenderWindow.ChannelId(RenderWindow.StandardChannels.RGBA).Cons(channels).Distinct()];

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

    internal delegate rasm_rhino_status PixelRead(rasm_rhino_pixel_buffer* buffer, byte* pixels);

    [SupportedOSPlatform("macos")]
    internal static unsafe Fin<Memory2D<byte>> Read(PostEffectChannel channel, RenderChannel.Custom declared, Rectangle region)
        => ReadBytes(declared, region, declared.PixelSize, (buffer, pixels) => {
            rasm_rhino_status status = NativeMethods.rasm_rhino_post_effect_channel_read((void*)ChannelPointer(channel), buffer, pixels);
            GC.KeepAlive(channel);
            return status;
        });

    [SupportedOSPlatform("macos")]
    internal static unsafe Fin<Memory2D<byte>> ReadBytes(object subject, Rectangle region, int pixelBytes, PixelRead read)
        => from valid in Fault.Unless(region is { X: >= 0, Y: >= 0, Width: > 0, Height: > 0 } && pixelBytes > 0, RhinoReason.OutOfRange, (region, pixelBytes))
           let stride = (long)region.Width * pixelBytes
           from bounded in Fault.Unless(stride <= System.Array.MaxLength / region.Height, RhinoReason.OutOfRange, (region, pixelBytes))
           let bytes = GC.AllocateUninitializedArray<byte>((int)stride * region.Height)
           from copied in Native.Invoke<Unit>(subject, (_, _) => {
               rasm_rhino_pixel_buffer buffer = Buffer(region, pixelBytes, (int)stride, bytes.Length);
               fixed (byte* first = bytes)
                   return read(&buffer, first);
           })
           select new Memory2D<byte>(bytes, region.Height, (int)stride);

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
                   rect is { X: >= 0, Y: >= 0, Width: > 0, Height: > 0 }
                       && (long)rect.X + rect.Width <= cpu.Width && (long)rect.Y + rect.Height <= cpu.Height
                       && (long)rect.Width * rect.Height <= System.Array.MaxLength / components && rect.Width <= int.MaxValue / (components * sizeof(float)),
                   RhinoReason.OutOfRange, (rect, cpu.Width, cpu.Height))
               from copied in Copied(cpu, rect, size, components, order)
               select copied;
    }

    internal static Fin<Memory2D<float>> Widened(Seq<(Memory2D<float> Native, int Width)> parts)
        => from found in Fault.Unless(!parts.IsEmpty, RhinoReason.Missing, parts.Count)
           let first = parts[0]
           let height = first.Native.Height
           let width = first.Width
           from aligned in Fault.Unless(
               parts.ForAll(part => (part.Native.Height, part.Width) == (height, width)),
               RhinoReason.Invalid, parts.Map(static part => (part.Native.Height, part.Width)))
           from sized in Fault.Unless((long)width * height <= System.Array.MaxLength / 4, RhinoReason.OutOfRange, (width, height))
           select parts.Count is 1 && first.Native.Width == 4L * width ? first.Native : Joined(parts, width, height);

    internal static void Widen(Span2D<float> pixels, int components) {
        if (components is 1)
        {
            pixels[.., ..1].CopyTo(pixels[.., 1..2]);
            pixels[.., ..1].CopyTo(pixels[.., 2..3]);
        }

        if (components < 4)
            pixels[.., 3..].Fill(1f);
    }

    private static Memory2D<float> Joined(Seq<(Memory2D<float> Native, int Width)> parts, int width, int height) {
        (Memory2D<float> Native, int Components)[] sources = [.. parts.Map(part => (part.Native, part.Native.Width / width))];
        float[] rgba = GC.AllocateUninitializedArray<float>(4 * width * height);
        Span2D<float> rows = new(rgba, height, 4 * width);
        for (int y = 0; y < height; y++)
        {
            Span2D<float> pixels = rows.GetRowSpan(y).AsSpan2D(width, 4);
            int offset = 0;
            foreach ((Memory2D<float> native, int components) in sources)
            {
                native.Span.GetRowSpan(y).AsSpan2D(width, components).CopyTo(pixels[.., offset..(offset + components)]);
                offset += components;
            }

            Widen(pixels, offset);
        }

        return new Memory2D<float>(rgba, rows.Height, rows.Width);
    }

    private static unsafe Fin<Memory2D<float>> Copied(RenderWindow.Channel cpu, Rectangle rect, int pixelBytes, int components, ComponentOrders order) {
        int width = components * rect.Width;
        int stride = rect.Width * pixelBytes;
        int count = width * rect.Height;
        if (OperatingSystem.IsMacOSVersionAtLeast(27) && Session.Native.IsSucc)
        {
            float[] block = GC.AllocateUninitializedArray<float>(count);
            rasm_rhino_pixel_buffer buffer = Buffer(rect, pixelBytes, stride, (long)count * sizeof(float));
            fixed (float* first = block)
            {
                rasm_rhino_status status = NativeMethods.rasm_rhino_render_channel_read((void*)ConstPointer(cpu), &buffer, (byte*)first);
                GC.KeepAlive(cpu);
                return status.ToFin(rect, new Memory2D<float>(block, rect.Height, width));
            }
        }

        float[] portable = new float[count];
        cpu.GetValues(rect, stride, order, ref portable);
        return new Memory2D<float>(portable, rect.Height, width);
    }
}

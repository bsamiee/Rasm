using System.Drawing;
using System.Runtime.Versioning;
using CommunityToolkit.HighPerformance;

namespace Rasm.RhinoCommon.Render.Effects;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static unsafe class PixelBlocks {
    internal delegate rasm_rhino_status PixelRead(rasm_rhino_pixel_buffer* buffer, byte* pixels);

    [SupportedOSPlatform("macos")]
    internal static Fin<Memory2D<T>> Read<T>(object subject, Rectangle region, int pixelBytes, PixelRead read) where T : unmanaged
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
}

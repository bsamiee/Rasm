using System.Runtime.Versioning;
using Eto.Drawing;
using Rasm.Skia.Rendering;
using Rasm.Traversals;
using SkiaSharp;
using Vortice.Direct3D;
using Vortice.Direct3D12;
using Vortice.DXGI;

namespace Rasm.Skia.Eto;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class DirectDrawing : IDisposable {
    private readonly IDXGIAdapter1 _adapter;
    private readonly ID3D12Device _device;
    private readonly ID3D12CommandQueue _queue;
    private readonly GRContext _context;
    private readonly SKSurfaceProperties _properties;
    private readonly SKImageInfo _format;

    internal PaintDevice.Ganesh Device { get; }
    internal PaneRenderer Renderer { get; }
    internal bool Lost => _context.IsAbandoned || _device.DeviceRemovedReason.Failure;

    private DirectDrawing(IDXGIAdapter1 adapter, ID3D12Device device, ID3D12CommandQueue queue, GRContext context, SKImageInfo format, SKSurfaceProperties properties) {
        (_adapter, _device, _queue, _context, _properties) = (adapter, device, queue, context, properties);
        _format = format.WithAlphaType(SKAlphaType.Premul);
        Device = new(context);
        Renderer = new PaneRenderer(Device, _format, properties);
    }

    [SupportedOSPlatform("windows")]
    internal static Fin<DirectDrawing> Opened(SKImageInfo format, SKSurfaceProperties properties)
        => (from adapter in use(static () => {
            using IDXGIFactory6 factory = DXGI.CreateDXGIFactory1<IDXGIFactory6>();
            return factory.EnumAdapterByGpuPreference<IDXGIAdapter1>(0, GpuPreference.HighPerformance);
        })
            from hardware in IO.lift(() => Fault.Unless(!adapter.Description1.Flags.HasFlag(AdapterFlags.Software), SkiaReason.Refused, adapter.Description1.Description))
            from device in use(() => D3D12.D3D12CreateDevice<ID3D12Device>(adapter, FeatureLevel.Level_11_0))
            from queue in use(() => device.CreateCommandQueue(CommandListType.Direct))
            from context in use(IO.lift(() => {
                using GRD3DBackendContext backend = new() { Adapter = adapter.NativePointer, Device = device.NativePointer, Queue = queue.NativePointer };
                return Optional(GRContext.CreateDirect3D(backend)).ToFin(Fault.Of(SkiaReason.Refused, nameof(GRContext.CreateDirect3D)));
            }))
            select new DirectDrawing(adapter, device, queue, context, format, properties)).BracketFail().RunSafe();

    internal Fin<bool> Paint(Bitmap target, SKRectI area, float scale, Func<SKCanvas, Seq<ResourceLease>> draw) {
        using SKSurface? surface = SKSurface.Create(_context, budgeted: true, _format.WithSize(area.Size), _properties);
        return Optional(surface).ToFin(Fault.Of(SkiaReason.Refused, area.Size)).Bind(held => {
            using BitmapData data = target.Lock();
            SKCanvas canvas = held.Canvas;
            canvas.Clear(SKColors.Transparent);
            canvas.SetMatrix(data.Flipped ? SKMatrix.CreateScaleTranslation(scale, -scale, -area.Left, area.Bottom)
                : SKMatrix.CreateScaleTranslation(scale, scale, -area.Left, -area.Top));
            Seq<ResourceLease> leases = draw(canvas);
            try {
                SKImageInfo format = RasterSurface.Format(data, new Size(area.Width, area.Height));
                int row = data.Flipped ? target.Height - area.Bottom : area.Top;
                nint first = data.Data + row * data.ScanWidth + area.Left * format.BytesPerPixel;
                return Fault.Unless(held.ReadPixels(format, first, data.ScanWidth, 0, 0), SkiaReason.Unreadable, area).Map(static _ => false);
            } finally {
                ignore(leases.Iter(static lease => lease.Dispose()));
            }
        });
    }

    public void Dispose()
        => Seq(IO.lift(Renderer.Dispose), IO.lift(_context.Dispose), IO.lift(_queue.Dispose), IO.lift(_device.Dispose), IO.lift(_adapter.Dispose)).RunEvery().Run();
}

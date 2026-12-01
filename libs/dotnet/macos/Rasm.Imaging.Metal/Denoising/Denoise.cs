using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Metal;
using MetalPerformanceShaders;
using Microsoft.Win32.SafeHandles;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Metal.Encoding;
using Rasm.Imaging.Metal.PerformanceShaders;
using Rasm.Imaging.Pixels;

[assembly: DefaultDllImportSearchPaths(DllImportSearchPath.AssemblyDirectory)]

namespace Rasm.Imaging.Metal.Denoising;

// --- [TYPES] ---------------------------------------------------------------------------

internal enum OidnError {
    None = 0,
    Unknown = 1,
    InvalidArgument = 2,
    InvalidOperation = 3,
    OutOfMemory = 4,
    UnsupportedHardware = 5,
    Cancelled = 6,
}

// --- [MODELS] --------------------------------------------------------------------------

internal readonly record struct UnitNormals;

internal sealed record OidnFilter(string Type, string Image, Seq<(string Name, bool Value)> Parameters);

// --- [SERVICES] ------------------------------------------------------------------------

internal static partial class Denoise {

    // --- [NATIVES]

    private const string Library = "OpenImageDenoiseMetal";

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    [return: MarshalAs(UnmanagedType.U1)]
    private delegate bool ProgressMonitor(nint userPtr, double n);

    private abstract class Handle(Action<nint> release) : SafeHandleZeroOrMinusOneIsInvalid(ownsHandle: true) {
        protected override bool ReleaseHandle() {
            release(handle);
            return true;
        }
    }

    private sealed class DeviceHandle() : Handle(oidnReleaseDevice);
    private sealed class FilterHandle() : Handle(oidnReleaseFilter);
    private sealed class BufferHandle() : Handle(oidnReleaseBuffer);

    [LibraryImport(Library)]
    [return: MarshalAs(UnmanagedType.U1)]
    private static partial bool oidnIsMetalDeviceSupported(nint device);

    [LibraryImport(Library)] private static partial DeviceHandle oidnNewMetalDevice(in nint commandQueues, int numQueues);
    [LibraryImport(Library)] private static partial void oidnCommitDevice(DeviceHandle device);
    [LibraryImport(Library)] private static partial OidnError oidnGetDeviceError(DeviceHandle device, out nint outMessage);
    [LibraryImport(Library)] private static partial BufferHandle oidnNewSharedBufferFromMetal(DeviceHandle device, nint buffer);
    [LibraryImport(Library, StringMarshalling = StringMarshalling.Utf8)] private static partial FilterHandle oidnNewFilter(DeviceHandle device, string type);

    [LibraryImport(Library, StringMarshalling = StringMarshalling.Utf8)]
    private static partial void oidnSetFilterImage(
        FilterHandle filter, string name, BufferHandle buffer, int format, nuint width, nuint height, nuint byteOffset, nuint pixelByteStride, nuint rowByteStride);

    [LibraryImport(Library, StringMarshalling = StringMarshalling.Utf8)] private static partial void oidnSetFilterBool(FilterHandle filter, string name, [MarshalAs(UnmanagedType.U1)] bool value);
    [LibraryImport(Library, StringMarshalling = StringMarshalling.Utf8)] private static partial void oidnSetFilterInt(FilterHandle filter, string name, DenoiseQuality value);
    [LibraryImport(Library)] private static partial void oidnSetFilterProgressMonitorFunction(FilterHandle filter, nint func, nint userPtr);
    [LibraryImport(Library)] private static partial void oidnCommitFilter(FilterHandle filter);
    [LibraryImport(Library)] private static partial void oidnExecuteFilter(FilterHandle filter);
    [LibraryImport(Library)] private static partial void oidnReleaseDevice(nint device);
    [LibraryImport(Library)] private static partial void oidnReleaseFilter(nint filter);
    [LibraryImport(Library)] private static partial void oidnReleaseBuffer(nint buffer);

    private static Fin<Unit> Status(DeviceHandle device) =>
        oidnGetDeviceError(device, out nint message) switch {
            OidnError.None => unit,
            OidnError.Cancelled => Errors.Cancelled,
            (OidnError.Unknown or OidnError.InvalidArgument or OidnError.InvalidOperation or OidnError.OutOfMemory or OidnError.UnsupportedHardware) and var error =>
                Fault.Of(MetalReason.Refused, (error, Marshal.PtrToStringUTF8(message))),
        };

    // --- [DEVICES]

    private static readonly AtomHashMap<ulong, Fin<DeviceHandle>> Devices = AtomHashMap<ulong, Fin<DeviceHandle>>();

    private static Fin<DeviceHandle> Device(IMTLCommandQueue queue) =>
        Devices.FindOrAdd(queue.Device.RegistryId, () =>
            from loaded in Fault.Unless(NativeLibrary.TryLoad(Library, typeof(Denoise).Assembly, DllImportSearchPath.AssemblyDirectory, out nint _), MetalReason.Missing, Library)
            from supported in Fault.Unless(oidnIsMetalDeviceSupported(queue.Device.Handle), MetalReason.Missing, queue.Device.Name)
            from opened in Opened(queue)
            select opened);

    private static Fin<DeviceHandle> Opened(IMTLCommandQueue queue) {
        DeviceHandle created = oidnNewMetalDevice(queue.Handle, 1);
        oidnCommitDevice(created);
        return Status(created).Map(_ => created).MapFail(fault => {
            created.Dispose();
            return fault;
        });
    }

    // --- [EXECUTION]

    internal static IO<Unit> Denoised(CommandScope scope, PixelPass.Denoised pass, MPSImage color, MPSImage destination) =>
        from unguided in IO.lift(Fault.Unless(pass.Guides.IsNone, ImagingReason.Unsupported, nameof(DenoiseGuides.Albedo)))
        from denoised in pass.Filter.Switch(
            beauty: _ => Filtered(scope, new OidnFilter("RT", "color", [("hdr", true)]), pass.Quality, color, destination),
            lightmap: lightmap => Filtered(scope, new OidnFilter("RTLightmap", "color", [("directional", lightmap.Directional)]), pass.Quality, color, destination),
            albedo: albedo => IO.fail<Unit>(Fault.Of(ImagingReason.Unsupported, Calls.Named(albedo))),
            normal: _ => (
                from extent in color.Colored
                from directions in scope.Scratch(extent)
                from scaled in scope.Dispatch(new UnitNormals(), directions, [color])
                from filtered in Filtered(scope, new OidnFilter("RT", "normal", []), pass.Quality, directions, destination)
                select filtered).Bracket())
        select denoised;

    private static IO<Unit> Filtered(CommandScope scope, OidnFilter filter, DenoiseQuality quality, MPSImage source, MPSImage destination) =>
        from extent in source.Colored
        from written in destination.Colored
        from matched in IO.lift(Fault.Unless(written == extent, MetalReason.Mismatch, (written, extent)))
        from device in IO.lift(() => Device(scope.Buffer.CommandQueue))
        let row = (nuint)extent.Width * (nuint)Unsafe.SizeOf<Vector4>()
        from shared in IO.lift(() => Optional(scope.Device.CreateBuffer(row * (nuint)extent.Height, MTLResourceOptions.StorageModePrivate)).ToFin(Fault.Of(MetalReason.Refused, (extent.Width, extent.Height))))
        from stored in IO.lift(() => {
            IMTLBlitCommandEncoder blit = scope.Buffer.BlitCommandEncoder;
            blit.CopyFromTexture(source.Texture, 0, 0, new MTLOrigin(0, 0, 0), new MTLSize(extent.Width, extent.Height, 1), shared, 0, row, row * (nuint)extent.Height);
            blit.EndEncoding();
            scope.Buffer.CommitAndContinue();
            return unit;
        })
        from token in cancelToken
        from executed in IO.lift(() => Executed(device, filter, quality, extent, shared, token))
        from loaded in IO.lift(() => {
            IMTLBlitCommandEncoder blit = scope.Buffer.BlitCommandEncoder;
            blit.CopyFromBuffer(shared, 0, row, row * (nuint)extent.Height, new MTLSize(extent.Width, extent.Height, 1), destination.Texture, 0, 0, new MTLOrigin(0, 0, 0));
            blit.EndEncoding();
            return unit;
        })
        select loaded;

    private static Fin<Unit> Executed(DeviceHandle device, OidnFilter stated, DenoiseQuality quality, PixelExtent extent, IMTLBuffer shared, CancellationToken token) {
        const int Float3 = 3;
        nuint stride = (nuint)Unsafe.SizeOf<Vector4>();
        ProgressMonitor monitor = (_, _) => !token.IsCancellationRequested;
        using BufferHandle buffer = oidnNewSharedBufferFromMetal(device, shared.Handle);
        using FilterHandle filter = oidnNewFilter(device, stated.Type);
        Seq(stated.Image, "output").Iter(name => oidnSetFilterImage(
            filter, name, buffer, Float3, (nuint)extent.Width, (nuint)extent.Height, 0, stride, (nuint)extent.Width * stride));
        stated.Parameters.Iter(parameter => oidnSetFilterBool(filter, parameter.Name, parameter.Value));
        oidnSetFilterInt(filter, "quality", quality);
        oidnSetFilterProgressMonitorFunction(filter, Marshal.GetFunctionPointerForDelegate(monitor), 0);
        oidnCommitFilter(filter);
        oidnExecuteFilter(filter);
        GC.KeepAlive(monitor);
        GC.KeepAlive(shared);
        return Status(device);
    }
}

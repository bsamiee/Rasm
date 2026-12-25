using System.Numerics;
using Metal;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Passes;

namespace Rasm.Metal.Pipelines;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class KernelPrograms {
    internal static PixelPass Clear { get; } = PixelPass.Table([Vector4.Zero]).ThrowIfFail();

    internal static KernelDispatch Kernel(PixelKernel kernel)
        => new(kernel.Library, kernel.Entry, new Parameters(kernel.Parameters, kernel.Planes
            .Map(static held => (held.Offset, (TextureBinding)held.Plane)))) {
            WorkUnits = kernel.Taps,
            Block = kernel.Block.Map(static size => (size.Width, size.Height)).IfNone((1, 1)),
            SupportsRegions = kernel.Library == typeof(KernelPrograms).Assembly || kernel.SupportsRegions,
        };

    internal static Work.Kernel Kernel(PixelKernel kernel, Seq<PixelPass> arguments) => new(Kernel(kernel), arguments, kernel.Tables);

    internal static KernelDispatch Called(this Parameters parameters, string entry, long taps = 1L) => new(typeof(KernelPrograms).Assembly, entry, parameters) { WorkUnits = taps };

    internal static KernelDispatch Called(this Parameters parameters, object operation, object? variant = null, long taps = 1L)
        => parameters.Called(Named(operation, variant), taps);

    internal static KernelDispatch Stitched(Seq<KernelDispatch> steps)
        => Parameters.NoArguments.Record(steps.Map(static step => step.Parameters)).Called("color_program", steps.Sum(static step => step.WorkUnits)) with {
            Steps = steps.Map(static step => step.Function).Strict(),
        };

    private static KernelDispatch Kernel<T>(Parameters parameters, long taps) where T : unmanaged
        => new(typeof(T).Assembly, PixelKernel.DefaultEntry<T>(), parameters) { WorkUnits = taps };

    internal static KernelDispatch Kernel<T>(T record, long taps = 1L) where T : unmanaged => Kernel<T>(Parameters.Of(record), taps);

    internal static Work.Kernel Dispatch<T>(T record, Seq<PixelPass> arguments, long taps = 1L, Seq<PixelTable> tables = default) where T : unmanaged
        => new(Kernel(record, taps), arguments, tables);

    internal static Work.Kernel Dispatch<T>(Func<Func<PixelPass, metal_table_texture>, T> record, Seq<PixelPass> arguments, long taps = 1L, Seq<PixelTable> tables = default) where T : unmanaged
        => Dispatch<T>(Parameters.Of(bind => record(plane => bind(plane))), arguments, taps, tables);

    internal static Work.Kernel Dispatch<T>(Parameters parameters, Seq<PixelPass> arguments, long taps, Seq<PixelTable> tables = default) where T : unmanaged
        => new(Kernel<T>(parameters, taps), arguments, tables);

    internal static PixelKernel Unary(string entry, long taps = 1L) => new(typeof(KernelPrograms).Assembly, entry) { Taps = taps };

    internal static Work.Kernel WholeSurface(Parameters parameters, string entry, PixelExtent extent, Seq<PixelPass> arguments, long work)
        => new(parameters.Called(entry, work) with { GroupLimit = Some(new MTLSize(nint.MaxValue, 1, 1)), Block = (extent.Width, extent.Height) }, arguments);

    internal static string Named(object value, object? variant = null)
        => variant is null ? PixelKernel.DefaultEntry(value.GetType()) : Named(value.GetType(), variant.GetType());

    internal static string Named(Type value, Type variant) => $"{PixelKernel.DefaultEntry(value)}_{PixelKernel.DefaultEntry(variant)}";
}

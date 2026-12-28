using System.Numerics;
using Metal;
using Rasm.Imaging;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Pictures;

namespace Rasm.Metal.Pipelines;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class KernelPrograms {
    internal static Picture Clear { get; } = Picture.Table([Vector4.Zero]).ThrowIfFail();

    internal static KernelDispatch Kernel(PixelKernel kernel)
        => new(kernel.Library, kernel.Entry, new Parameters(kernel.Parameters, kernel.Planes
            .Map(static held => (held.Offset, (TextureBinding)held.Plane)))) {
            WorkUnits = kernel.Taps,
            Constants = kernel.Constants,
            Companion = kernel.Companion,
            Block = kernel.Block.Map(static size => (size.Width, size.Height)).IfNone((1, 1)),
            Collective = kernel.Group.Map(static size => new ThreadgroupShape(new MTLSize(size.Width, size.Height, 1))),
            SupportsRegions = kernel.Library == typeof(KernelPrograms).Assembly || kernel.SupportsRegions,
        };

    internal static Work.Kernel Kernel(PixelKernel kernel, Seq<Picture> arguments) => new(Kernel(kernel), arguments, kernel.Tables);

    internal static KernelDispatch Called(this Parameters parameters, string entry, long taps = 1L) => new(typeof(KernelPrograms).Assembly, entry, parameters) { WorkUnits = taps };

    internal static KernelDispatch Called(this Parameters parameters, object operation, object? variant = null, long taps = 1L)
        => parameters.Called(Named(operation, variant), taps);

    internal static KernelDispatch Stitched(Seq<KernelDispatch> steps)
        => Parameters.NoArguments.Record(steps.Map(static step => step.Parameters)).Called("color_program", steps.Sum(static step => step.WorkUnits)) with {
            Steps = steps.Map(static step => step.Function).Strict(),
        };

    internal static KernelDispatch Kernel<T>(T record, long taps = 1L) where T : unmanaged => Parameters.Of(record).Called(PixelKernel.DefaultEntry<T>(), taps);

    internal static Work.Kernel Dispatch<T>(T record, Seq<Picture> arguments, long taps = 1L, Seq<PixelTable> tables = default) where T : unmanaged
        => new(Kernel(record, taps), arguments, tables);

    internal static Work.Kernel Dispatch<T>(Func<Func<Picture, metal_table_texture>, T> record, Seq<Picture> arguments, long taps = 1L, Seq<PixelTable> tables = default) where T : unmanaged
        => new(Parameters.Of(bind => record(plane => bind(plane))).Called(PixelKernel.DefaultEntry<T>(), taps), arguments, tables);

    internal static PixelKernel Unary(string entry, long taps = 1L) => new(typeof(KernelPrograms).Assembly, entry, taps);

    internal static string Named(object value, object? variant = null)
        => variant is null ? PixelKernel.DefaultEntry(value.GetType()) : $"{PixelKernel.DefaultEntry(value.GetType())}_{PixelKernel.DefaultEntry(variant.GetType())}";
}

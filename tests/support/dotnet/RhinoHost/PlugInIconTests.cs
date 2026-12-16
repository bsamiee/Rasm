using System.Drawing;
using System.Reflection;
using System.Runtime.Loader;
using Rasm.Data.Files;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.PlugIns;
using Rhino.PlugIns;
using Rhino.UI;
using Xunit;

namespace Rasm.RhinoCommon.Host;

internal static class RhinoPlugIn {
    public static FilePath Shell { get; } = FilePath.From(RhinoPlatform.Option(nameof(RhinoPlugIn))).ThrowIfFail();

    public static IO<Unit> Load => InstalledPlugIns.Load(new PlugInReference.Located(Shell), new()).OnMainThread.Bind(static _ => MainLoop.Turn);
}

public sealed class PlugInIconTests {
    [Theory]
    [InlineData(16)]
    [InlineData(24)]
    [InlineData(32)]
    [InlineData(48)]
    [InlineData(256)]
    public async Task RhinoReadsTheDescribedPlugInIconAsAVisibleBitmapOfEachStandardSize(int size)
        => Assert.Equal((new Size(size, size), true), await RhinoHost.RunAsync(IO.lift(() => {
            string shell = RhinoPlugIn.Shell.To();
            AssemblyLoadContext isolated = new(Path.GetFileName(shell), isCollectible: true);
            try {
                Assembly plugIn = isolated.LoadFromAssemblyPath(shell);
                string icon = plugIn.GetCustomAttributes<PlugInDescriptionAttribute>().Single(static description => description.DescriptionType is DescriptionType.Icon).Value;
                using Bitmap read = Assert.IsType<Bitmap>(DrawingUtilities.LoadBitmapWithScaleDown(icon, size, plugIn));
                return (read.Size, Enumerable.Range(0, size * size).Any(pixel => read.GetPixel(pixel % size, pixel / size).A > 0));
            } finally {
                isolated.Unload();
            }
        }).OnMainThread));
}

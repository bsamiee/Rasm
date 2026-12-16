using System.Drawing;
using System.Reflection;
using System.Runtime.Loader;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.PlugIns;
using Rhino.UI;
using Xunit;

namespace Rasm.RhinoCommon.Host;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class PlugInIconTests {
    [Theory]
    [InlineData(16)]
    [InlineData(24)]
    [InlineData(32)]
    [InlineData(48)]
    [InlineData(256)]
    public async Task RhinoReadsTheDescribedPlugInIconAsAVisibleBitmapOfEachStandardSize(int size)
        => Assert.Equal((new Size(size, size), true), await RhinoHost.RunAsync(IO.lift(() => {
            string shell = AppContext.GetData("RhinoPlugIn") as string ?? throw new InvalidOperationException("RhinoPlugIn is absent from the test runtime configuration.");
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

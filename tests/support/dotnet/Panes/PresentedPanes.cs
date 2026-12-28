using Rasm.Editing;
using Rasm.Skia;
using Rasm.Skia.Hosting;
using SkiaSharp;
using Xunit;

namespace Rasm.Testing;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class PresentedPanes {
    extension(IPaneHost host) {
        internal PresentedPane Pane(Key key, PanePlane plane, SKRect frame, View? view = null)
            => new(key, plane, frame, Assert.Single((view ?? new View.Text(""))
                .Renderer(host.Appearance.Run().Solved().ThrowIfFail(), frame.Size).ThrowIfFail().Panes).Painting);

        internal Unit Present(params Seq<PresentedPane> panes) => host.Present(new Presentation(panes)).Run();
    }
}

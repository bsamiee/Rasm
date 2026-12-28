using Rasm.Editing;
using Rasm.Skia;
using Rasm.Skia.Hosting;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;
using SkiaSharp;
using Xunit;

namespace Rasm.Testing;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class PresentedPanes {
    extension(IPaneHost host) {
        internal PresentedPane Pane(Key key, PanePlane plane, SKRect frame, View? view = null) {
            HostAppearance appearance = host.Appearance.Run();
            return new PresentedPane(key, plane, frame, Assert.Single((view ?? new View.Text(""))
                .Renderer(Theme.Of(appearance).Solved(appearance).ThrowIfFail(), frame.Size).ThrowIfFail().Panes).Painting);
        }

        internal Unit Present(params Seq<PresentedPane> panes) => host.Present(new Presentation(panes)).Run();
    }
}

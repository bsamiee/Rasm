using Rasm.Editing;
using Rasm.Editing.Values;
using Rasm.Skia;
using Rasm.Skia.Hosting;
using Rasm.Skia.Layout;
using Rasm.Skia.Panels;
using Rasm.Skia.Sessions;
using Rasm.Skia.Styling;
using SkiaSharp;
using Xunit;

namespace Rasm.Testing;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class PresentedPanes {
    extension(IPaneHost host) {
        internal PresentedPane Pane(Key key, PanePlane plane, SKRect frame, View? view = null) {
            HostAppearance appearance = host.Appearance.Run();
            SKRect whole = SKRect.Create(frame.Size);
            Mount mount = Mount.Over(new Stage(whole, 1f) { Panel = Some((UnitPoint.Start, whole)) }, Theme.Of(appearance).Solved(appearance).ThrowIfFail(), appearance.Fonts);
            PaneContent content = new(key, new Place.Panel(), Tier.Body, view ?? new View.Text("")) { Entrance = new Entrance.Cut() };
            return new PresentedPane(key, plane, frame, Assert.Single(mount.Show([content], default).ThrowIfFail().Next.Panes).Painting);
        }

        internal Unit Present(params Seq<PresentedPane> panes) => host.Present(new Presentation(panes)).Run();
    }
}

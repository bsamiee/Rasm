using System.Drawing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.Display;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Display.Drawing;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly union StageDrawing(Action<DrawEventArgs>, Atom<Seq<Figure>>, Seq<Figure>);

public sealed record ConduitContent(IO<BoundingBox> Bounds, Func<DisplayPipeline, IO<Unit>> Draw) {
    public Func<rhino_handle> List { get; init; } = static () => default;
}

public sealed record FrameBufferReading(Action<RhinoViewport, PixelView> Read) {
    public bool Alpha { get; init; }
    public bool BottomUp { get; init; }
}

public readonly ref struct FrameStartContext {
    private readonly Span<rhino_frame_fill> _fill;

    internal unsafe FrameStartContext(rhino_frame_start frame) {
        _fill = new Span<rhino_frame_fill>(frame.fill, 1);
        Viewport = frame.viewport;
        Document = frame.document;
        Space = frame.page_space ? ActiveSpace.PageSpace : ActiveSpace.ModelSpace;
    }

    public Guid Viewport { get; }
    public uint Document { get; }
    public ActiveSpace Space { get; }

    public void SetFill(Color color) => SetFill(color, color, color, color);

    public void SetFill(Color top, Color bottom) => SetFill(top, bottom, top, bottom);

    public void SetFill(Color topLeft, Color bottomLeft, Color topRight, Color bottomRight)
        => _fill[0] = new rhino_frame_fill {
            top_left = Native.Argb(topLeft),
            bottom_left = Native.Argb(bottomLeft),
            top_right = Native.Argb(topRight),
            bottom_right = Native.Argb(bottomRight),
            set = true,
        };
}

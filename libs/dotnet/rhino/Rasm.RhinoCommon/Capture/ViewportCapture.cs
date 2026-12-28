using System.Drawing;
using System.Runtime.Versioning;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Capture;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record CaptureStyle {
    public sealed record Defined(DisplayModeDefinition Definition, Option<ModeTable> Basis = default) : CaptureStyle;

    public sealed record Owned(Guid Owner, DisplayModeDefinition Definition) : CaptureStyle;
}

[SupportedOSPlatform("macos")]
public sealed record ViewportCapture(ViewportTarget Target, CameraView Camera, Guid Mode) {
    public ViewportCapture(CaptureRegistration registration, Guid mode)
        : this(new ViewportTarget.Id(registration.Viewport), registration.Camera, mode)
        => Registration = Some(registration);

    private Option<CaptureRegistration> Registration { get; }

    public Option<CaptureStyle> Style { get; init; }
    public Option<int> Samples { get; init; }
    public bool IncludesPlugInDrawing { get; init; }
    public Size Tile { get; init; } = new(4_096, 4_096);
    public int Overlap { get; init; } = 64;

    // --- [READING]

    public IO<T> Whole<T>(RhinoDoc doc, Func<ViewTile, IO<T>> read)
        => (this with { Tile = Camera.Pixels }).Read(doc, read).Bind(tiles => IO.lift(tiles.Head.ToFin(Fault.Of(RhinoReason.Missing, Target))));

    public IO<Seq<T>> Read<T>(RhinoDoc doc, Func<ViewTile, IO<T>> read)
        => (from tiles in IO.lift(Tiles(Camera.Pixels, Tile, Overlap))
            from sampled in IO.lift(Fault.Unless(Samples.ForAll(static count => count > 0), RhinoReason.OutOfRange, Samples))
            from pin in Registration.Match(
                Some: held => IO.lift(Fault.Unless(Camera == held.Camera && Target == new ViewportTarget.Id(held.Viewport), RhinoReason.Mismatched, Target)).Map(_ => held),
                None: () => CaptureRegistration.Open(doc, Target, Camera))
            from taken in Drafted(draft => pin.Held(doc, row => Shown(row).Bind(_ => tiles.MapM(part => Taken(doc, pin.Camera, row, draft, part, read)))))
            select taken).Bracket().OnMainThread;

    private IO<T> Drafted<T>(Func<DisplayModeDescription?, IO<T>> read)
        => Style.Match(
            Some: style => style switch {
                CaptureStyle.Defined { Definition: var definition, Basis: var basis } => ModeStore.Preview(Mode, definition, basis, read),
                CaptureStyle.Owned { Owner: var owner, Definition: var definition } => DisplayModes.Preview(owner, definition, read),
            },
            None: () => read(null));

    private IO<Unit> Shown(ViewportRef row)
        => from hosts in DisplayModes.With(Mode, static mode => IO.lift(() => DisplayModes.HostsRenderer(mode)))
           from prior in IO.lift(() => Viewports.Mode(row.Viewport))
           from held in when(hosts && prior != Some(Mode),
               Scopes.Released(prior.Map(id => DisplayModes.Select(row.Viewport, id)).IfNone(unitIO) >> IO.lift(row.View.Redraw).OnMainThread)
                   >> DisplayModes.Select(row.Viewport, Mode)).As()
           select held;

    private IO<T> Taken<T>(RhinoDoc doc, CameraView whole, ViewportRef row, DisplayModeDescription? draft, (Rectangle Area, Rectangle Drawn) part, Func<ViewTile, IO<T>> read)
        => (from camera in IO.lift(whole.Cropped(part.Area))
            from drawn in IO.lift(whole.Cropped(part.Drawn))
            from view in use(() => new ViewInfo(row.Viewport))
            from posed in IO.lift(() => drawn.Write(view))
            from value in read(new ViewTile(this, doc, row.Viewport.Id, view, draft, camera, part))
            select value).Bracket();

    // --- [TILES]

    internal static Fin<Seq<(Rectangle Area, Rectangle Drawn)>> Tiles(Size whole, Size tile, int overlap)
        => Fault.Unless(whole is { Width: > 0, Height: > 0 } && tile is { Width: > 0, Height: > 0 } && overlap >= 0, RhinoReason.OutOfRange, (whole, tile, overlap)).Map(_ =>
            (from down in Cuts(whole.Height, tile.Height)
             from across in Cuts(whole.Width, tile.Width)
             let area = Rectangle.FromLTRB(across.From, down.From, across.To, down.To)
             select (Area: area, Drawn: Rectangle.Intersect(Rectangle.Inflate(area, overlap, overlap), new Rectangle(System.Drawing.Point.Empty, whole)))).Strict());

    private static Seq<(int From, int To)> Cuts(int extent, int side) {
        int count = (extent - 1) / side + 1;
        return toSeq(Enumerable.Range(0, count)).Map(index => (From: (int)((long)extent * index / count), To: (int)((long)extent * (index + 1) / count)));
    }
}

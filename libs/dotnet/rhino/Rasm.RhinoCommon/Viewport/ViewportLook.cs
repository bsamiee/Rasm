using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Viewport;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
public sealed partial class ViewportLook {
    public static readonly ViewportLook Grid = new(
        static viewport => IO.lift(() => viewport.ConstructionGridVisible),
        static (viewport, value) => IO.lift(() => { viewport.ConstructionGridVisible = value; }));

    public static readonly ViewportLook Axes = new(
        static viewport => IO.lift(() => viewport.ConstructionAxesVisible),
        static (viewport, value) => IO.lift(() => { viewport.ConstructionAxesVisible = value; }));

    public static readonly ViewportLook ConstructionZAxis = new(
        static viewport => use(() => new ViewInfo(viewport)).Map(static view => view.ShowConstructionZAxis).Bracket(),
        ConstructionPlanes.ShowZAxis);

    public static readonly ViewportLook WorldAxes = new(
        static viewport => IO.lift(() => viewport.WorldAxesVisible),
        static (viewport, value) => IO.lift(() => { viewport.WorldAxesVisible = value; }));

    public static readonly ViewportLook Wallpaper = new(
        static viewport => IO.lift(() => viewport.WallpaperVisible),
        static (viewport, value) => Calls.Accepted(() => viewport.SetWallpaper(viewport.WallpaperFilename, viewport.WallpaperGrayscale, value)));

    [UseDelegateFromConstructor]
    internal partial IO<bool> Read(RhinoViewport viewport);

    [UseDelegateFromConstructor]
    internal partial IO<Unit> Write(RhinoViewport viewport, bool value);

    public Preference<bool> Of(RhinoDoc doc, ViewportTarget target) => Viewports.Member(doc, target, Read, Write);
}

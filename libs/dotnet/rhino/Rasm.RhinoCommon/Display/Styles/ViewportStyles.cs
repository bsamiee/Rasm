using System.Drawing;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents.Editing;
using Rhino.Display;

namespace Rasm.RhinoCommon.Display.Styles;

public static class ViewportStyles {
    public static DisplayModeDefinition ShadedStudy(string name, Guid basis, ViewportMaterial material, Color top, Option<Color> bottom = default,
        params Seq<Step<DisplayModeDescription>> treatments)
        => Mode(name, basis, [ViewportAppearance.Background(top, bottom), material.Override, .. treatments]);

    public static DisplayModeDefinition PaperDrawing(string name, Guid basis, Color paper, Option<Color> face, Seq<TechnicalStyle> lines,
        Option<(Color Color, int Thickness)> curves = default, bool authoredCurves = false)
        => Mode(name, basis, ViewportAppearance.Background(paper)).Styled(TechnicalDrawing(face, lines, curves, authoredCurves: authoredCurves));

    public static DisplayModeAppearance TechnicalDrawing(Option<Color> surfaceColor, Seq<TechnicalStyle> lines, Option<(Color Color, int Thickness)> curves = default,
        DisplayPipelineAttributes.LightingSchema lighting = DisplayPipelineAttributes.LightingSchema.None, bool authoredCurves = false) {
        Seq<Step<DisplayModeDescription>> unlit = lighting is DisplayPipelineAttributes.LightingSchema.None
            ? [ViewportAppearance.Shadows(0, quality: 0, blur: 0d), ViewportAppearance.ShadowGround(visible: false)]
            : [];
        return new DisplayModeAppearance([
            ViewportAppearance.WithoutEdges, surfaceColor.Match(Some: ViewportAppearance.SurfaceColor, None: static () => ViewportAppearance.ObjectColors()),
            ViewportAppearance.Lighting(lighting),
            DisplayModes.Attributes(static attributes => {
                attributes.XrayAllObjects = false;
                attributes.ShowCurves = false;
            }),
            .. unlit,
            .. curves.Match(Some: static stroke => Seq(ViewportAppearance.Curves(Some(stroke))),
                None: () => authoredCurves ? Seq(ViewportAppearance.Curves()) : []),
        ], []) + TechnicalStyle.Edits(lines);
    }

    public static DisplayModeDefinition Mode(string name, Guid basis, params Seq<Step<DisplayModeDescription>> steps)
        => new DisplayModeDefinition(name, basis).Styled(new([
            DisplayModes.Attributes(static attributes => {
                DisplayPipelineAttributes.ViewDisplayAttributes view = attributes.ViewSpecificAttributes;
                view.UseDocumentGrid = false;
                view.DrawGrid = false;
                view.DrawGridAxes = false;
                view.DrawZAxis = false;
                view.DrawWorldAxes = false;
                attributes.ShowClippingPlanes = false;
                attributes.ShowLights = false;
                attributes.ShowPoints = false;
                attributes.ShowPointClouds = false;
                attributes.ShowCurves = false;
                attributes.ShadowsIgnoreUserDefinedClippingPlanes = false;
            }),
            ViewportAppearance.WithoutEdges,
            .. steps,
        ], []));
}

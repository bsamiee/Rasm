using NodaTime;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.Lighting;
using Rasm.RhinoCommon.Viewport;
using Rhino;
using Rhino.Display;
using Rhino.Render;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Render.Lighting;

// --- [TESTS] ---------------------------------------------------------------------------

[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
public sealed class PictureLightingTests(Fixtures fixtures) {
    private const double SolarPrecision = 0.01d;

    private static readonly LocalDateTime s_afternoon = new(2026, 10, 15, 16, 0);

    private static SunSite Tabriz => SunSite.Validated(
        GeoCoordinate.From(38.0962d, 46.2738d).ThrowIfFail(), UnitsNet.Angle.FromDegrees(Quantities.Exact(90d)), Offset.FromHoursAndMinutes(3, 30), None).ThrowIfFail();

    private static Step<RenderSettings> Sunlit(LocalDateTime local) => RenderSettingsSource.Part(static settings => settings.Sun, SunSite.Shining(local, Tabriz.Written));

    [Fact]
    public async Task AModeThatFollowsTheModelShowsTheAfternoonSunOfTabrizAsTheRenderDoes() {
        Vector3d toSun = new(-0.8323d, -0.4473d, 0.3274d);
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        DisplayModeDefinition own = new(nameof(PictureLightingTests), DisplayModeDescription.ShadedId) {
            Style = new ViewportStyle {
                Front = new ViewportFace { Source = ViewportFaceSource.Assigned },
                Lighting = new ViewportLighting { Scheme = DisplayPipelineAttributes.LightingSchema.SceneLighting },
                Shadows = new ViewportShadows { Visible = false },
                Workflow = new ViewportWorkflow { Source = DisplayPipelineAttributes.LinearWorkflowUsages.Custom, Colors = true, Textures = true, InputGamma = 1f },
            },
        };
        (PictureLighting model, Seq<LightingDifference> before, Seq<LightingDifference> after) = await RhinoHost.RunAsync(RhinoHost.Native(
            from lit in RenderSettingsSource.Edit(doc, Sunlit(s_afternoon), RenderSettingsSource.Part(static settings => settings.LinearWorkflow,
                Step.Write<LinearWorkflow>(static flow => IO.lift(() => ignore((flow.PreProcessGammaOn, flow.PreProcessColors, flow.PreProcessTextures, flow.PreProcessGamma) = (true, true, true, 1.8f))))))
            from model in PictureLighting.Of(doc)
            from compared in DisplayModes.Temporary(own, id =>
                from first in Compared(id, model)
                from edited in DisplayModes.Edit([id], model.Style.Appearance())
                from second in Compared(id, model)
                select (Before: first, After: second))
            select (model, compared.Before, compared.After)));

        SunLight sun = Assert.Single(model.Sun.ToSeq());
        Assert.True(sun.Direction.EpsilonEquals(toSun, SolarPrecision), $"{sun.Direction}");
        Assert.Equal(Some(s_afternoon), sun.Time);
        Assert.Contains(LightingAspect.InputGamma, before.Map(static difference => difference.Aspect));
        Assert.Contains(LightingAspect.Shadows, before.Map(static difference => difference.Aspect));
        Assert.Empty(after.Filter(static difference => difference.Aspect != LightingAspect.ToneMapping && difference.Aspect != LightingAspect.Effects));

        static IO<Seq<LightingDifference>> Compared(Guid mode, PictureLighting model)
            => DisplayModes.Style(mode).Map(style =>
                new ViewLighting(new ViewportTarget.Active(), nameof(RenderView.Active), (mode, nameof(PictureLightingTests)), style).Differences(model, model));
    }

    [Fact]
    public async Task ARenderOfAnotherHourIsNamedBeforeItRunsAndItsRemedyGivesTheModelThatHour() {
        LocalDateTime morning = s_afternoon.PlusHours(-7);
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        IO<Seq<RenderFinding>> check = RenderFindings.Of(new RenderPlan(doc, [new RenderJob { Settings = [Sunlit(morning)] }], []), Some(Seq(RenderCheck.ViewsMatch)))
            .Map(static findings => findings.Found.Filter(static finding => finding.Reason.Faults<RhinoReason>()
                .Exists(static fault => fault.SubjectAs<LightingDifference>().Exists(static difference => difference.Aspect == LightingAspect.Sun))).Strict());
        (Seq<RenderFinding> before, Option<SunLight> sun, Seq<RenderFinding> after) = await RhinoHost.RunAsync((
            from lit in RenderSettingsSource.Edit(doc, Sunlit(s_afternoon))
            from shown in DisplayModes.Of(doc, new ViewportTarget.Active()).Write(DisplayModeDescription.RenderedId)
            from first in check
            from remedied in first.Choose(static finding => finding.Remedy).Head.Map(static remedy => remedy.Run).IfNone(unitIO)
            from model in PictureLighting.Of(doc)
            from second in check
            select (first, model.Sun, second)).OnMainThread);

        Assert.Equal(Some(0), Assert.Single(before).Job);
        Assert.Equal(Some(morning), sun.Bind(static light => light.Time));
        Assert.Empty(after);
    }
}

using System.Drawing;
using NodaTime;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.Lighting;
using Rasm.RhinoCommon.Viewport;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.Render;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Render.Lighting;

// --- [TESTS] ---------------------------------------------------------------------------

[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
public sealed class PictureLightingTests(Fixtures fixtures) {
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
                Front = new ViewportFace { Source = ViewportFaceSource.RenderMaterial },
                Lighting = new ViewportLighting { Scheme = DisplayPipelineAttributes.LightingSchema.SceneLighting },
                Shadows = new ViewportShadows { Visible = false },
                LinearWorkflow = new ViewportLinearWorkflow { Source = DisplayPipelineAttributes.LinearWorkflowUsages.Custom, InputColors = true, InputTextures = true, InputGamma = 1f },
            },
        };
        (PictureLighting model, Seq<LightingDifference> before, Seq<LightingDifference> after) = await RhinoHost.RunAsync(RhinoHost.Native(
            from lit in RenderSettingsSource.Edit(doc, Sunlit(s_afternoon), RenderSettingsSource.Part(static settings => settings.LinearWorkflow,
                Step.Write<LinearWorkflow>(static flow => IO.lift(() => ignore(
                    (flow.PreProcessGammaOn, flow.PreProcessColors, flow.PreProcessTextures, flow.PreProcessGamma) = (true, true, true, 1.8f))))))
            from model in PictureLighting.Of(doc)
            from compared in DisplayModes.Temporary(own, id =>
                from first in Compared(id, model)
                from edited in DisplayModes.Edit([id], model.Style)
                from second in Compared(id, model)
                select (Before: first, After: second))
            select (model, compared.Before, compared.After)));

        (Vector3d Direction, double, Option<LocalDateTime> Time) sun = Assert.Single(model.Sun.ToSeq());
        Assert.True(sun.Direction.EpsilonEquals(toSun, 0.01d), $"{sun.Direction}");
        Assert.Equal(Some(s_afternoon), sun.Time);
        Assert.Contains(LightingAspect.InputGamma, before.Map(static difference => difference.Aspect));
        Assert.Contains(LightingAspect.Shadows, before.Map(static difference => difference.Aspect));
        Assert.Empty(after.Filter(static difference => difference.Aspect != LightingAspect.ToneMapping && difference.Aspect != LightingAspect.Effects));

        static IO<Seq<LightingDifference>> Compared(Guid mode, PictureLighting model)
            => DisplayModes.Style(mode).Map(style => model.Through(style).Differences(model));
    }

    [Fact]
    public async Task ARenderOfAnotherHourIsNamedBeforeItRunsAndItsRemedyGivesTheModelThatHour() {
        LocalDateTime morning = s_afternoon.PlusHours(-7);
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        (Seq<RenderFinding> before, PictureLighting model, Seq<RenderFinding> after) = await RhinoHost.RunAsync((
            from lit in RenderSettingsSource.Edit(doc, Sunlit(s_afternoon))
            from first in Found(doc, LightingAspect.Sun, new RenderJob { Settings = [Sunlit(morning)] })
            from remedied in first.Choose(static finding => finding.Remedy).IterM(static remedy => remedy.Run)
            from model in PictureLighting.Of(doc)
            from second in Found(doc, LightingAspect.Sun, new RenderJob { Settings = [Sunlit(morning)] })
            select (first, model, second)).OnMainThread);

        Assert.Equal<Seq<int>>([0], Assert.Single(before).Jobs);
        Assert.Equal(Some(morning), model.Sun.Bind(static sun => sun.Time));
        Assert.Empty(after);
    }

    [Fact]
    public async Task ADayOfHoursIsNamedOnceAndTheTwoRendersUnderAnotherSkyByThemselvesWithAFixOneUndoTakesBack() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        (Seq<RenderFinding> hours, Seq<RenderFinding> skies, PictureLighting model, PictureLighting matched, PictureLighting undone) = await RhinoHost.RunAsync((
            from simulated in use(static () => new SimulatedEnvironment { BackgroundColor = Color.DarkRed })
            from sky in use(() => RenderEnvironment.NewBasicEnvironment(simulated, doc))
            from added in Calls.Accepted(() => doc.RenderEnvironments.Add(sky))
            from lit in RenderSettingsSource.Edit(doc, Sunlit(s_afternoon))
            from shown in DisplayModes.Of(doc, ViewportTarget.Active).Write(DisplayModeDescription.RenderedId)
            from model in PictureLighting.Of(doc)
            let day = toSeq(Range(0, 24)).Map(hour => new RenderJob {
                Settings = [Sunlit(s_afternoon.Date.AtMidnight().PlusHours(hour)), .. hour is 6 or 17 ? Seq(RenderEnvironments.Throughout(sky.Id)) : []],
            }).Strict()
            from hours in Found(doc, LightingAspect.Sun, day)
            from skies in Found(doc, LightingAspect.Reflection, day)
            from remedied in skies.Choose(static finding => finding.Remedy).IterM(static remedy => remedy.Run)
            from matched in PictureLighting.Of(doc)
            from stepped in UndoRecords.Move(doc, -1)
            from undone in PictureLighting.Of(doc)
            select (hours, skies, model, matched, undone)).Bracket().OnMainThread);

        RenderFinding hourly = Assert.Single(hours);
        Assert.Equal(23, hourly.Jobs.Count);
        Assert.True(hourly.Remedy.IsNone);
        Assert.Equal<Seq<int>>([6, 17], Assert.Single(skies).Jobs);
        Assert.NotEqual(model.Reflection, matched.Reflection);
        Assert.Equal(model, undone);
    }

    private static IO<Seq<RenderFinding>> Found(RhinoDoc doc, LightingAspect aspect, params Seq<RenderJob> jobs)
        => RenderFindings.Of(new RenderPlan(doc, jobs, []), Some(Seq(RenderCheck.ViewsMatch))).Map(findings => findings.Found.Filter(finding => finding.Reason.Faults<RhinoReason>()
            .Exists(fault => fault.SubjectAs<LightingDifference>().Exists(difference => difference.Aspect == aspect))).Strict());
}

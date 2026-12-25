using Rasm.Traversals;
using Darkroom.Interface.Cameras;
using Darkroom.Interface;
using Darkroom.Looks;
using Darkroom.Queue.Planning;
using Darkroom.Queue.Runs;
using Rasm.Imaging.Effects;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.RhinoCommon.UI;
using Rasm.Skia.Editing;
using Rhino;

namespace Darkroom.Queue.Frames;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class RenderPreview {
    internal static IO<Unit> Render(RhinoDoc doc, QueuedRender draft)
        => from camera in CameraNavigation.Stop(doc)
           from settings in DarkroomSettings.Stored.Read.Map(static settings => settings.Queue)
           from queue in RenderQueue.Read(doc)
           let entry = queue.Equivalent(draft).Map(existing => draft with { Id = existing.Id }).IfNone(draft)
           from view in DarkroomState.ViewOf(doc).Read
           from current in LookLibrary.ReadWithGrade(doc)
           from grade in current.Looks.Resolve(doc, entry.Look, current.Grade.Stack)
           let moment = int.Clamp(view.Head.Bind(held => held.CameraFrame.Filter(frame => frame.Entry == entry.Id).Map(static frame => frame.Frame)
               || held.Entry.Filter(id => id == entry.Id).Map(_ => held.Moment)).IfNone(0), 0, int.Max(0, entry.Frames - 1))
           from job in entry.JobFor(doc)
           from selected in entry.PreviewMoment(doc, moment, job.Camera)
           from accepted in Accept(doc, job.ForMoment(selected.Moment, selected.Previous), settings)
           from added in unless(queue.Entries.Exists(held => held.Id == entry.Id), RenderQueue.Of(doc).Write(new Commit<RenderQueue>(
               DarkroomWords.Write(LocalText.Culture, "Undo.View.Added", ("view", entry.Label)), current => current.Added(entry)))).As()
           from started in Preview(
               from stamp in DocumentEvents.Stamp(doc)
               from saved in job.Take(doc, selected.Moment, selected.Previous, take =>
                   KeptFrames.Capture(take, entry.Id, settings.KeptSide, grade, Some(stamp)))
               from shown in ShowPrint(doc, saved, Some(grade))
               select unit)
           select unit;

    internal static IO<Unit> Repair(RhinoDoc doc, QueuedRender entry, KeptGeneration source, RenderRegion.Share area)
        => from camera in CameraNavigation.Stop(doc)
           from settings in DarkroomSettings.Stored.Read.Map(static settings => settings.Queue)
           from matching in IO.lift(Fault.Unless(source.Entry == entry.Id, RhinoReason.Mismatched, (entry.Id, source)))
           from started in Preview(
               from found in KeptFrames.Find(doc, source, KeptSize.Print)
               from prior in use(IO.lift(found.ToFin(Fault.Of(DarkroomReason.Missing, source))))
               from region in RenderSettingsSource.Read(doc, settings => use(() => settings.SafeFrame)
                   .Bind(safe => IO.lift(area.Of(prior.Camera.Pixels, safe))).Bracket())
               from cropped in IO.lift(prior.Camera.Cropped(region))
               let tile = entry with {
                   View = new RenderView.Active(),
                   SourceId = None,
                   Framing = None,
                   Size = new RenderSize.Fixed(region.Size),
                   Region = new RenderRegion.Full(),
                   Overscan = 0d,
                   Series = entry.Series.Filter(static series => !series.Moves),
               }
               from job in tile.JobFor(doc).Map(planned => planned with { Camera = Some(cropped), Closes = true })
               from selected in tile.PreviewMoment(doc, source.Moment.To(), None)
               let moment = new RenderMoment(Some(source.Moment), prior.Time) { Settings = selected.Moment.Settings }
               from accepted in Accept(doc, job.ForMoment(moment), settings)
               from stamp in DocumentEvents.Stamp(doc)
               from merged in job.Take(doc, moment, None, take =>
                   DarkroomEffect.Definition.Run(Some(doc), EffectChain.Empty)
                       .Bind(run => use(GradedFrame.Open(run with { Working = prior.Working }, take)))
                       .Bind(rendered => KeptFrames.Patch(source, prior, rendered, region, settings.KeptSide, Some(stamp))))
               from shown in ShowPrint(doc, merged, replaced: Some(source))
               let share = (double)region.Width * region.Height / ((double)prior.Extent.Width * prior.Extent.Height)
               from said in IO.lift(() => RhinoApp.WriteLine(DarkroomWords.Write(LocalText.Culture, "Pill.Repaired",
                   ("share", share.ToString("P0", LocalText.Culture))))).OnMainThread
               select unit)
           select unit;

    private static IO<Unit> Accept(RhinoDoc doc, RenderJob job, QueueSettings settings)
        => RenderFindings.Of(new RenderPlan(doc, [job], []), Some(RenderCheck.Standard(settings.DiskReserve)))
            .Bind(static findings => IO.lift(findings.Accepted));

    private static IO<Unit> ShowPrint(RhinoDoc doc, KeptGeneration kept, Option<EffectChain> grade = default, Option<KeptGeneration> replaced = default)
        => DarkroomState.Write(doc, view => view with {
            Entry = Some(kept.Entry),
            Moment = kept.Moment.To(),
            PinnedPrints = HashMap((kept.Moment.To(), kept)),
            PinnedGrade = grade || view.PinnedGrade.Filter(_ => replaced.Exists(source => view.PinnedPrints.Find(source.Moment.To()) == Some(source))),
        });

    private static IO<Unit> Preview(IO<Unit> render)
        => IO.lift(() => ignore(Session.StartAsync(render.Bracket().Ensuring(QueueStore.Signal))));
}

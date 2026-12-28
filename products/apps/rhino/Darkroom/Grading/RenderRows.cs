using System.Globalization;
using Darkroom.Pictures;
using Darkroom.Queue.Frames;
using Darkroom.Queue.Planning;
using Darkroom.Queue.Runs;
using Rasm.Imaging.Effects;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Editing;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;
using Rasm.Skia;

namespace Darkroom.Grading;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class RenderRows {
    internal static Group<Workspace> Render { get; } = new() {
        Content = static (snapshot, _, _, _) => snapshot.Targets.Head.ToSeq().Bind(workspace => Rendering(workspace, snapshot.Format.Culture)),
    };

    internal static Seq<Row<Workspace>> Rendering(Workspace workspace, CultureInfo culture)
        => workspace.Picture.Active.Filter(_ => workspace.RenderingPreview).Match(
            Some: active => ActiveRender(workspace, culture) + Some(workspace.Picture)
                .Filter(picture => picture.SourceId == active.Id && picture.Frame.IsSome)
                .Map<Row<Workspace>>(_ => RenderSource(culture, Some(Wording.FormatSpan(active.State.Elapsed, culture)))).ToSeq(),
            None: () => workspace.Picture.Frame.Match(_ => Rendered(workspace, culture), static () => []));

    private static Display<Workspace> RenderSource(CultureInfo culture, Option<string> note)
        => new((workspace, _) => workspace.Picture.Frame.Map<View>(source => {
            string camera = Overlays.CameraName(workspace);
            string dimensions = Wording.Write(culture, "Picture.Dimensions", ("width", source.Extent.Width), ("height", source.Extent.Height));
            View proof = new LivePicture(RenderPicture.Thumbnail(workspace, EffectChain.Empty)) {
                BoxSizing = new BoxSizing(new Sizing.Fixed(new Metric.Controls(3f)), new Sizing.Fixed(new Metric.Controls(2f))),
                Spoken = Accessible.Derived with { Role = AccessRole.Image, Label = camera },
            };
            View details = new View.Flex(PhysicalAxis.Vertical, [
                new View.Text(camera) { Role = TypeRole.Heading },
                new View.Text(dimensions) { Role = TypeRole.Note },
                .. note.Map<View>(static text => new View.Text(text) { Role = TypeRole.Note }).ToSeq(),
            ]) { Gap = Gap.Inner }.Stretched(PhysicalAxis.Horizontal);
            return new View.Fitted(
                new View.Flex(PhysicalAxis.Horizontal, proof, details) { Gap = Gap.Group, Align = UnitPoint.Leading },
                new View.Flex(PhysicalAxis.Vertical, proof, details) { Gap = Gap.Inner }) {
                Key = new Key.Named(nameof(RenderSource)),
                BoxSizing = new BoxSizing(Sizing.Fill, Sizing.Content),
            };
        }));

    internal static Rasm.Skia.Interfaces.Operation<Workspace> RenderAction(Workspace workspace, CultureInfo culture)
        => Row.Run<Workspace>(Wording.Write(culture, workspace.Picture.Frame.IsSome ? "Picture.Again" : "Picture.RenderEmpty"),
            static state => QueueRun.Act(state.Document, new RunAct.Now(state.Now))) with {
            Icon = Overlays.IconFor("Render"),
            Shown = static state => state.CanRender,
        };

    internal static Rasm.Skia.Interfaces.Operation<Workspace> Primary(Workspace workspace, CultureInfo culture)
        => (workspace.Run.InProgress, workspace.RenderingPreview) switch {
            (true, _) => Row.Run<Workspace>(Wording.Write(culture, "Run.OpenQueue"), static held => FinishingPanel.Page(held, PanelInterface.Views))
                with { Icon = Overlays.IconFor("Views") },
            (_, true) => Row.Run<Workspace>(Wording.Write(culture, "Rail.RenderStatus"), static held => FinishingPanel.Page(held, PanelInterface.Render))
                with { Icon = Overlays.IconFor("Render") },
            _ => RenderAction(workspace, culture),
        };

    internal static Option<string> RenderTiming(Workspace workspace, CultureInfo culture) {
        QueuedRender entry = workspace.Now;
        Option<string> span = workspace.Run.Time(entry).Map(time => Wording.FormatSpan(time, culture))
            .Map(text => entry.Clay.IsSome ? Wording.Write(culture, "Picture.ClaySpan", ("span", text)) : text);
        Option<string> clock = workspace.Run.TakeOf(entry.Id).Bind(static take => take.FinishedAt).Map(at => Wording.FormatClock(at, DarkroomPlugIn.Zone, culture));
        return (from length in span
                from at in clock
                select Wording.Write(culture, "Picture.SpanClock", ("span", length), ("clock", at))) || span || clock;
    }

    private static Seq<Row<Workspace>> Rendered(Workspace workspace, CultureInfo culture)
        => [
            RenderSource(culture, RenderTiming(workspace, culture)),
            Row.Run<Workspace>(Wording.Write(culture, "Picture.Return"), static state => FinishingPanel.Page(state, PanelInterface.Picture)),
            new Group<Workspace>(GradeTrack.WithSamples(LightPoint.Light), GradeTrack.WithSamples(LightPoint.Kelvin),
                GradeTrack.WithSamples(GradePanel.Contrast with { Name = Wording.Write(culture, "Picture.Contrast") })) {
                Name = Wording.Write(culture, "Picture.Test"), Folded = true,
            },
            .. Some(workspace.Picture.Changes.Count).Filter(static count => count > 0).Map(count => (Row<Workspace>)Row.Change<Workspace>(
                Wording.Write(culture, "Picture.ChangesCount", ("count", count)),
                static state => state.Tooled(state.View.Held<PictureTool.Changes>().IsSome ? None : Some<PictureTool>(new PictureTool.Changes())))).ToSeq(),
        ];

    internal static Seq<Row<Workspace>> ActiveRender(Workspace workspace, CultureInfo culture)
        => workspace.Picture.Active.Map(active => {
            bool paused = active.State.Status is RenderStatus.Paused;
            string caption = Wording.Write(culture, active.State.Status switch {
                RenderStatus.Waiting or RenderStatus.Initializing => "Pill.Preparing",
                RenderStatus.Paused => "Run.Paused",
                _ => "Pill.Rendering",
            });
            Row<Workspace> Control(string label, Func<RenderSession, IO<Unit>> act)
                => Row.Run<Workspace>(Wording.Write(culture, label), _ =>
                    RenderSession.Find(active.Id).Bind(found => found.Map(act).IfNone(unitIO)));
            Display<Workspace> words = Row.Show<Workspace>(caption, _ => new View.Text(caption) {
                Role = TypeRole.Heading,
                MaxLines = 1,
                Spoken = Accessible.Derived with { Role = AccessRole.Status, Label = caption, Live = AccessLive.Polite },
            });
            Row<Workspace> stop = Control("Pill.Stop", static render => render.Stop);
            return paused || active.State.CanPause
                ? Seq(words, Control(paused ? "Pill.Continue" : "Run.Pause", render => render.SetPaused(!paused)), stop)
                : Seq(words, stop);
        }).IfNone([]);

    internal static IO<Unit> Keep(Workspace workspace, GradedFrame frame, CultureInfo culture)
        => from draft in IO.lift(() => workspace.Now)
           let entry = workspace.Queue.Equivalent(draft).IfNone(() => draft with { Active = false })
           from saved in KeptFrames.Keep(entry.Id, workspace.View.Moment, frame, workspace.Run.Settings.KeptSide, frame.Stamp)
           from added in unless(workspace.Queue.Entries.Exists(held => held.Id == entry.Id), RenderQueue.Of(workspace.Document).Write(new Commit<RenderQueue>(
               Wording.Write(culture, "Undo.View.Added", ("view", entry.Label)),
               queue => queue.Added(entry)))).As()
           from shown in Workspace.Write(workspace.Document, view => view with {
               Entry = Some(entry.Id),
               PinnedPrints = [],
               DismissedStop = workspace.Picture.Stopped.Map(static stopped => stopped.Id),
           })
           select unit;

    internal static Seq<Row<Workspace>> Changes(Workspace workspace, CultureInfo culture) {
        Option<NodaTime.Duration> total = workspace.Run.Time(workspace.Now);
        string All()
            => total.Map(span => Wording.Write(culture, "Pill.RenderAllButton", ("span", Wording.FormatSpan(span, culture))))
            .IfNone(() => Wording.Write(culture, "Pill.All"));
        Option<(RenderRegion.Share Region, KeptGeneration Source)> patch =
            from frame in workspace.Picture.Frame
            from source in workspace.Picture.Kept
            where workspace.Now is { Size: RenderSize.Viewport, Overscan: 0d, Region: RenderRegion.Full, Series.IsNone: true }
                && workspace.View.Entry == Some(source.Entry)
                && !workspace.Picture.Changes.Global
            from area in RenderRegion.Around(frame.Camera, workspace.Picture.Changes.Bounds, padPixels: 0, minimumPixels: 1)
            select (area, source);
        return [
            Overlays.Said(Wording.Write(culture, "Pill.ChangesTitle", ("count", workspace.Picture.Changes.Count))),
            .. patch.Map<Row<Workspace>>(plan => Row.Run<Workspace>(Wording.Write(culture, "Pill.Patch"), held =>
                QueueRun.Act(held.Document, new RunAct.Patch(held.Now, plan.Source, plan.Region)))).ToSeq(),
            Row.Run<Workspace>(All(), static held => QueueRun.Act(held.Document, new RunAct.Now(held.Now with { Region = new RenderRegion.Full() }))),
            Row.Change<Workspace>(Wording.Write(culture, "Pill.Leave"), static held => held.Tooled(None)),
        ];
    }
}

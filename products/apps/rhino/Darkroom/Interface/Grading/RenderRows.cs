using System.Globalization;
using Darkroom.Interface.Picture;
using Darkroom.Queue.Frames;
using Darkroom.Queue.Planning;
using Darkroom.Queue.Runs;
using Rasm.Imaging.Effects;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.RhinoCommon.UI;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Controls.Sequences;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Editing;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Styling;
using Rasm.Skia;
using Rhino.Render;

namespace Darkroom.Interface.Grading;

internal static class RenderRows {
    internal static Group<DarkroomState> Render { get; } = new() {
        Content = static (snapshot, _, _, _) => snapshot.Targets.Head.ToSeq().Bind(room => Rendering(room, snapshot.Format.Culture)),
    };

    internal static Seq<Row<DarkroomState>> Rendering(DarkroomState room, CultureInfo culture)
        => room.Picture.Active.Filter(_ => room.RenderingPreview).Match(
            Some: active => ActiveRender(room, culture) + Some(room.Picture)
                .Filter(picture => picture.SourceId == active.Id && picture.Frame.IsSome)
                .Map<Row<DarkroomState>>(_ => RenderSource(culture, Some(DarkroomWords.FormatSpan(active.State.Elapsed, culture)))).ToSeq(),
            None: () => room.Picture.Frame.Match(_ => Rendered(room, culture), static () => []));

    private static Display<DarkroomState> RenderSource(CultureInfo culture, Option<string> note)
        => new((room, _) => room.Picture.Frame.Map<View>(source => {
            string camera = DarkroomPanes.CameraName(room);
            string dimensions = DarkroomWords.Write(culture, "Picture.Dimensions", ("width", source.Extent.Width), ("height", source.Extent.Height));
            View proof = new LivePicture(RenderPicture.Thumbnail(room, EffectChain.Empty)) {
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

    internal static Operation<DarkroomState> RenderAction(DarkroomState room, CultureInfo culture)
        => Row.Run<DarkroomState>(DarkroomWords.Write(culture, room.Picture.Frame.IsSome ? "Picture.Again" : "Picture.RenderEmpty"),
            static state => QueueRun.Act(state.Document, new RunAct.Now(state.Now))) with {
            Icon = DarkroomPanes.IconFor("Render"),
            Shown = static state => state.CanRender,
        };

    internal static Operation<DarkroomState> Primary(DarkroomState room, CultureInfo culture)
        => (room.Run.InProgress, room.RenderingPreview) switch {
            (true, _) => Row.Run<DarkroomState>(DarkroomWords.Write(culture, "Run.OpenQueue"), static held => DarkroomPanel.Page(held, DarkroomInterface.Views))
                with { Icon = DarkroomPanes.IconFor("Views") },
            (_, true) => Row.Run<DarkroomState>(DarkroomWords.Write(culture, "Rail.RenderStatus"), static held => DarkroomPanel.Page(held, DarkroomInterface.Render))
                with { Icon = DarkroomPanes.IconFor("Render") },
            _ => RenderAction(room, culture),
        };

    internal static Option<string> RenderTiming(DarkroomState room, CultureInfo culture) {
        QueuedRender entry = room.Now;
        Option<string> span = room.Run.Time(entry).Map(time => DarkroomWords.FormatSpan(time, culture))
            .Map(text => entry.Clay.IsSome ? DarkroomWords.Write(culture, "Picture.ClaySpan", ("span", text)) : text);
        Option<string> clock = room.Run.TakeOf(entry.Id).Bind(static take => take.FinishedAt).Map(at => DarkroomWords.FormatClock(at, DarkroomPlugIn.Zone, culture));
        return (from length in span
                from at in clock
                select DarkroomWords.Write(culture, "Picture.SpanClock", ("span", length), ("clock", at))) || span || clock;
    }

    private static Seq<Row<DarkroomState>> Rendered(DarkroomState room, CultureInfo culture)
        => [
            RenderSource(culture, RenderTiming(room, culture)),
            Row.Run<DarkroomState>(DarkroomWords.Write(culture, "Picture.Return"), static state => DarkroomPanel.Page(state, DarkroomInterface.Picture)),
            new Group<DarkroomState>(GradeTrack.WithSamples(LightPoint.Light), GradeTrack.WithSamples(LightPoint.Kelvin),
                GradeTrack.WithSamples(GradePanel.Contrast with { Name = DarkroomWords.Write(culture, "Picture.Contrast") })) {
                Name = DarkroomWords.Write(culture, "Picture.Test"), Folded = true,
            },
            .. Some(room.Picture.Changes.Count).Filter(static count => count > 0).Map(count => (Row<DarkroomState>)Row.Change<DarkroomState>(
                DarkroomWords.Write(culture, "Picture.ChangesCount", ("count", count)),
                static state => state.Tooled(state.View.Held<PictureTool.Changes>().IsSome ? None : Some<PictureTool>(new PictureTool.Changes())))).ToSeq(),
        ];

    internal static Seq<Row<DarkroomState>> ActiveRender(DarkroomState room, CultureInfo culture)
        => room.Picture.Active.Map(active => {
            bool paused = active.State.Status is RenderStatus.Paused;
            string caption = DarkroomWords.Write(culture, active.State.Status switch {
                RenderStatus.Waiting or RenderStatus.Initializing => "Pill.Preparing",
                RenderStatus.Paused => "Run.Paused",
                _ => "Pill.Rendering",
            });
            Row<DarkroomState> Control(string label, Func<RenderSession, IO<Unit>> act)
                => Row.Run<DarkroomState>(DarkroomWords.Write(culture, label), _ =>
                    RenderSession.Find(active.Id).Bind(found => found.Map(act).IfNone(unitIO)));
            Display<DarkroomState> words = Row.Show<DarkroomState>(caption, _ => new View.Text(caption) {
                Role = TypeRole.Heading,
                MaxLines = 1,
                Spoken = Accessible.Derived with { Role = AccessRole.Status, Label = caption, Live = AccessLive.Polite },
            });
            Row<DarkroomState> stop = Control("Pill.Stop", static render => render.Stop);
            return paused || active.State.CanPause
                ? Seq(words, Control(paused ? "Pill.Continue" : "Run.Pause", render => render.SetPaused(!paused)), stop)
                : Seq(words, stop);
        }).IfNone([]);

    internal static IO<Unit> Keep(DarkroomState room, GradedFrame frame, CultureInfo culture)
        => from draft in IO.lift(() => room.Now)
           let entry = room.Queue.Equivalent(draft).IfNone(() => draft with { Active = false })
           from saved in KeptFrames.Keep(entry.Id, room.View.Moment, frame, room.Run.Settings.KeptSide, frame.Stamp)
           from added in unless(room.Queue.Entries.Exists(held => held.Id == entry.Id), RenderQueue.Of(room.Document).Write(new Commit<RenderQueue>(
               DarkroomWords.Write(culture, "Undo.View.Added", ("view", entry.Label)),
               queue => queue.Added(entry)))).As()
           from shown in DarkroomState.Write(room.Document, view => view with {
               Entry = Some(entry.Id),
               PinnedPrints = [],
               DismissedStop = room.Picture.Stopped.Map(static stopped => stopped.Id),
           })
           select unit;

    internal static Seq<Row<DarkroomState>> Changes(DarkroomState room, CultureInfo culture) {
        Option<NodaTime.Duration> total = room.Run.Time(room.Now);
        string All()
            => total.Map(span => DarkroomWords.Write(culture, "Pill.RenderAllButton", ("span", DarkroomWords.FormatSpan(span, culture))))
            .IfNone(() => DarkroomWords.Write(culture, "Pill.All"));
        Option<(RenderRegion.Share Region, KeptGeneration Source)> patch =
            from frame in room.Picture.Frame
            from source in room.Picture.Kept
            where room.Now is { Size: RenderSize.Viewport, Overscan: 0d, Region: RenderRegion.Full, Series.IsNone: true }
                && room.View.Entry == Some(source.Entry)
                && !room.Picture.Changes.Global
            from area in RenderRegion.Around(frame.Camera, room.Picture.Changes.Bounds, padPixels: 0, minimumPixels: 1)
            select (area, source);
        return [
            DarkroomPanes.Said(DarkroomWords.Write(culture, "Pill.ChangesTitle", ("count", room.Picture.Changes.Count))),
            .. patch.Map<Row<DarkroomState>>(plan => Row.Run<DarkroomState>(DarkroomWords.Write(culture, "Pill.Patch"), held =>
                QueueRun.Act(held.Document, new RunAct.Patch(held.Now, plan.Source, plan.Region)))).ToSeq(),
            Row.Run<DarkroomState>(All(), static held => QueueRun.Act(held.Document, new RunAct.Now(held.Now with { Region = new RenderRegion.Full() }))),
            Row.Change<DarkroomState>(DarkroomWords.Write(culture, "Pill.Leave"), static held => held.Tooled(None)),
        ];
    }
}

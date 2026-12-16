using Microsoft.VisualStudio.Threading;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.UI.Controls;
using Rasm.UI.Interfaces;
using Rhino;
using Rhino.UI;

namespace Rasm.RhinoCommon.UI.Notices;

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class WorkProgress<T>(Atom<Content<T>> work, long total) : IProgress<int>, IProgress<(int Done, string Stage)> where T : notnull {
    private readonly Atom<Option<string>> _stage = Atom(Option<string>.None);

    public long Total => total;

    public IO<(Content<T> Content, Option<string> Stage)> Now
        => from content in work.ValueIO
           from stage in _stage.ValueIO
           select (content, stage);

    public HostEvent<Unit> Changed => HostEvent.Of(work).Signal + HostEvent.Of(_stage).Signal;

    public void Report(int value) => work.Swap(held => Advanced(held, value));

    public void Report((int Done, string Stage) value) => ignore((_stage.Swap(_ => Some(value.Stage)), work.Swap(held => Advanced(held, value.Done))));

    private Content<T> Advanced(Content<T> held, long done) => held.Requested(Some<Progress>(new Progress.Running(Some((done, total)))));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Progresses {

    // --- [GATES]

    private static readonly AtomHashMap<uint, Lazy<AsyncSemaphore>> s_gates = AtomHashMap<uint, Lazy<AsyncSemaphore>>();

    // --- [METERS]

    public static IO<T> Metered<T>(RhinoDoc doc, string label, long total, Func<WorkProgress<T>, IO<T>> work) where T : notnull
        => (from serial in IO.lift(() => doc.RuntimeSerialNumber)
            from gate in IO.lift(() => s_gates.FindOrAdd(serial, static () => new Lazy<AsyncSemaphore>(static () => new AsyncSemaphore(1))).Value)
            from entered in use(IO.liftAsync(environment => gate.EnterAsync(environment.Token)))
            from reading in atomIO<Content<T>>(new Content<T>.Pending())
            from progress in IO.lift(() => new WorkProgress<T>(reading, total))
            from metered in Meter(serial, label, progress)
            from forked in use(work(progress).Fork(), static fork => fork.Cancel)
            from escaped in HostEvent.Of<EventHandler, EventArgs>(static h => RhinoApp.EscapeKeyPressed += h, static h => RhinoApp.EscapeKeyPressed -= h, static react => (_, args) => react(args))
                .Within(_ => forked.Cancel)
                .OnMainThread
            from value in forked.Await
            select value).Bracket();

    private static IO<Unit> Meter<T>(uint serial, string label, WorkProgress<T> progress) where T : notnull
        => from shown in IO.lift(Fin<Unit> () => StatusBar.ShowProgressMeter(serial, 0, Position(progress.Total, progress.Total), LocalText.Of(label).Local, embedLabel: true, showPercentComplete: true) switch {
            1 => unit,
            -1 => Fault.Of(RhinoReason.Taken, label),
            var answer => Fault.Of(RhinoReason.Declined, (label, answer)),
        }).OnMainThread
           from hidden in Products.Released(IO.lift(() => StatusBar.HideProgressMeter(serial)).Bind(_ => IO.lift(static () => Eto.Forms.Taskbar.SetProgress(Eto.Forms.TaskbarProgressState.None))).OnMainThread)
           let drawn = progress.Now.Bind(now => Drawn(serial, label, progress.Total, now.Content, now.Stage)).OnMainThread
           from opened in drawn
           from moved in progress.Changed.PerTurn.Within(_ => drawn)
           select unit;

    private static IO<Unit> Drawn<T>(uint serial, string label, long total, Content<T> content, Option<string> stage) where T : notnull
        => content switch {
            Content<T>.Pending { Work: var work } => Metering(serial, LocalText.Of(stage.IfNone(label)).Local, total, work.Bind(static held => held switch {
                Progress.Running running => Some(running),
                Progress.Waiting or Progress.Done or Progress.Failed => None,
            })),
            Content<T>.Ready or Content<T>.Empty or Content<T>.Failed => unitIO,
        };

    private static IO<Unit> Metering(uint serial, string text, long total, Option<Progress.Running> running)
        => IO.lift(() => Eto.Forms.Taskbar.SetProgress(
                running.Bind(static held => held.Work).IsSome ? Eto.Forms.TaskbarProgressState.Progress : Eto.Forms.TaskbarProgressState.Indeterminate,
                running.Bind(static held => held.Share).Map(static share => (float)share).IfNone(0f)))
            >> IO.lift(() => StatusBar.UpdateProgressMeter(serial, text, running.Bind(static held => held.Work).Map(counts => Position(counts.Done, total)).IfNone(RhinoMath.UnsetIntIndex), absolute: true))
                .Map(static _ => unit);

    private static int Position(long done, long total)
        => total switch {
            > int.MaxValue => (int)((decimal)done * int.MaxValue / total),
            _ => (int)done,
        };
}

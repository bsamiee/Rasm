using System.Runtime.CompilerServices;
using Microsoft.VisualStudio.Threading;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Input;
using Rasm.Traversals;
using Rasm.UI.Controls;
using Rasm.UI.Interfaces;
using Rhino;
using Rhino.UI;

namespace Rasm.RhinoCommon.UI.Notices;

// --- [MODELS] --------------------------------------------------------------------------

public closed record ProgressScope {
    public sealed record Document(RhinoDoc Target) : ProgressScope;

    public sealed record AllDocuments : ProgressScope;
}

public sealed class WorkProgress<T>(Atom<Content<T>> work, long total) : IProgress<int>, IProgress<(int Done, string Stage)> where T : notnull {
    private readonly Lock _reporting = new();
    private Option<string> _stage;

    public long Total => total;

    public IO<(Content<T> Content, Option<string> Stage)> Now
        => IO.lift(() => {
            lock (_reporting) {
                return (work.Value, _stage);
            }
        });

    public HostEvent<Unit> Changed => HostEvent.Of(work).Signal;

    void IProgress<int>.Report(int value) => Report(value);

    void IProgress<(int Done, string Stage)>.Report((int Done, string Stage) value) => Report((value.Done, value.Stage));

    public void Report(long done) => Report(done, None);

    public void Report((long Done, string Stage) value) => Report(value.Done, Some(value.Stage));

    private void Report(long done, Option<string> stage) {
        lock (_reporting) {
            _stage = stage | _stage;
            work.Swap(held => held.Requested(Some<Progress>(new Progress.Running(Some((long.Clamp(done, 0, total > 0 ? total : long.MaxValue), total))))));
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Progresses {
    private static readonly ConditionalWeakTable<RhinoDoc, AsyncSemaphore> s_gates = new();
    private static readonly Atom<Seq<IO<Unit>>> s_taskbars = Atom(Seq<IO<Unit>>());

    public static IO<T> Metered<T>(ProgressScope scope, string label, long total, Func<WorkProgress<T>, IO<T>> work, bool cancelOnEscape = true) where T : notnull
        => (from entered in scope is ProgressScope.Document { Target: var doc }
                ? IO.lift(() => s_gates.GetValue(doc, static _ => new AsyncSemaphore(1)))
                    .Bind(gate => use(IO.liftAsync(environment => gate.EnterAsync(environment.Token)))).Map(unit)
                : unitIO
            from reading in atomIO<Content<T>>(new Content<T>.Pending())
            let progress = new WorkProgress<T>(reading, total)
            from metered in Meter(scope, label, progress).OnMainThread
            from forked in Scopes.Forked(IO.lift(() => work(progress)).Flatten())
            from escaped in when(cancelOnEscape, HeldKeys.Escaped.Within(_ => forked.Cancel, Delivery.Started).OnMainThread).As()
            from answer in forked.Await
            select answer).Bracket();

    private static IO<Unit> Meter<T>(ProgressScope scope, string label, WorkProgress<T> progress) where T : notnull
        => from meters in atomIO(HashSet<uint>())
           from released in Scopes.Released(IO.lift(() => meters.Value.Iter(Hide)).OnMainThread)
           let open = fun((uint serial) => Open(meters, serial, LocalText.Of(label).Local, progress.Total))
           let redraw = fun(((Content<T> Content, Option<string> Stage) reading) => Draw(meters, label, progress.Total, reading.Stage, Running(reading.Content)))
           let taskbar = progress.Now.Bind(static reading => IO.lift(() => Taskbar(Running(reading.Content))))
           from shown in Show(scope, open, meters, progress.Now.Bind(redraw))
           from foreground in Scopes.Acquired(s_taskbars.SwapIO(held => held.Cons(taskbar)), _ =>
               s_taskbars.SwapIO(held => held.Filter(meter => !ReferenceEquals(meter, taskbar)).Strict())
                   .Bind(static held => held.Head.IfNone(() => IO.lift(static () => Eto.Forms.Taskbar.SetProgress(Eto.Forms.TaskbarProgressState.None))))
                   .OnMainThread)
           from painted in taskbar
           from followed in progress.Changed.PerTurn.Within(_ => progress.Now.Bind(reading => redraw(reading) >>
               when(s_taskbars.Value.Head.Exists(meter => ReferenceEquals(meter, taskbar)), IO.lift(() => Taskbar(Running(reading.Content)))).As()))
           select unit;

    private static IO<Unit> Show(ProgressScope scope, Func<uint, IO<Unit>> open, Atom<HashSet<uint>> meters, IO<Unit> redraw)
        => scope switch {
            ProgressScope.Document { Target: var doc } => open(doc.RuntimeSerialNumber),
            ProgressScope.AllDocuments => AcrossDocuments(open, meters, redraw),
        };

    private static IO<Unit> AcrossDocuments(Func<uint, IO<Unit>> open, Atom<HashSet<uint>> meters, IO<Unit> redraw)
        => from closing in DocumentEvents.Closing.Marks.Within(serial =>
               IO.lift(() => {
                   Conversions.Present(meters.Value.Contains(serial), serial).Iter(Hide);
                   meters.Swap(held => held.Remove(serial));
               }))
           from arrived in (DocumentEvents.Created.Marks + DocumentEvents.Opened.Marks).PerTurn.Within(serials =>
               serials.Distinct().MapM(open).Map(unit) >> redraw)
           from initial in IO.lift(static () => toSeq(RhinoDoc.OpenDocuments(includeHeadless: false)).Map(static doc => doc.RuntimeSerialNumber).Strict())
           from shown in initial.MapM(open)
           select unit;

    private static IO<Unit> Open(Atom<HashSet<uint>> meters, uint serial, string label, long total)
        => IO.lift(Fin<Unit> () => (meters.Value.Contains(serial), RhinoDoc.FromRuntimeSerialNumber(serial)) switch {
            (false, { IsClosing: false, IsHeadless: false }) => StatusBar.ShowProgressMeter(
                serial, 0, (int)long.Clamp(total, 1, int.MaxValue), label, embedLabel: true, showPercentComplete: true) switch {
                1 => meters.Swap(held => held.Add(serial)).Return(unit),
                -1 => unit,
                var result => Fault.Of(RhinoReason.Declined, (label, serial, result)),
            },
            _ => unit,
        });

    private static void Hide(uint serial) => Optional(RhinoDoc.FromRuntimeSerialNumber(serial)).Iter(_ => StatusBar.HideProgressMeter(serial));

    private static Option<Progress.Running> Running<T>(Content<T> content) where T : notnull
        => content is Content<T>.Pending { Work: var work } ? work.Bind(static held => held is Progress.Running running ? Some(running) : None) : None;

    private static IO<Unit> Draw(Atom<HashSet<uint>> meters, string label, long total, Option<string> stage, Option<Progress.Running> running)
        => IO.lift(() => {
            string text = LocalText.Of(stage.IfNone(label)).Local;
            int position = running.Bind(static held => held.Work).Filter(static counts => counts.Total > 0).Map(counts => total > int.MaxValue
                ? (int)((decimal)counts.Done * int.MaxValue / total)
                : (int)counts.Done).IfNone(RhinoMath.UnsetIntIndex);

            meters.Value.Iter(serial => StatusBar.UpdateProgressMeter(serial, text, position, absolute: true));
        });

    private static void Taskbar(Option<Progress.Running> running)
        => running.Bind(static held => held.Share).Match(
            Some: static share => Eto.Forms.Taskbar.SetProgress(Eto.Forms.TaskbarProgressState.Progress, (float)share),
            None: static () => Eto.Forms.Taskbar.SetProgress(Eto.Forms.TaskbarProgressState.Indeterminate));
}

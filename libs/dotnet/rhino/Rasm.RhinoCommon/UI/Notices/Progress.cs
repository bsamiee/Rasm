using System.Runtime.CompilerServices;
using Eto.Forms;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Interfaces;
using Rhino;
using Rhino.UI;

namespace Rasm.RhinoCommon.UI.Notices;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record ProgressScope {
    public sealed record Document(RhinoDoc Target) : ProgressScope;

    public sealed record AllDocuments : ProgressScope;
}

public sealed class WorkProgress<T>(long total) : IProgress<int>, IProgress<(int Done, string Stage)> where T : notnull {
    private readonly Atom<(Option<Progress.Running> Running, Option<string> Stage)> _work = Atom((Option<Progress.Running>.None, Option<string>.None));

    public long Total => total;

    internal IO<(Option<Progress.Running> Running, Option<string> Stage)> Reading => _work.ValueIO;

    public IO<(Content<T> Content, Option<string> Stage)> Now
        => Reading.Map<(Content<T> Content, Option<string> Stage)>(static reading => (new Content<T>.Pending { Work = reading.Running.Map<Progress>(static running => running) }, reading.Stage));

    public HostEvent<Unit> Changed => HostEvent.Of(_work).Signal();

    void IProgress<int>.Report(int value) => Report(value);

    void IProgress<(int Done, string Stage)>.Report((int Done, string Stage) value) => Report((value.Done, value.Stage));

    public void Report(long done) => Report(done, None);

    public void Report((long Done, string Stage) value) => Report(value.Done, Some(value.Stage));

    private void Report(long done, Option<string> stage)
        => ignore(_work.Swap(held => (Some(new Progress.Running(Some((long.Clamp(done, 0, total > 0 ? total : long.MaxValue), total)))), stage | held.Stage)));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Progresses {
    private static readonly ConditionalWeakTable<RhinoDoc, Meter> s_meters = [];
    private static readonly Preference<IO<Unit>> s_taskbars = Notice.Display(IO.lift(static () => Taskbar.SetProgress(TaskbarProgressState.None)));

    public static IO<T> Metered<T>(ProgressScope scope, string label, long total, Func<WorkProgress<T>, IO<T>> work, Option<HostEvent<Unit>> cancel = default) where T : notnull
        => (from progress in IO.lift(() => new WorkProgress<T>(total))
            let show = fun((RhinoDoc doc) => s_meters.GetValue(doc, static open => new Meter(open.RuntimeSerialNumber)).Show(label, progress))
            from metered in (scope switch {
                ProgressScope.Document { Target: var doc } => show(doc),
                ProgressScope.AllDocuments => DocumentEvents.Each(show, HeadlessSources.None),
            }).OnMainThread
            from taskbar in Follow(s_taskbars, progress.Changed, unitIO, progress.Reading.Bind(static reading => IO.lift(() =>
                reading.Running.Bind(static running => running.Share).Match(
                    Some: static share => Taskbar.SetProgress(TaskbarProgressState.Progress, (float)share),
                    None: static () => Taskbar.SetProgress(TaskbarProgressState.Indeterminate))))).OnMainThread
            from forked in Scopes.Forked(IO.lift(() => work(progress)).Flatten())
            from cancelled in cancel.Traverse(trigger => trigger.Within(_ => forked.Cancel, Delivery.Started).OnMainThread).As()
            from answer in forked.Await
            select answer).Bracket();

    private static IO<Unit> Follow(Preference<IO<Unit>> display, HostEvent<Unit> changed, IO<Unit> start, IO<Unit> draw) {
        IO<Unit> show = start >> draw;
        return display.Held(show) >> changed.PerTurn().Within(_ => display.Read.Bind(current => when(ReferenceEquals(current, show), draw).As()));
    }

    private sealed class Meter {
        private readonly uint _serial;
        private readonly Preference<IO<Unit>> _display;
        private bool _owned;

        internal Meter(uint serial) => (_serial, _display) = (serial, Notice.Display(IO.lift(Hide)));

        internal IO<Unit> Show<T>(string label, WorkProgress<T> progress) where T : notnull
            => Follow(_display, progress.Changed, IO.lift(() => Open(label, progress.Total)),
                progress.Reading.Bind(reading => IO.lift(() => Conversions.Present(_owned, _serial).Iter(serial => {
                    int position = reading.Running.Bind(static running => running.Work).Filter(static counts => counts.Total > 0).Map(static counts => counts.Total > int.MaxValue
                        ? (int)((decimal)counts.Done * int.MaxValue / counts.Total)
                        : (int)counts.Done).IfNone(RhinoMath.UnsetIntIndex);
                    StatusBar.UpdateProgressMeter(serial, LocalText.Of(reading.Stage.IfNone(label)).Local, position, absolute: true);
                }))));

        private Fin<Unit> Open(string label, long total) {
            Hide();
            return RhinoDoc.FromRuntimeSerialNumber(_serial) is { IsClosing: false, IsHeadless: false }
                ? StatusBar.ShowProgressMeter(_serial, 0, (int)long.Clamp(total, 1, int.MaxValue), LocalText.Of(label).Local, embedLabel: true, showPercentComplete: total > 0) switch {
                    1 => ignore(_owned = true),
                    -1 => unit,
                    var result => Fault.Of(RhinoReason.Declined, (label, _serial, result)),
                }
                : unit;
        }

        private void Hide() {
            Optional(RhinoDoc.FromRuntimeSerialNumber(_serial)).Filter(_ => _owned).Iter(_ => StatusBar.HideProgressMeter(_serial));
            _owned = false;
        }
    }
}

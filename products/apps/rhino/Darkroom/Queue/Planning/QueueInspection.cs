using System.Runtime.CompilerServices;
using Darkroom.Looks;
using Darkroom.Queue.Runs;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.UI;
using Rasm.Skia.Mounting;
using Rhino;

namespace Darkroom.Queue.Planning;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class QueueInspection {
    private sealed record Reading(ViewSet Views, QueueTarget Target, QueueSettings Settings, bool OtherBusy, RenderFindings Findings, long Bytes);
    private sealed record Observation(bool Visible = false, long Revision = 0, Option<Reading> Measured = default) {
        internal Observation Invalidated => this with { Revision = Revision + 1, Measured = None };
    }

    private static readonly ConditionalWeakTable<RhinoDoc, Atom<Observation>> s_readings = [];
    private static readonly Atom<(uint Serial, long Revision)> s_changed = Atom((0u, 0L));

    internal static HostEvent<uint> Changed { get; } = (ViewList.Marks + Contents.Changes.Marks() + ContentEvent.Family.Of<ContentEvent.EnvironmentChosen>().Marks()
        + DocumentEvents.BlocksChanged.Marks() + DocumentEvents.MaterialsChanged.Marks()
        + DocumentEvents.PropertiesChanged.Marks() + DocumentEvents.Saved.Marks()).Choose(serial =>
            Optional(RhinoDoc.FromRuntimeSerialNumber(serial)).Map(doc => {
                _ = Of(doc).Swap(static state => state.Invalidated);
                return serial;
            })) + HostEvent.Of(s_changed).Choose(static mark => Some(mark.Serial));

    private static Atom<Observation> Of(RhinoDoc doc) => s_readings.GetValue(doc, static _ => Atom(new Observation()));

    internal static IO<bool> Visible(RhinoDoc doc) => Of(doc).ValueIO.Map(static state => state.Visible);

    internal static IO<Unit> Observe(RhinoDoc doc, ShownInterface<Workspace> panel) {
        Atom<Observation> cache = Of(doc);
        static bool Demanded(SessionState state) => !state.Hidden && state.Layout.Tool == PanelInterface.Views
            && state.Layout.Panel != PanelState.Closed && state.Layout.Panel != PanelState.Collapsed;

        IO<Unit> Update(SessionState state)
            => cache.ValueIO.Bind(prior => when(prior.Visible != Demanded(state),
                cache.SwapIO(current => current.Invalidated with { Visible = Demanded(state) }).Map(unit) >> Signal(doc)).As());

        return HostEvent.Of(panel.Session.Changed).Distinct(static _ => unit, Demanded).Within(Update)
            >> HostEvent.Of(LookLibrary.Of(doc).Changed).PerTurn().Within(_ => cache.ValueIO.Bind(state => state.Visible ? Refresh(doc) : unitIO))
            >> panel.Session.Shown.Bind(Update);
    }

    internal static IO<Unit> Refresh(RhinoDoc doc)
        => Of(doc).SwapIO(static state => state.Invalidated).Map(unit) >> Signal(doc);

    private static IO<Unit> Signal(RhinoDoc doc)
        => s_changed.SwapIO(mark => (doc.RuntimeSerialNumber, mark.Revision + 1)).Map(unit);

    internal static IO<(RenderFindings Findings, long RequiredBytes)> Measure(RhinoDoc doc, ViewSet views, QueueTarget target, QueueSettings settings, bool otherBusy) {
        Atom<Observation> rows = Of(doc);
        return from prior in rows.ValueIO
               from measured in prior.Measured.Filter(held => held.Views == views && held.Target == target && held.Settings == settings && held.OtherBusy == otherBusy)
                   .Match(Some: IO.pure, None: () =>
                       (from plan in QueuePlan.Inspect(doc, views, settings)
                        from found in QueueChecks.Measured(plan, views, target, settings, otherBusy ? Seq(RenderCheck.RhinoIdle) : [])
                        select new Reading(views, target, settings, otherBusy, found.Findings, found.RequiredBytes))
                       | @catch(static error => error.IsExpected && !error.Is(Errors.Cancelled), error => IO.pure(new Reading(views, target, settings, otherBusy,
                           new RenderFindings([new RenderFinding(CheckGrade.Refusal, error) { Job = error.FoldM(leaf => leaf is Fault<FinishingReason> fault ? fault.Index.ToSeq() : Seq<int>()).As().Head }]), 0L))))
               from stored in rows.SwapMaybeIO(current => Conversions.Present(
                   current.Revision == prior.Revision && current.Measured != Some(measured), current with { Measured = Some(measured) }))
               select (measured.Findings, measured.Bytes);
    }
}

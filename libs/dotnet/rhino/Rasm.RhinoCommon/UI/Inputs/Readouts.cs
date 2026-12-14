using System.Collections.Generic;
using Eto.Forms;
using Rasm.RhinoCommon.UI.Rows;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.Telemetry;
using Rhino.UI;

namespace Rasm.RhinoCommon.UI.Inputs;

// --- [MODELS] --------------------------------------------------------------------------

[RegularUnion]
public abstract partial record ReadoutSource<TValue> where TValue : notnull {
    public sealed record Model(ReadModel<TValue> Read) : ReadoutSource<TValue>;

    public sealed record Cell(Atom<TValue> Held) : ReadoutSource<TValue>;

    public sealed record Scoped(Func<RowScope, IO<TValue>> Read) : ReadoutSource<TValue>;

    internal IO<(TValue Value, HostEvent<TValue> Changes)> Watched(RowScope scope)
        => Switch(scope,
            model: static (held, model) =>
                from document in held.DocumentIO
                from watched in model.Read.Watch(document)
                select (watched.Value, watched.Changed.Choose(static change => Some(change.After))),
            cell: static (_, cell) => IO.lift(() => (cell.Held.Value, Subscriptions.Changed(cell.Held))),
            scoped: static (held, reading) => reading.Read(held).Map(value => (value, held.Listened(reading.Read))));

    internal IO<TControl> Live<TControl>(IO<TControl> build, Func<TControl, TValue, IO<Unit>> show, RowScope scope) where TControl : Control
        => from control in build
           from first in Watched(scope).Map(static watched => watched.Value).Bracket()
           from shown in show(control, first)
           from followed in ViewOps.Loaded(control,
               from watched in Watched(scope)
               from post in Mailboxes.Idle<Unit, TValue>(changed => changed.Find(unit).Traverse(state => show(control, state)).As().Map(static _ => unit))
               from current in post(unit, watched.Value)
               from attached in watched.Changes.Attach(state => post(unit, state))
               select unit)
           select control;
}

public sealed record ReadoutRow<TValue>(ReadoutSource<TValue> Source, Func<TValue, string> Format) : IRow<ReadoutRow<TValue>> where TValue : notnull {
    public RowShape Shape { get; init; } = RowShape.Inline;

    static IO<RowCells> IRow<ReadoutRow<TValue>>.Realize(IO<ReadoutRow<TValue>> latest, LocalizeStringPair label, RowScope scope)
        => from first in latest
           from live in first.Source.Live(
               from made in use(static () => new Label { TextAlignment = TextAlignment.Right, VerticalAlignment = VerticalAlignment.Center, Wrap = WrapMode.None })
               from digits in HostTheme.Applied(made, IHostPlatform.Current.Digits(made))
               select made,
               (made, state) => latest.Bind(current => IO.lift(() => { made.Text = current.Format(state); })), scope)
           select new RowCells(live, IO.pure(unit));
}

public sealed record ProgressRow<TValue>(ReadoutSource<Loading<TValue>> Source) : IRow<ProgressRow<TValue>> where TValue : notnull {
    public RowShape Shape { get; init; } = RowShape.Inline;

    static IO<RowCells> IRow<ProgressRow<TValue>>.Realize(IO<ProgressRow<TValue>> latest, LocalizeStringPair label, RowScope scope)
        => from first in latest
           from bar in use(static () => new ProgressBar { MinValue = 0 })
           from note in use(static () => new Label { Wrap = WrapMode.Word, VerticalAlignment = VerticalAlignment.Center })
           from live in first.Source.Live(Containers.Frame(() => new Panel { Content = bar }), (frame, work) =>
               Indicated(bar, work) >> IO.lift(() => {
                   note.Text = Conversions.Unset(work.Failure.Map(static error => error.Message));
                   frame.Content = work.Failure.IsSome ? note : bar;
               }), scope)
           select new RowCells(live, IO.pure(unit));

    internal static IO<Unit> Indicated(ProgressBar bar, Loading<TValue> work)
        => IO.lift(() => {
            (bar.Visible, bar.Indeterminate, bar.MaxValue, bar.Value) = work.Switch(
                pending: static pending => pending.Work.Match(
                    Some: static progress => (true, false, progress.Positions.MaxValue, progress.Positions.Value),
                    None: static () => (true, true, 1, 0)),
                ready: static _ => (false, false, 1, 0),
                failed: static _ => (false, false, 1, 0));
        });
}

public sealed record ComputedRow<TRequest, TValue>(TRequest Request, Func<TRequest, IO<TValue>> Compute, Func<TValue, IO<Unit>> Release, Func<TValue, IO<Control>> Shown)
    : IRow<ComputedRow<TRequest, TValue>>
    where TRequest : notnull
    where TValue : notnull {
    public RowShape Shape { get; init; } = RowShape.Block;

    static IO<RowCells> IRow<ComputedRow<TRequest, TValue>>.Realize(IO<ComputedRow<TRequest, TValue>> latest, LocalizeStringPair label, RowScope scope)
        => Products.Serialized(run =>
        from owned in IO.env
        from frame in Containers.Frame(static () => new Panel())
        from state in IO.lift(() => new Computation(
            Ref(Option<(TRequest Request, Guid Run, Loading<TValue> Content)>.None), Ref(Option<Owned<Control>>.None), Ref(Option<Owned<ForkIO<Unit>>>.None), frame))
        from retried in IO.lift(static () => new Listeners<Unit>())
        let shown =
            from row in latest
            from current in atomicIO(() => state.Held.Value)
            from control in Products.Replace(state.Body, Placed(current.Map(static held => held.Content).IfNone(new Loading<TValue>.Pending(None)), row.Shown, retried.Raise(unit), scope)).Scoped(owned)
            from placed in IO.lift(() => { frame.Content = control; })
            select unit
        from received in Mailboxes.Idle<Guid, Loading<TValue>>(arrived => run(
            atomicIO(() => state.Held.Swap(prior => prior.Map(held => arrived.Find(held.Run).Map(content => held with { Content = content }).IfNone(held))))
                .Bind(_ => shown)))
        let request = latest.Bind(row => row.Requested(state, received, shown, owned))
        from again in retried.Listen(_ => run(state.Forgotten >> request))
        select (new RowCells(frame, run(request)), (state.Forgotten >> state.Blanked).Finally(Products.Clear(state.Working))));

    private IO<Unit> Requested(Computation state, Func<Guid, Loading<TValue>, IO<Unit>> received, IO<Unit> shown, EnvIO owned)
        => unless(atomicIO(() => state.Held.Value.Exists(held => EqualityComparer<TRequest>.Default.Equals(held.Request, Request))), Started(state, received).Scoped(owned) >> shown).As();

    private IO<Unit> Started(Computation state, Func<Guid, Loading<TValue>, IO<Unit>> received)
        => from id in IO.lift(Guid.NewGuid)
           from pending in atomicIO(() => state.Held.Value = Some((Request, id, (Loading<TValue>)new Loading<TValue>.Pending(None))))
           from stopped in state.Blanked.Finally(Products.Clear(state.Working))
           from started in Products.Replace(state.Working, Products.Forked(Computed.Bind(content => received(id, content))))
           select unit;

    private IO<Loading<TValue>> Computed
        => +(Products.Acquired(Compute(Request), Release).Map(static Loading<TValue> (value) => new Loading<TValue>.Ready(value))
            | @catch(static error => !error.IsCancellation, static error => IO.lift(() => Session.Failed(error, nameof(ComputedRow<,>))).Map(Loading<TValue> (_) => new Loading<TValue>.Failed(error))));

    private static IO<Control> Placed(Loading<TValue> content, Func<TValue, IO<Control>> shown, IO<Unit> retry, RowScope scope)
        => content.Switch(
            (Shown: shown, Retry: retry, Scope: scope),
            pending: static (_, pending) =>
                from bar in use(static () => new ProgressBar())
                from ranged in ProgressRow<TValue>.Indicated(bar, pending)
                select (Control)bar,
            ready: static (held, ready) => held.Shown(ready.Value),
            failed: static (held, failed) =>
                from note in use(() => new Label { Text = failed.Error.Message, Wrap = WrapMode.Word, VerticalAlignment = VerticalAlignment.Center })
                from host in CommandHost.Open([[new Command<Invoke>.Run(new CommandAppearance("computed-retry", "Retry"), new Invoke.Effect(_ => held.Retry))]], held.Scope)
                from button in host.Buttons(IconSlot.Small)
                from line in Containers.Grid(new TableRow(new TableCell(note, scaleWidth: true), button))
                select line);

    private sealed record Computation(
        Ref<Option<(TRequest Request, Guid Run, Loading<TValue> Content)>> Held, Ref<Option<Owned<Control>>> Body, Ref<Option<Owned<ForkIO<Unit>>>> Working, Panel Frame) {
        public IO<Unit> Forgotten => atomicIO(() => { Held.Value = None; });

        public IO<Unit> Blanked => IO.lift(() => { Frame.Content = null; }) >> Products.Clear(Body);
    }
}

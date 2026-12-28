using Microsoft.VisualStudio.Threading;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino;

namespace Rasm.RhinoCommon.PlugIns;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record DocumentSlot<T>(Guid Key) where T : notnull {
    private closed record Entry(long Epoch) {
        public sealed record Empty(long Epoch) : Entry(Epoch);

        public sealed record Present(long Epoch, T Value) : Entry(Epoch);

        public sealed record Pending(long Epoch, AsyncManualResetEvent Ready) : Entry(Epoch);
    }

    private Ref<Entry> Cell(RhinoDoc doc) => doc.RuntimeData.GetValue(this, static _ => Ref<Entry>(new Entry.Empty(0)));

    private static Entry.Present Publish(Ref<Entry> cell, T value) {
        (Entry Prior, Entry.Present Next) changed = atomic(() => {
            Entry prior = cell.Value;
            Entry.Present next = new(prior.Epoch + 1, value);
            _ = cell.Swap(_ => next);
            return (prior, next);
        });
        (changed.Prior as Entry.Pending)?.Ready.Set();
        return changed.Next;
    }

    public IO<Option<T>> Read(RhinoDoc doc)
        => IO.lift(() => Optional(doc.RuntimeData.TryGetValue<Ref<Entry>>(this)).Bind(static cell => cell.Value switch {
            Entry.Present { Value: var value } => Some(value),
            Entry.Empty or Entry.Pending => None,
        })).OnMainThread;

    public IO<Unit> Write(RhinoDoc doc, T value) => IO.lift(() => ignore(Publish(Cell(doc), value))).OnMainThread;

    public IO<bool> Remove(RhinoDoc doc)
        => IO.lift(() => Optional(doc.RuntimeData.TryGetValue<Ref<Entry>>(this)).Exists(static cell =>
            atomic(() => cell.Value switch {
                Entry.Present { Epoch: var epoch } => cell.Swap(_ => new Entry.Empty(epoch + 1)) is Entry.Empty,
                Entry.Empty or Entry.Pending => false,
            }))).OnMainThread;

    public IO<T> GetOrAdd(RhinoDoc doc, IO<T> create)
        => IO.lift(() => {
            Ref<Entry> cell = Cell(doc);
            return (Cell: cell, Step: atomic<(Entry Entry, bool Creator)>(() => cell.Value switch {
                Entry.Present present => (present, false),
                Entry.Pending pending => (pending, false),
                Entry.Empty { Epoch: var epoch } => (cell.Swap(_ => new Entry.Pending(epoch + 1, new AsyncManualResetEvent(initialState: false))), true),
            }));
        }).OnMainThread.Bind(plan => plan.Step switch {
            (Entry.Present { Value: var value }, _) => IO.pure(value),
            (Entry.Pending { Ready: var ready }, false) => Session.Waited(token => ready.WaitAsync(token).ToUnit()) >> IO.lift(() => GetOrAdd(doc, create)).Flatten(),
            (Entry.Pending pending, true) => Load(plan.Cell, pending, create),
            (Entry.Empty, _) => IO.lift(() => GetOrAdd(doc, create)).Flatten(),
        });

    private static IO<T> Load(Ref<Entry> cell, Entry.Pending pending, IO<T> create)
        => create.Bind(value => IO.lift(() => atomic(() => cell.Value switch {
            Entry.Pending held when ReferenceEquals(held, pending) => ignore(cell.Swap(_ => new Entry.Present(held.Epoch + 1, value))).Return(value),
            Entry.Present newer => newer.Value,
            Entry.Empty or Entry.Pending => value,
        })))
            .Ensuring(result => IO.lift(() => {
                if (result.IsFail)
                    _ = atomic(() => ReferenceEquals(cell.Value, pending)
                        ? cell.Swap(_ => new Entry.Empty(pending.Epoch + 1))
                        : cell.Value);
                pending.Ready.Set();
            }));

    public IO<T> Hold(RhinoDoc doc, IO<T> create)
        => create.Bind(value => Scopes.Acquired(
            IO.lift(() => {
                Ref<Entry> cell = Cell(doc);
                return (Cell: cell, Held: Publish(cell, value));
            }).OnMainThread,
            static acquired => IO.lift(() => ignore(atomic(() =>
                ReferenceEquals(acquired.Cell.Value, acquired.Held)
                && acquired.Cell.Swap(held => new Entry.Empty(held.Epoch + 1)) is Entry.Empty))).OnMainThread)
            .Map(static acquired => acquired.Held.Value)).OnMainThread;
}

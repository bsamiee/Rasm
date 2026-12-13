using Rasm.RhinoCommon.Commands;
using Rhino.Commands;

namespace Darkroom.Queue;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record FrameReceipt(Guid Session, long Began, long Saved);

internal sealed record FrameEvents(uint Document, Guid Command, Guid Frame) {

    // --- [OBSERVATIONS]

    private bool DuplicateCommand { get; init; }
    private Option<long> Began { get; init; }
    private HashMap<Guid, bool> Finished { get; init; }
    private HashMap<Guid, long> Saved { get; init; }
    private HashMap<Guid, Error> Unreadable { get; init; }
    private Option<Result> Ended { get; init; }

    public FrameEvents Begin(Guid command, uint document, long at)
        => command == Command && document == Document
            ? Began.IsNone ? this with { Began = Some(at) } : this with { DuplicateCommand = true }
            : this;

    public FrameEvents Save(Guid session, Fin<Option<Guid>> frame, long at)
        => session != Guid.Empty && Began.Exists(began => at >= began)
            ? frame.Match(
                Succ: stored => stored == Some(Frame) ? this with { Saved = Saved.TryAdd(session, at) } : this,
                Fail: error => this with { Unreadable = Unreadable.TryAdd(session, error) })
            : this;

    public FrameEvents Finish(Guid session, uint document, bool succeeded)
        => session != Guid.Empty && document == Document && Began.IsSome
            ? this with { Finished = Finished.AddOrUpdate(session, previous => previous && succeeded, () => succeeded) }
            : this;

    public FrameEvents End(Guid command, uint document, Result result)
        => Began.IsSome && command == Command && document == Document
            ? Ended.IsNone ? this with { Ended = Some(result) } : this with { DuplicateCommand = true }
            : this;

    // --- [RECEIPTS]

    private Option<(Guid Session, long At)> UniqueSave
        => Saved.Count is 1 ? Saved.AsIterable().Head.Map(static row => (row.Key, row.Value)) : None;

    public bool Resolved => Ended.Exists(result => result is not Result.Success || DuplicateCommand || Saved.Count > 1
        || UniqueSave.Exists(saved => Finished.ContainsKey(saved.Session)));

    public bool Completed => Resolved || (Ended.IsSome && !Finished.IsEmpty);

    public Fin<FrameReceipt> Receipt(string label, int frame)
        => Fault.Of(DarkroomReason.Unsaved, (label, frame)) switch {
            var lost =>
                from began in Began.Filter(_ => !DuplicateCommand).ToFin(lost)
                from ended in Ended.ToFin(lost).Bind(static result => Results.Ended(result))
                from saved in UniqueSave.ToFin(Saved.IsEmpty
                    ? Unreadable.AsIterable().Find(row => Finished.ContainsKey(row.Key))
                        .Map(row => Fault.Of(DarkroomReason.Unsaved, (label, frame), inner: row.Value)).IfNone(lost)
                    : lost)
                from completed in Finished.Find(saved.Session).ToFin(lost)
                from succeeded in Fault.Unless(completed, DarkroomReason.Unrendered, (label, frame))
                select new FrameReceipt(saved.Session, began, saved.At),
        };
}

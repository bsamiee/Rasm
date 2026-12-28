using AppKit;
using CoreGraphics;
using Foundation;
using ObjCRuntime;
using Rasm.Editing;
using Rasm.Skia.Hosting;
using Rasm.Skia.Interactions;
using SkiaSharp;

namespace Rasm.Skia.AppKit.Input;

// --- [TYPES] ---------------------------------------------------------------------------

[Register]
internal sealed class AppKitDragging : NSObject, INSDraggingSource {
    private HashMap<nint, (Option<string> Token, Option<Func<EditPhase, IO<bool>>> Outside)> _carried;
    private Option<(nint Sequence, nint ChangeCount, Option<DataTransfer> Value)> _read;

    internal AppKitDragging() { }

    internal AppKitDragging(NativeHandle handle) : base(handle) { }

    // --- [DESTINATION]

    internal Option<DataTransfer> Read(INSDraggingInfo sender) {
        nint sequence = sender.DraggingSequenceNumber;
        NSPasteboard board = sender.DraggingPasteboard;
        nint count = board.ChangeCount;
        return _read.Filter(held => held.Sequence == sequence && held.ChangeCount == count).Match(
            Some: static held => held.Value,
            None: () => {
                Option<DataTransfer> resolved = AppKitPasteboard.Read(board);
                _read = Some((sequence, count, resolved));
                return resolved;
            });
    }

    internal void Finished() => _read = None;

    // --- [SOURCE]

    internal Fin<Unit> Begun(NSView source, NSEvent dragged, HostRequest.Drag request, Option<NSImage> preview) {
        using NSImage? image = preview.ValueUnsafe();
        Option<string> token = LocalTransfer.Carry(request.Transfer);
        return Try.lift(Fin<Unit> () => AppKitPasteboard.WithWriters(request.Transfer, token, writers =>
                AppKitPasteboard.Owned(toSeq(writers.Index()).Map(held => new Func<NSDraggingItem>(() => Item(held.Item, preview.Filter(_ => held.Index is 0), request.At))),
                    items => Optional(source.BeginDraggingSession([.. items], dragged, this)).ToFin(Fault.Of(SkiaReason.Refused, request.Pane))
                        .Map(session => ignore(_carried = _carried.Add(session.DraggingSequenceNumber, (token, request.Outside)))))))
            .Run().MapFail(error => token.Iter(LocalTransfer.Released).Return(error));
    }

    private static NSDraggingItem Item(INSPasteboardWriting writer, Option<NSImage> picture, SKPoint at) {
        NSDraggingItem item = new(writer);
        picture.Match(
            Some: image => item.SetDraggingFrame(new CGRect(at.X - image.Size.Width / 2, at.Y - image.Size.Height / 2, image.Size.Width, image.Size.Height), image),
            None: () => item.DraggingFrame = new CGRect(at.X, at.Y, 1, 1));
        return item;
    }

    [Export("draggingSession:sourceOperationMaskForDraggingContext:")]
    public NSDragOperation Masked(NSDraggingSession session, NSDraggingContext context)
        => context switch {
            NSDraggingContext.WithinApplication => NSDragOperation.Copy | NSDragOperation.Move,
            NSDraggingContext.OutsideApplication => LocalTransfer.Resolve(_carried.Find(session.DraggingSequenceNumber).Bind(static held => held.Token)
                    || Optional(session.DraggingPasteboard.GetStringForType(LocalTransfer.Format)))
                .Exists(static transfer => transfer is DataTransfer.Keys) ? NSDragOperation.None : NSDragOperation.Copy,
        };

    [Export("draggingSession:movedToPoint:")]
    public void Moved(NSDraggingSession session, CGPoint _)
        => _carried.Find(session.DraggingSequenceNumber).Bind(static held => held.Outside).Iter(outside =>
            session.AnimatesToStartingPositionsOnCancelOrFail = !Followed(outside, EditPhase.Step));

    private static bool Followed(Func<EditPhase, IO<bool>> outside, EditPhase phase)
        => MainThread.Observed(outside(phase).RunSafe(), nameof(HostRequest.Drag.Outside), None).IfFail(alternative: false);

    [Export("draggingSession:endedAtPoint:operation:")]
    public void Ended(NSDraggingSession session, CGPoint _, NSDragOperation operation) {
        nint sequence = session.DraggingSequenceNumber;
        Option<(Option<string> Token, Option<Func<EditPhase, IO<bool>>> Outside)> ended = _carried.Find(sequence);
        _carried = _carried.Remove(sequence);
        ended.Bind(static held => held.Token).Iter(LocalTransfer.Released);
        ended.Bind(static held => held.Outside).Iter(outside =>
            ignore(Followed(outside, operation is NSDragOperation.None && NSEvent.CurrentPressedMouseButtons is 0u ? EditPhase.Commit : EditPhase.Cancel)));
        _read = _read.Filter(held => held.Sequence != sequence);
    }

    protected override void Dispose(bool disposing) {
        if (disposing) {
            _carried.Iter(static (_, held) => held.Token.Iter(LocalTransfer.Released));
            (_carried, _read) = ([], None);
        }

        base.Dispose(disposing);
    }
}

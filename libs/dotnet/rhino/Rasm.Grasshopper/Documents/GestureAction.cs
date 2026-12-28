using Grasshopper2.Doc;
using Grasshopper2.Undo;
using Grasshopper2.Undo.Actions;

namespace Rasm.Grasshopper.Documents;

// --- [TYPES] ---------------------------------------------------------------------------

[GrasshopperIO.IoId("4f0c5d63-9b1e-4f43-8d0e-2a7c6b5e91d4")]
internal sealed class GestureAction : ObjectAction {
    private ObjectAction Inner { get; }

    private Guid Gesture { get; }

    internal GestureAction(ObjectAction inner, Guid gesture) : base(inner.Id, inner.Response) => (Inner, Gesture) = (inner, gesture);

    public GestureAction(GrasshopperIO.IReader reader) : base(reader) => (Inner, Gesture) = (reader.Storable<ObjectAction>(nameof(Inner)), reader.Guid128(nameof(Gesture)));

    public override void Store(GrasshopperIO.IWriter writer) {
        base.Store(writer);
        writer.Guid128(nameof(Gesture), Gesture);
        writer.Storable(nameof(Inner), Inner);
    }

    public override bool Extends(Grasshopper2.Undo.Action action) => action is GestureAction { Gesture: var gesture, Inner: var inner } && gesture == Gesture && Inner.Extends(inner);

    protected override void PrepareUndoInternal(Document doc, IDocumentObject obj) => _ = Inner.PrepareUndo(doc) ? unit : throw UndoException.CannotUndo;

    protected override void PerformUndoInternal(Document doc, IDocumentObject obj) => _ = Inner.PerformUndo(doc) ? unit : throw UndoException.CannotUndo;

    protected override void PrepareRedoInternal(Document doc, IDocumentObject obj) => _ = Inner.PrepareRedo(doc) ? unit : throw UndoException.CannotRedo;

    protected override void PerformRedoInternal(Document doc, IDocumentObject obj) => _ = Inner.PerformRedo(doc) ? unit : throw UndoException.CannotRedo;
}

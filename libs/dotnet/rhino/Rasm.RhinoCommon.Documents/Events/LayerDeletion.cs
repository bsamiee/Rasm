using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Documents.Events;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed unsafe record LayerDeletion(RhinoDoc Document, Seq<Layer> Layers, bool Quiet) {
    public static HostQuestion<LayerDeletion, Seq<Layer>> Asked { get; } = new(nameof(LayerDeletion), static (headless, document, answer) =>
        EventWatches.Register(
            nameof(LayerDeletion),
            new rhino_watch {
                kinds = rhino_event_flags.delete_layer_check, document = Conversions.Unset(document), headless = (rhino_headless_flags)headless,
                delivery = rhino_event_delivery.any_thread,
            },
            raised => Answered(raised, answer)));

    private static rhino_status Answered(rhino_event* raised, Func<LayerDeletion, Seq<Layer>> answer) {
        rhino_layer_deletion_event asking = raised->data.layer_deletion;
        Span<int> layers = new(asking.layers, checked((int)asking.count));
        Seq<int> asked = [.. layers];
        Optional(RhinoDoc.FromRuntimeSerialNumber(raised->document))
            .Map(document => {
                Seq<Option<Layer>> rows = asked.Map(index => Optional(document.Layers.FindIndex(index))).Strict();
                HashSet<Guid> kept = toHashSet(answer(new LayerDeletion(document, rows.Choose(identity).Strict(), asking.quiet)).Map(static layer => layer.Id));
                return rows.Map(row => row.Filter(layer => kept.Contains(layer.Id)).Map(static layer => layer.Index).IfNone(-1)).Strict();
            })
            .IfNone(() => asked.Map(static _ => -1).Strict())
            .AsSpan()
            .CopyTo(layers);
        return rhino_status.done;
    }
}

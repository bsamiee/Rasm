using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.RhinoCommon.UI;
using Rasm.Skia;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Styling;
using Rasm.Traversals;
using Rhino.DocObjects;

namespace MaterialStudio.Editing;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Inlay {
    private static IO<Unit> Lay(StudioState state)
        => MainLoop.Turn >> (from picked in Prompt.Of("Pick the closed curves and hatches of the drawing", new ObjectRequest(ObjectType.Curve | ObjectType.Hatch) {
            End = new SelectionEnd.OnEnter(), Scope = Some(SelectionScope.Groups),
        }).Ask(state.Document)
                             from drawing in PieceDrawing.Read(state.Document, new ObjectTarget.Ids(picked.Map(static row => row.ObjectId).Distinct().Strict()))
                             from drawn in IO.lift(Fault.Unless(!drawing.Value.Pieces.IsEmpty, RhinoReason.Missing, nameof(PieceDrawing.Pieces)))
                             from laid in Written(state, "Lay a Drawing", held => held with { Drawings = [drawing] })
                             select laid).OnMainThread;

    private static IO<Unit> Written(StudioState state, string label, Func<MaterialOverrides, MaterialOverrides> change) {
        Seq<PlacedObject> objects = state.Laid.Map(static row => row.Placed).Strict();
        return Building.Write(state, label, objects, MaterialOverrides.Edit(state.Document, objects, (_, held) => change(held)).Map(static _ => unit));
    }

    // --- [CONTROLS]

    internal static Group<StudioState> Drawing { get; } = new(
        Row.Run<StudioState>("Lay a Drawing", static state => Lay(state)) with {
            Help = "Each closed curve or hatch becomes a piece on the face it lies on, as in a marquetry. Name it, or its layer, after its wood: satinwood, or satinwood, shaded. A curve that runs across cuts the pieces it crosses. Lay the drawing again after you change it.",
        },
        Row.Show<StudioState>("Pieces", static state => new View.Text(string.Create(LocalText.Culture, $"{Pieces(state):N0} drawn pieces")) { Role = TypeRole.Note }) with {
            Shown = static state => Pieces(state) > 0,
        },
        Row.Run<StudioState>("Take the Drawing Off", static state => Written(state, "Take the Drawing Off", static held => held with { Drawings = [] })) with {
            Shown = static state => Pieces(state) > 0,
            Help = "The design lays its own pieces again.",
        }) {
        Name = "Drawn pieces",
        Shown = static state => !state.Laid.IsEmpty && state.Finish.IsSome,
    };

    private static int Pieces(StudioState state) => state.Laid.Sum(static row => row.Overrides.Drawings.Sum(static drawing => drawing.Value.Pieces.Count));
}

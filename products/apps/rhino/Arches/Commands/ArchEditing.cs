using System.Globalization;
using Arches.Masonry;
using Arches.Widgets;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.Traversals;
using Rasm.UI.Editing;
using Rasm.UI.Interfaces;
using Rhino;
using Rhino.DocObjects;

namespace Arches.Commands;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class ArchEditing {

    // --- [SELECTION]

    private static readonly Prompt<Seq<Guid>> s_arches = Prompt.Of("Select arches", new ObjectRequest(ObjectType.Curve | ObjectType.Brep) {
        Filter = Some<Func<RhinoObject, GeometryBase, ComponentIndex, bool>>(static (found, _, _) => Arch.Definition.State(found).IsSucc), End = new SelectionEnd.OnEnter(),
    }, static picks => IO.pure(picks.Map(static pick => pick.ObjectId).Strict()));

    private static IO<Unit> Selected(RhinoDoc doc, Seq<Guid> ids) => (Selection.Empty with { Objects = ids.Map(static id => (id, ObjectSelection.Persistent)) }).Select(doc, SelectionChange.Replaced);

    // --- [EDIT]

    public static CommandDefinition Edit { get; } = new("ArchEdit", CommandInput.Editing(
        "Value to change", ArchParts.All, static run => s_arches.Ask(run.Document).Bind(ids => Selected(run.Document, ids)).Map(_ => ArchState.Selected(run.Document)),
        static (run, source) => [
            new Operation<ArchState>(_ => Along(run.Document, source)) { Name = "Along" },
            new Update<ArchState>(static state => state.Arch.Rowed(state.Arch.Row with { Rail = None }).Map(state.With)) { Name = "Straight", Shown = static state => state.Arch.Row.Rail.IsSome },
        ])) {
        Presentation = new("ArchEdit") { Caption = "Edit", Help = "Edit arches by typing their values", Icon = ArchesPlugIn.Icon("Edit") },
    };

    private static IO<Unit> Along(RhinoDoc doc, StateSource<ArchState> source)
        => from rail in Prompt.Of("Curve the bays stand along", new ObjectRequest(ObjectType.Curve) {
               Filter = Some<Func<RhinoObject, GeometryBase, ComponentIndex, bool>>(static (found, _, _) => Arch.Definition.State(found).IsFail), PreSelection = new(Enabled: false), PostSelection = new(DeselectsFirst: false),
           }, static picks => IO.lift(() => ArchRail.Of(picks[0].Curve()))).Ask(doc)
           from written in source.Write(new Commit<ArchState>("Bays along a curve", state => state.Arch.Rowed(state.Arch.Row with { Rail = Some(rail) }).Map(state.With)))
           select written;

    // --- [STONES]

    public static CommandDefinition Stones { get; } = new("ArchStones", new CommandInput.Document(static run =>
        (from ids in s_arches.Ask(run.Document)
         from tolerances in Tolerances.Read(run.Document, Space.Model)
         from cut in ids.MapM(id => Cut(run.Document, tolerances, id))
         let said = Said(cut.Sum(static held => held.Stones.Count))
         from placed in run.Commit(said, cut.MapM(held => Loosened(run.Document, held)))
         from selected in Selected(run.Document, placed.Flatten().Strict())
         from told in run.Tell(said)
         select unit).Bracket())) {
        Presentation = new("ArchStones") { Caption = "Stones", Help = "Make every stone its own solid, numbered from the left foot", Icon = ArchesPlugIn.Icon("Stones") },
    };

    private static string Said(int count)
        => count switch {
            1 => "1 stone, grouped and numbered",
            _ => string.Create(CultureInfo.InvariantCulture, $"{count} stones, grouped and numbered"),
        };

    private static IO<(RhinoObject Object, Arch Arch, Seq<Brep> Stones)> Cut(RhinoDoc doc, Tolerances tolerances, Guid id)
        => from held in IO.lift(() => Conversions.Required(doc.Objects.FindId(id), subject: id))
           from arch in IO.lift(() => Arch.Definition.State(held))
           from stones in Products.Acquired(ArchGeometry.Stones(tolerances, arch))
           select (held, arch, stones.Values);

    private static IO<Seq<Guid>> Loosened(RhinoDoc doc, (RhinoObject Object, Arch Arch, Seq<Brep> Stones) cut)
        => from placed in cut.Stones.Map(static (stone, index) => (Stone: stone, Number: index + 1)).MapM(row => Placed(doc, cut.Object, row.Stone, row.Number))
           from grouped in Groups.Put(doc, None, new GroupSpec($"{cut.Arch.Shape.Type.Title} {cut.Object.Id:N}", new ObjectTarget.Ids(placed)))
           from removed in ObjectEdits.Remove(doc, new ObjectTarget.Ids([cut.Object.Id]), Prune.Delete)
           select placed;

    private static IO<Guid> Placed(RhinoDoc doc, RhinoObject arch, Brep stone, int number)
        => (from attributes in use(arch.Attributes.Duplicate)
            from named in IO.lift(() => attributes.Name = number.ToString(CultureInfo.InvariantCulture))
            from measured in Products.Accepted(() => attributes.SetUserString("Volume", RhinoQuantities.Of(doc).Write(new Rasm.UI.Editing.Quantities.Dimension.Spatial { Power = 3 }, stone.GetVolume() * double.Pow(LengthUnit.Scale(doc.ModelUnits, in LengthUnit.Meters), 3d))))
            from added in ObjectEdits.Add(doc, [new GeometryPair(stone, attributes)])
            select added[0]).Bracket();
}

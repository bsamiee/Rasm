using System.Globalization;
using Arches.Masonry;
using Arches.Widgets;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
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

    private static IO<Seq<Guid>> Picked(RhinoDoc doc)
        => from ids in Prompt.Of("Select arches", new ObjectRequest(ObjectType.Curve | ObjectType.Brep) {
               Filter = Some<Func<RhinoObject, GeometryBase, ComponentIndex, bool>>(static (found, _, _) => Arch.Definition.State(found).IsSucc), End = new SelectionEnd.OnEnter(),
           }, static picks => IO.pure(picks.Map(static pick => pick.ObjectId).Strict())).Ask(doc)
           from selected in (Selection.Empty with { Objects = ids.Map(static id => (id, ObjectSelection.Persistent)) }).Select(doc, SelectionChange.Replaced)
           select ids;

    // --- [EDIT]

    public static CommandDefinition Edit { get; } = new("ArchEdit", CommandInput.Editing(
        "Value to change", ArchParts.All, static run => Picked(run.Document).Map(_ => ArchState.Selected(run.Document)),
        static (run, source) => [
            new Operation<ArchState>(_ => Along(run.Document, source)) { Name = "Along" },
            new Update<ArchState>(static state => state.Arch.Rowed(state.Arch.Row with { Rail = None }).Map(state.With)) { Name = "Straight", Shown = static state => state.Arch.Row.Rail.IsSome },
        ]));

    private static IO<Unit> Along(RhinoDoc doc, StateSource<ArchState> source)
        => from rail in Prompt.Of("Curve the bays stand along", new ObjectRequest(ObjectType.Curve) {
               Filter = Some<Func<RhinoObject, GeometryBase, ComponentIndex, bool>>(static (found, _, _) => Arch.Definition.State(found).IsFail), PreSelection = new(Enabled: false), PostSelection = new(DeselectsFirst: false),
           }, static picks => IO.lift(() => ArchRail.Of(picks[0].Curve()))).Ask(doc)
           from written in source.Write(new Commit<ArchState>("Bays along a curve", state => state.Arch.Rowed(state.Arch.Row with { Rail = Some(rail) }).Map(state.With)))
           select written;

    // --- [STONES]

    public static CommandDefinition Stones { get; } = new("ArchStones", new CommandInput.Document(static run =>
        from ids in Picked(run.Document)
        from tolerances in Tolerances.Read(run.Document, Space.Model)
        from made in Commits.Commit(run.Document, "Arch stones", ids.MapM(id => Loosened(run.Document, tolerances, id)), Some<Redraw>(new Redraw.AllViews(Deferred: true)))
        select unit));

    private static IO<Unit> Loosened(RhinoDoc doc, Tolerances tolerances, Guid id)
        => (from held in IO.lift(() => Conversions.Required(doc.Objects.FindId(id), subject: id))
            from arch in IO.lift(() => Arch.Definition.State(held))
            from stones in Products.Acquired(ArchGeometry.Stones(tolerances, arch))
            from placed in stones.Values.Map((stone, index) => (Stone: stone, Number: index + 1)).MapM(row => Placed(doc, held, row.Stone, row.Number))
            from grouped in Groups.Put(doc, None, new GroupSpec($"{arch.Shape.Type.Title} {id:N}", new ObjectTarget.Ids(placed)))
            from removed in ObjectEdits.Remove(doc, new ObjectTarget.Ids([id]), Prune.Delete)
            select unit).Bracket();

    private static IO<Guid> Placed(RhinoDoc doc, RhinoObject arch, Brep stone, int number)
        => (from attributes in use(arch.Attributes.Duplicate)
            from named in IO.lift(() => attributes.Name = number.ToString(CultureInfo.InvariantCulture))
            from measured in Products.Accepted(() => attributes.SetUserString("Volume", RhinoQuantities.Of(doc).Write(new Rasm.UI.Editing.Quantities.Dimension.Spatial { Power = 3 }, stone.GetVolume() * double.Pow(LengthUnit.Scale(doc.ModelUnits, in LengthUnit.Meters), 3d))))
            from added in ObjectEdits.Add(doc, [new GeometryPair(stone, attributes)])
            select added[0]).Bracket();
}

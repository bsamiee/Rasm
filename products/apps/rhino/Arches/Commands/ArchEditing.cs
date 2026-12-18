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
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Interfaces;
using Rhino;
using Rhino.DocObjects;
using Rhino.Input.Custom;

namespace Arches.Commands;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class ArchEditing {

    // --- [SELECTION]

    private static readonly Prompt<Seq<Guid>> s_arches = Prompt.Of("Select arches", new ObjectRequest(ObjectType.Curve | ObjectType.Brep) {
        Filter = Some<GetObjectGeometryFilter>(static (found, _, _) => Arch.Definition.State(found).IsSucc), End = new SelectionEnd.OnEnter(),
    }, static picks => IO.pure(picks.Map(static pick => pick.ObjectId).Strict()));

    private static IO<Unit> Selected(RhinoDoc doc, Seq<Guid> ids)
        => (Selection.Empty
            with { Objects = ids.Map(static id => (id, ObjectSelection.Persistent)) }).Select(doc, SelectionChange.Replaced);

    // --- [EDIT]

    public static CommandDefinition Edit { get; } = new("ArchEdit", CommandInput.Editing(
        "Value to change", ArchParts.All, static run => s_arches.Ask(run.Document).Bind(ids => Selected(run.Document, ids)).Map(_ => ArchState.Selected(run.Document)),
        static (run, source) => [
            new Operation<ArchState>(_ => Along(run, source)) { Name = "Along" },
            new Update<ArchState>(static state => state.Arch.Rowed(state.Arch.Row with { Rail = None })
                .Map(state.With)) { Name = "Straight", Shown = static state => state.Arch.Row.Rail.IsSome },
        ])) {
        Presentation = new("ArchEdit") { Caption = "Edit", Help = "Edit arches by typing their values", Icon = ArchesPlugIn.Icon("Edit") },
    };

    private static IO<Unit> Along(CommandRun run, StateSource<ArchState> source) {
        const string label = "Bays along a curve";
        return Prompt.Of("Curve the bays stand along", new ObjectRequest(ObjectType.Curve) {
            Filter = Some<GetObjectGeometryFilter>(static (found, _, _) => Arch.Definition.State(found).IsFail), PreSelect = false, DeselectAllBeforePostSelect = false,
            UnselectObjectsOnExit = true,
        }, static picks => Scopes.Acquired(Calls.Of(() => picks[0].Curve())).Bind(curve => IO.lift(() => ArchRail.Of(curve))).Bracket()).Ask(run.Document)
            .Bind(rail => run.Commit(label, source.Write(new Commit<ArchState>(label,
                state => state.Arch.Rowed(state.Arch.Row with { Rail = Some(rail) }).Map(state.With)))) >> CommandRun.Tell(label);
    }

    // --- [STONES]

    public static CommandDefinition Stones { get; } = new("ArchStones", new CommandInput.Document(static run =>
        (from ids in s_arches.Ask(run.Document)
         from tolerances in Tolerances.Read(run.Document, Space.Model)
         from cut in ids.MapM(id => Cut(run.Document, tolerances, id))
         let said = Said(cut.Sum(static held => held.Stones.Count))
         let format = RhinoQuantities.Of(run.Document, coordinates: true)
         let volume = new Notation.Spatial { Power = 3 }
         from prepared in cut.MapM(held => Prepared(held, value => format.Write(volume, value)))
         from placed in run.Commit(said,
             from pieces in prepared.MapM(held => Loosened(run.Document, held.Source, held.Name, held.Members))
             from selected in Selected(run.Document, pieces.Flatten().Strict())
             select unit)
         from told in CommandRun.Tell(said)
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
           from writable in IO.lift(() => Fault.Unless(held.IsNormal && !held.IsReference && Optional(doc.Layers.FindIndex(held.Attributes.LayerIndex))
               .Exists(static layer => layer.IsVisible && !layer.IsLocked), RhinoReason.Unwritable, id))
           from arch in IO.lift(() => Arch.Definition.State(held))
           from stones in Scopes.Acquired(ArchGeometry.Stones(tolerances, arch))
           select (held, arch, stones.Values);

    private static IO<(Guid Source, string Name, Seq<GeometryPair> Members)> Prepared((RhinoObject Object, Arch Arch, Seq<Brep> Stones) cut, Func<double, string> measured)
        => from attributes in Scopes.Acquired(Scopes.Transfer(cut.Stones.Map((stone, index) =>
               IO.lift(() => stone.GetVolume()).Bind(volume => Numbered(cut.Object.Attributes, index + 1, measured(volume))))))
           select (cut.Object.Id, $"{cut.Arch.Shape.Type.Title} {cut.Object.Id:N}", cut.Stones.Zip(attributes, static (stone, data) => new GeometryPair(stone, data)).Strict());

    private static IO<Seq<Guid>> Loosened(RhinoDoc doc, Guid source, string name, Seq<GeometryPair> pieces)
        => from placed in ObjectEdits.Add(doc, pieces)
           from grouped in Groups.Put(doc, None, new GroupSpec(name, new ObjectTarget.Ids(placed)))
           from removed in ObjectEdits.Remove(doc, new ObjectTarget.Ids([source]), Prune.Delete)
           from deleted in IO.lift(() => Fault.Unless(removed.Contains(source), RhinoReason.Declined, source))
           select placed;

    private static IO<ObjectAttributes> Numbered(ObjectAttributes source, int number, string volume)
        => Scopes.Transfer(source.Duplicate, attributes =>
            from named in IO.lift(() => attributes.Name = number.ToString(CultureInfo.InvariantCulture))
            from measured in Calls.Accepted(() => attributes.SetUserString(nameof(VolumeMassProperties.Volume), volume))
            select attributes);
}

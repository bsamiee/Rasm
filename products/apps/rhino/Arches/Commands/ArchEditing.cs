using System.Globalization;
using Arches.Masonry;
using Arches.Profiles;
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
using Rasm.RhinoCommon.Widgets;
using Rasm.Traversals;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Interfaces;
using Rhino;
using Rhino.DocObjects;
using Rhino.Input.Custom;

namespace Arches.Commands;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class ArchEditing {
    internal const string AlongCurve = "Along";
    internal const string Straight = nameof(Straight);

    // --- [SELECTION]

    private static readonly Prompt<Seq<Guid>> s_arches = Prompt.Of("Select arches", new ObjectRequest(ObjectType.Curve | ObjectType.Brep) {
        Filter = Some<GetObjectGeometryFilter>(static (found, _, _) => Owner(found).IsSome), End = new SelectionEnd.OnEnter(),
    }, static picks => IO.pure(picks.Choose(static pick => Optional(pick.Object()).Bind(Owner).Map(static owner => owner.Id)).Distinct().Strict()));

    private static Option<RhinoObject> Owner(RhinoObject found) => Arch.Definition.OwnerOf(found).Filter(static owner => Arch.Definition.State(owner).IsSucc);

    private static IO<Unit> Selected(RhinoDoc doc, Seq<Guid> ids)
        => (Selection.Empty
            with { Objects = ids.Map(static id => (id, ObjectSelection.Persistent)) }).Select(doc, SelectionChange.Replaced);

    // --- [EDIT]

    private static readonly Domain<ArchType>.Offered s_profiles = new(toSeq(ArchType.Items));

    private static readonly Seq<Handle<ArchState>> s_editable = ArchParts.All.Map(static handle =>
        handle is Handle<ArchState, ArchType> profile ? profile with { Member = profile.Member with { Domain = static _ => s_profiles } } : handle).Strict();

    public static CommandDefinition Edit { get; } = new("ArchEdit", CommandInput.Editing(
        "Value to change", s_editable, static run => from ids in s_arches.Ask(run.Document)
            from selected in Selected(run.Document, ids)
            select ArchState.Selected(run.Document, ids.Head),
        static (run, source) => [
            new Operation<ArchState>(_ => Along(run, source)) { Name = AlongCurve },
            new Update<ArchState>(static state => state.Arch.Rowed(state.Arch.Row with { Rail = None })
                .Bind(state.Fitted)) { Name = Straight, Shown = static state => state.Arch.Row.Rail.IsSome },
        ])) {
        Presentation = new("ArchEdit") { Caption = "Edit", Help = "Edit arches by typing their values", Icon = ArchesPlugIn.Icon("Edit") },
    };

    private static IO<Unit> Along(CommandRun run, StateSource<ArchState> source) {
        const string label = "Bays along a curve";
        return Prompt.Of("Curve the bays stand along", new ObjectRequest(ObjectType.Curve) {
            Filter = Some<GetObjectGeometryFilter>(static (found, _, _) => Owner(found).IsNone), PreSelect = false, DeselectAllBeforePostSelect = false,
            UnselectObjectsOnExit = true,
        }, static picks => Scopes.Acquired(Calls.Of(() => picks[0].Curve())).Bind(curve => IO.lift(() => ArchRail.Of(curve))).Bracket()).Ask(run.Document)
            .Bind(rail => run.Commit(label, source.Write(new Commit<ArchState>(label,
                state => state.Arch.Rowed(state.Arch.Row with { Rail = Some(rail) }).Bind(state.Fitted)))) >> CommandRun.Tell(label);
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
         from placed in run.Commit(said, EditTransaction.Run(transaction =>
             from pieces in prepared.MapM(held => Loosened(run.Document, transaction, held.Source, held.Name, held.Members))
             from selected in Selected(run.Document, pieces.Flatten().Strict())
             select unit))
         from told in CommandRun.Tell(said)
         select unit).Bracket())) {
        Presentation = new("ArchStones") { Caption = "Stones", Help = "Make every stone its own solid, numbered from the left foot", Icon = ArchesPlugIn.Icon("Stones") },
    };

    private static string Said(int count)
        => count switch {
            1 => "1 stone, grouped and numbered",
            _ => string.Create(CultureInfo.InvariantCulture, $"{count} stones, grouped and numbered"),
        };

    private static IO<(RhinoObject Object, Seq<RhinoObject> Members, Arch Arch, Seq<Brep> Stones)> Cut(RhinoDoc doc, Tolerances tolerances, Guid id)
        => from held in IO.lift(() => Conversions.Required(doc.Objects.FindId(id), subject: id))
           from arch in IO.lift(() => Arch.Definition.State(held))
           from members in IO.lift(() => Arch.Definition.ObjectIds(held).Traverse(piece => Conversions.Required(doc.Objects.FindId(piece), subject: piece)
               .Bind(member => Fault.Unless(member.IsNormal && !member.IsReference && Optional(doc.Layers.FindIndex(member.Attributes.LayerIndex))
                   .Exists(static layer => layer.IsVisible && !layer.IsLocked), RhinoReason.Unwritable, piece).Map(_ => member))).As())
           from stones in Scopes.Acquired(ArchGeometry.Stones(tolerances, arch))
           select (held, members, arch, stones.Values);

    private static IO<(Seq<RhinoObject> Source, string Name, Seq<GeometryPair> Members)> Prepared(
        (RhinoObject Object, Seq<RhinoObject> Members, Arch Arch, Seq<Brep> Stones) cut, Func<double, string> measured)
        => from attributes in Scopes.Acquired(Scopes.Transfer(cut.Stones.Map((stone, index) =>
               IO.lift(() => stone.GetVolume() is > 0d and < double.PositiveInfinity and var volume
                   ? Fin.Succ(volume) : Fault.Of(RhinoReason.Unreadable, cut.Object.Id, index))
                   .Bind(volume => Numbered(cut.Object.Attributes, index + 1, measured(volume))))))
           select (cut.Members, $"{cut.Arch.Shape.Type.Title} stones", cut.Stones.Zip(attributes, static (stone, data) => new GeometryPair(stone, data)).Strict());

    private static IO<Seq<Guid>> Loosened(RhinoDoc doc, EditTransaction transaction, Seq<RhinoObject> source, string name, Seq<GeometryPair> pieces)
        => from placed in transaction.Apply(ObjectEdits.Add(doc, pieces), ids =>
               Calls.Each(ids.Map(id => Calls.Accepted(() => doc.Objects.Delete(id, quiet: true)))).Map(unit))
           from unique in IO.lift(() => Enumerable.Range(1, doc.Groups.Count + 1).Select(index => index is 1 ? name : $"{name} {index}")
               .First(candidate => doc.Groups.FindName(candidate) is null))
           from grouped in transaction.Apply(Groups.Put(doc, None, new GroupSpec(unique, new ObjectTarget.Ids(placed))),
               group => Groups.Remove(doc, new ComponentRef<Group>.ById(group.Id)).Map(unit))
           from removed in source.MapM(original => transaction.Apply(Calls.Accepted(() => doc.Objects.Delete(original, quiet: true, ignoreModes: false)),
               _ => Calls.Accepted(() => doc.Objects.Undelete(original))))
           select placed;

    private static IO<ObjectAttributes> Numbered(ObjectAttributes source, int number, string volume)
        => Scopes.Transfer(source.Duplicate, attributes =>
            from groups in IO.lift(attributes.RemoveFromAllGroups)
            from named in IO.lift(() => attributes.Name = number.ToString(CultureInfo.InvariantCulture))
            from measured in Calls.Accepted(() => attributes.SetUserString(nameof(VolumeMassProperties.Volume), volume))
            select attributes);
}

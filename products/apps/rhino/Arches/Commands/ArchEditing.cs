using System.Globalization;
using System.Numerics;
using Arches.Masonry;
using Arches.Profiles;
using Arches.Widgets;
using Rasm.Geometry;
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
using Rhino.Collections;
using Rhino.DocObjects;
using Rhino.Input.Custom;

namespace Arches.Commands;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class ArchEditing {
    internal const string AlongCurve = "Along";
    internal const string Straight = nameof(Straight);

    // --- [SELECTION]

    private static readonly ObjectRequest s_pickArches = new(ObjectType.Curve | ObjectType.Brep) {
        Filter = Some<GetObjectGeometryFilter>(static (found, _, _) => Owner(found).IsSome), End = new SelectionEnd.OnEnter(),
    };

    private static readonly Prompt<Seq<ObjRef>, Seq<Guid>> s_arches = Prompt.Of("Select arches", s_pickArches,
        static picks => IO.pure(picks.Choose(static pick => Optional(pick.Object()).Bind(Owner).Map(static owner => owner.Id)).Distinct().Strict()));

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
        static (run, source) => RowOptions(run.Document, commit => run.Commit(commit.Name, source.Write(commit)) >> CommandRun.Tell(commit.Name)))) {
        Presentation = new("ArchEdit") { Caption = "Edit", Help = "Edit arches by typing their values", Icon = ArchesPlugIn.Icon("Edit") },
    };

    internal static Seq<Command<ArchState>> RowOptions(RhinoDoc doc, Func<Commit<ArchState>, IO<Unit>> written) => [
        new Operation<ArchState>(_ => Prompt.Of("Curve the bays stand along", new ObjectRequest(ObjectType.Curve) {
            Filter = Some<GetObjectGeometryFilter>(static (found, _, _) => Owner(found).IsNone), PreSelect = false,
            DeselectAllBeforePostSelect = false, UnselectObjectsOnExit = true,
        }, static picks => Scopes.Acquired(Calls.Of(() => picks[0].Curve())).Bind(curve => IO.lift(() => ArchRail.Of(curve))).Bracket()).Ask(doc)
            .Bind(rail => written(new Commit<ArchState>("Bays along a curve", state => state.Arch.Rowed(state.Arch.Row with { Rail = Some(rail) }).Bind(state.Fitted))))) {
            Name = AlongCurve,
        },
        new Update<ArchState>(static state => state.Arch.Rowed(state.Arch.Row with { Rail = None }).Bind(state.Fitted)) {
            Name = Straight, Shown = static state => state.Arch.Row.Rail.IsSome,
        },
    ];

    public static CommandDefinition Thrust { get; } = new("ArchThrust", new CommandInput.Document(static run =>
        from selected in s_arches.Ask(run.Document)
        let masonry = selected.Filter(id => Optional(run.Document.Objects.FindId(id)).Exists(owner =>
            Arch.Definition.State(owner).ToOption().Exists(static arch => arch.Ring.IsSome))).Strict()
        from available in IO.lift(() => Fault.Unless(!masonry.IsEmpty, ArchReason.NoStones, selected))
        from changed in ArchState.Pinned(run.Document).SwapIO(prior => masonry.ForAll(prior.Contains)
            ? prior.RemoveRange(masonry) : prior.AddRange(masonry))
        select unit)) {
        Presentation = new("ArchThrust") { Caption = "Thrust", Help = "Show or hide the thrust line through the selected stone arches", Icon = ArchesPlugIn.Icon(nameof(Thrust)) },
    };

    // --- [STONES]

    internal sealed record StoneOutput(bool KeepOriginal = false);

    internal static Property<StoneOutput, bool> KeepOriginal { get; } = Property.Of(static (StoneOutput settings) => settings.KeepOriginal);

    private static IO<(Seq<Guid> Ids, StoneOutput Output)> StoneSelection(CommandRun run) {
        IO<(Seq<Guid> Ids, StoneOutput Output)> Asked(Request<Seq<ObjRef>> request)
            => new Stages<StoneOutput, (Seq<Guid> Ids, StoneOutput Output)>(new StoneOutput(), settings =>
            Prompt.Of(s_arches.Text, request, answer => s_arches.Answered(answer)
                .Map<StageStep<StoneOutput, (Seq<Guid>, StoneOutput)>>(ids => new StageStep<StoneOutput, (Seq<Guid>, StoneOutput)>.Done((ids, settings))))) {
                Properties = [KeepOriginal],
            }.Ask(run.Document);
        return run.Mode switch {
            RunMode.Scripted => (from selected in IO.lift(() => toSeq(run.Document.Objects.GetSelectedObjects(includeLights: false, includeGrips: false))
                                     .Choose(Owner).Map(static found => found.Id).Distinct().Strict()).OnMainThread
                                 from seeded in Scopes.Acquired(Scopes.Transfer(selected.Map(id => Calls.Of(() => new ObjRef(run.Document, id)))))
                                 from shown in Asked(s_pickArches with {
                                     PreSelect = false,
                                     DeselectAllBeforePostSelect = false,
                                     Picked = seeded,
                                 })
                                 select shown).Bracket(),
            RunMode.Interactive => Asked(s_arches.Request),
        };
    }

    public static CommandDefinition Stones { get; } = new("ArchStones", new CommandInput.Document(static run =>
        (from request in StoneSelection(run)
         from tolerances in Tolerances.Read(run.Document, Space.Model)
         from cut in request.Ids.MapM(id => Cut(run.Document, tolerances, id, request.Output.KeepOriginal))
         let said = Said(cut.Sum(static held => held.Stones.Count))
         let format = RhinoQuantities.Of(run.Document, coordinates: true)
         let volume = new Notation.Spatial { Power = 3 }
         from prepared in cut.MapM(held => Prepared(held, value => format.Write(volume, value)))
         from placed in run.Commit(said, EditTransaction.Run(transaction =>
             from pieces in prepared.MapM(held => Loosened(run.Document, transaction, held.Source, held.Name, held.Members))
             from selected in Selected(run.Document, pieces.Flatten().Strict())
             select unit))
         from told in CommandRun.Tell(said)
         select unit).Bracket()) { Properties = CommandProperties.Of(Some(new StoneOutput()), [KeepOriginal]) }) {
        Presentation = new("ArchStones") { Caption = "Stones", Help = "Make every stone its own solid, numbered from the left foot", Icon = ArchesPlugIn.Icon("Stones") },
    };

    private static string Said(int count)
        => count switch {
            1 => "1 stone, grouped and numbered",
            _ => string.Create(CultureInfo.InvariantCulture, $"{count} stones, grouped and numbered"),
        };

    private static IO<(RhinoObject Object, Seq<RhinoObject> Members, Arch Arch, Seq<Brep> Stones)> Cut(RhinoDoc doc, Tolerances tolerances, Guid id, bool keep)
        => from held in IO.lift(() => Conversions.Required(doc.Objects.FindId(id), subject: id)).OnMainThread
           from arch in IO.lift(() => Arch.Definition.State(held)).OnMainThread
           from linked in IO.lift(() => Fault.Unless(keep || !WallOpening.CutExists(doc, id, arch), ArchReason.OpeningHeld, id)).OnMainThread
           from members in IO.lift(() => keep ? Fin.Succ(Seq<RhinoObject>()) : Arch.Definition.ObjectIds(held).Traverse(piece => Conversions.Required(doc.Objects.FindId(piece), subject: piece)
               .Bind(member => Fault.Unless(member.IsNormal && !member.IsReference && Optional(doc.Layers.FindIndex(member.Attributes.LayerIndex))
                   .Exists(static layer => layer.IsVisible && !layer.IsLocked), RhinoReason.Unwritable, piece).Map(_ => member))).As()).OnMainThread
           from stones in Scopes.Acquired(ArchGeometry.Stones(tolerances, arch))
           select (held, members, arch, stones.Values);

    private static IO<(Seq<RhinoObject> Source, string Name, Seq<GeometryPair> Members)> Prepared(
        (RhinoObject Object, Seq<RhinoObject> Members, Arch Arch, Seq<Brep> Stones) cut, Func<double, string> measured)
        => from form in IO.lift(cut.Arch.Section.ToFin(Fault.Of(ArchReason.NoStones, cut.Object.Id)))
           let faces = ArchGeometry.Faces(cut.Arch, form).Strict()
           from order in IO.lift(() => Fault.Unless(cut.Stones.Count == cut.Arch.Row.Bays * faces.Count, RhinoReason.Mismatched, cut.Object.Id))
           from source in Scopes.Acquired(Calls.Of(() => cut.Object.Attributes.Duplicate()).OnMainThread)
           let profile = source.Name is { Length: > 0 } name ? name : cut.Arch.Shape.Type.Title
           let numbered = StoneOrder(form, faces)
           let indices = toSeq(Enumerable.Range(0, cut.Arch.Row.Bays)).Bind(bay => numbered.Map(index => bay * faces.Count + index)).Strict()
           from attributes in Scopes.Acquired(Scopes.Transfer(indices.Map((index, ordinal) =>
               IO.lift(() => cut.Stones[index].GetVolume() is > 0d and < double.PositiveInfinity and var volume
                   ? Fin.Succ(volume) : Fault.Of(RhinoReason.Unreadable, cut.Object.Id, index))
                   .Bind(volume => IO.lift(() => StoneData(cut.Arch, form, faces, index, volume))
                       .Bind(data => Numbered(source, ordinal + 1, measured(volume), data))))))
           select (cut.Members, $"{profile} stones", indices.Zip(attributes, (index, data) => new GeometryPair(cut.Stones[index], data)).Strict());

    internal static Seq<int> StoneOrder(RingSection section, Seq<Seq<Complex>> faces) {
        int stones = section.Stones.Count;
        Seq<int> jambs = toSeq(Enumerable.Range(stones, faces.Count - stones)).Strict();
        return (jambs.Filter(index => faces[index][0].Real < 0d) + toSeq(Enumerable.Range(0, stones))
            + jambs.Filter(index => faces[index][0].Real >= 0d).Rev()).Strict();
    }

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

    private static Fin<ArchivableDictionary> StoneData(Arch arch, RingSection section, Seq<Seq<Complex>> faces, int index, double volume) {
        (int bay, int member) = int.DivRem(index, faces.Count);
        bool voussoir = member < section.Stones.Count;
        string role = (voussoir, section.Ring.Keystone && section.Middle.Exists(member.Equals), faces[member][0].Real < 0d) switch {
            (true, true, _) => "Keystone",
            (true, false, _) => "Voussoir",
            (false, _, true) => "Left jamb",
            _ => "Right jamb",
        };
        ArchivableDictionary data = new();
        return Fault.Unless(data.Set("Bay", bay + 1) && data.Set("CourseIndex", member + 1) && data.Set("Role", role)
            && data.Set(nameof(VolumeMassProperties.Volume), volume) && (!voussoir || RingData(data, arch.Length, section, member)),
            RhinoReason.Unwritable, index + 1).Map(_ => data);
    }

    private static bool RingData(ArchivableDictionary data, double span, RingSection section, int index) {
        (Joint start, Joint end) = section.StoneEnds(index);
        (double inside, double outside) = section.EdgeLengths(index);
        return data.Set("IntradosLength", inside * span) && data.Set("ExtradosLength", outside * span)
            && data.Set("StartBedAngle", (start.Extrados - start.Intrados).Phase)
            && data.Set("EndBedAngle", (end.Extrados - end.Intrados).Phase);
    }

    private static IO<ObjectAttributes> Numbered(ObjectAttributes source, int number, string volume, ArchivableDictionary data)
        => Scopes.Transfer(source.Duplicate, attributes =>
            from groups in IO.lift(attributes.RemoveFromAllGroups)
            from identity in IO.lift(() => attributes.ObjectId = Guid.Empty)
            from named in IO.lift(() => attributes.Name = number.ToString(CultureInfo.InvariantCulture))
            from measured in Calls.Accepted(() => attributes.SetUserString(nameof(VolumeMassProperties.Volume), volume)
                && attributes.UserDictionary.Set("Stone", data))
            select attributes);
}

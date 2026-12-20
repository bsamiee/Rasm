using System.Globalization;
using System.Numerics;
using Arches.Modeling;
using Arches.Modeling.Masonry;
using Arches.Modeling.Placement;
using Arches.Modeling.Profiles;
using Arches.Viewport;
using Arches.Viewport.Controls;
using Rasm.Geometry.Statics;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.RhinoCommon.Widgets.Interaction;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Interfaces;
using Rasm.Traversals;
using Rhino;
using Rhino.Collections;
using Rhino.Commands;
using Rhino.DocObjects;
using Rhino.Input.Custom;

namespace Arches.Commands;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class ArchEditing {
    internal const string AlongCurve = "Along";
    internal const string Straight = nameof(Straight);

    // --- [SELECTION]

    private static readonly ObjectRequest s_pickArches = new(ObjectType.Curve | ObjectType.Brep) {
        Filter = Some<GetObjectGeometryFilter>(static (found, _, _) => ArchState.OwnerOf(found).IsSome), End = new SelectionEnd.OnEnter(),
    };

    private static readonly Prompt<Seq<ObjRef>, Seq<Guid>> s_arches = Prompt.Of("Select arches", s_pickArches,
        static picks => IO.pure(picks.Choose(static pick => Optional(pick.Object()).Bind(ArchState.OwnerOf).Map(static owner => owner.Id)).Distinct().Strict()));

    internal static IO<Unit> Selected(RhinoDoc doc, Seq<Guid> ids) => Selection.OfObjects(ids).Select(doc, SelectionChange.Replaced);

    // --- [EDIT]

    private static readonly Domain<ArchType>.Offered s_profiles = new(toSeq(ArchType.Items));

    public static CommandDefinition Edit { get; } = new("ArchEdit", CommandInput.Editing(
        "Value to change", ArchParts.All.Map(static handle =>
            handle is Handle<ArchState, ArchType> profile ? profile with { Member = profile.Member with { Domain = static _ => s_profiles } } : handle).Strict(),
        static run => from ids in s_arches.Ask(run.Document)
                      from selected in Selected(run.Document, ids)
                      select ArchState.Selected(run.Document, ids.Head),
        static (run, source) => RowOptions(run.Document, source, (commit, targets) =>
            run.Commit(commit.Name, source.Apply(commit, targets)) >> CommandRun.Tell(commit.Name)))) {
        Presentation = new("ArchEdit") { Caption = "Edit", Help = "Edit arches by typing their values", Icon = ArchesPlugIn.Icon("Edit") },
    };

    internal static Seq<Command<ArchState>> RowOptions(RhinoDoc doc, StateSource<ArchState> source,
        Func<Commit<ArchState>, Option<HashSet<Key>>, IO<Unit>> written) => [
        new Operation<ArchState>(_ =>
            from targets in source.Keyed.Traverse(static keyed => keyed.Read.Map(rows => toHashSet(rows.Map(static row => row.Identity)))).As()
            from rail in Prompt.Of("Curve the bays stand along", new ObjectRequest(ObjectType.Curve) {
                Filter = Some<GetObjectGeometryFilter>(static (found, _, _) => ArchState.OwnerOf(found).IsNone), PreSelect = false,
                DeselectAllBeforePostSelect = false, UnselectObjectsOnExit = true,
            }, static picks => Scopes.Acquired(Calls.Of(() => picks[0].Curve())).Bind(curve => IO.lift(() => ArcadeRail.Of(curve))).Bracket()).Ask(doc)
            from changed in written(new Commit<ArchState>("Bays along a curve",
                state => state.Arch.Rowed(state.Arch.Row with { Rail = Some(rail) }).Map(state.With)), targets)
            select unit) { Name = AlongCurve },
        new Update<ArchState>(static state => state.Arch.Rowed(state.Arch.Row with { Rail = None }).Map(state.With)) {
            Name = Straight, Shown = static state => state.Arch.Row.Rail.IsSome,
        },
    ];

    public static CommandDefinition Thrust { get; } = new("ArchThrust", new CommandInput.Document(static run =>
        from selected in s_arches.Ask(run.Document)
        let masonry = selected.Filter(id => Optional(run.Document.Objects.FindId(id)).Exists(owner =>
            ArchObjects.Definition.State(owner).ToOption().Exists(static arch => arch.Ring.IsSome))).Strict()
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
            RunMode.Scripted => (from selected in ArchState.SelectedOwners(run.Document).OnMainThread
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
         let format = RhinoQuantities.Of(run.Document, coordinates: true)
         let volume = new Notation.Spatial { Power = 3 }
         from prepared in request.Ids.MapM(id => Cut(run.Document, tolerances, id, request.Output.KeepOriginal, value => format.Write(volume, value)))
         let said = Said(prepared.Sum(static held => held.Members.Count))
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

    private static IO<(Seq<RhinoObject> Source, string Name, Seq<GeometryPair> Members)> Cut(
        RhinoDoc doc, Tolerances tolerances, Guid id, bool keep, Func<double, string> measured)
        => from owner in IO.lift(() => Conversions.Required(doc.Objects.FindId(id), subject: id)).OnMainThread
           from arch in IO.lift(() => ArchObjects.Definition.State(owner)).OnMainThread
           from linked in IO.lift(() => Fault.Unless(keep || !WallOpening.CutExists(doc, id, arch), ArchReason.OpeningHeld, id)).OnMainThread
           from members in IO.lift(() => keep ? Seq<RhinoObject>() : ArchObjects.Definition.ObjectIds(owner)
               .Traverse(piece => Conversions.Required(doc.Objects.FindId(piece), subject: piece).Bind(member =>
                   Fault.Unless(member.IsNormal && !member.IsReference && Optional(doc.Layers.FindIndex(member.Attributes.LayerIndex))
                       .Exists(static layer => layer.IsVisible && !layer.IsLocked), RhinoReason.Unwritable, piece).Map(_ => member))).As()).OnMainThread
           from bays in IO.lift(arch.Bays.Bind(arches => arches.Traverse(bay =>
               bay.Section.ToFin(Fault.Of(ArchReason.NoStones, id)).Map(section =>
                   (Bay: bay, Section: section, Faces: ArchGeometry.Faces(bay, section).Strict()))).As()))
           let offsets = bays.Scan(0, static (start, bay) => start + bay.Faces.Count)
           let layout = bays.Zip(offsets).Map((pair, bay) => StoneOrder(pair.First.Section, pair.First.Faces).Map(member =>
               (Index: pair.Second + member, Bay: bay, Member: member, Layout: pair.First))).Flatten().Strict()
           from stones in Scopes.Acquired(ArchGeometry.Stones(tolerances, arch))
           from order in IO.lift(() => Fault.Unless(stones.Values.Count == layout.Count, RhinoReason.Mismatched, id))
           from source in Scopes.Acquired(Calls.Of(() => owner.Attributes.Duplicate()).OnMainThread)
           let profile = source.Name is { Length: > 0 } name ? name : arch.Shape.Type.Title
           let numbered = layout.Map(piece => (Geometry: stones.Values[piece.Index], piece.Bay, piece.Member, piece.Layout)).Strict()
           from attributes in Scopes.Acquired(Scopes.Transfer(numbered.Map((piece, ordinal) =>
               IO.lift(() => piece.Geometry.GetVolume() is > 0d and < double.PositiveInfinity and var volume
                   ? StoneData(piece.Layout.Bay.Length, piece.Layout.Section, piece.Layout.Faces[piece.Member], piece.Bay, piece.Member, volume)
                       .Map(data => (Data: data, Volume: volume))
                   : Fault.Of(RhinoReason.Unreadable, id, ordinal))
                   .Bind(held => Numbered(source, ordinal + 1, measured(held.Volume), held.Data)))))
           select (members, $"{profile} stones", numbered.Zip(attributes, static (piece, data) => new GeometryPair(piece.Geometry, data)).Strict());

    internal static Seq<int> StoneOrder(RingSection section, Seq<Seq<Complex>> faces) {
        int stones = section.Stones.Count;
        Seq<int> jambs = toSeq(Enumerable.Range(stones, faces.Count - stones)).Strict();
        return (jambs.Filter(index => faces[index][0].Real < 0d) + toSeq(Enumerable.Range(0, stones))
            + jambs.Filter(index => faces[index][0].Real >= 0d).Rev()).Strict();
    }

    private static IO<Seq<Guid>> Loosened(RhinoDoc doc, EditTransaction transaction, Seq<RhinoObject> source, string name, Seq<GeometryPair> pieces)
        => from placed in transaction.Apply(ObjectEdits.Add(doc, pieces), ids =>
               Calls.Each(ids.Map(id => Calls.Accepted(() => doc.Objects.Delete(id, quiet: true)))).Map(unit))
           from unique in IO.lift(() => Enumerable.Range(1, doc.Groups.Count + 1).Select(index => index is 1 ? name : string.Create(CultureInfo.CurrentCulture, $"{name} {index}"))
               .First(candidate => doc.Groups.FindName(candidate) is null))
           from grouped in transaction.Apply(Groups.Put(doc, None, new GroupSpec(unique, new ObjectTarget.Ids(placed))),
               made => Groups.Remove(doc, new ComponentRef<Rhino.DocObjects.Group>.ById(made.Id)).Map(unit))
           from removed in source.MapM(original => transaction.Apply(Calls.Accepted(() => doc.Objects.Delete(original, quiet: true, ignoreModes: false)),
               _ => Calls.Accepted(() => doc.Objects.Undelete(original))))
           select placed;

    private static Fin<ArchivableDictionary> StoneData(double span, RingSection section, Seq<Complex> face, int bay, int member, double volume) {
        bool voussoir = member < section.Stones.Count;
        string role = (voussoir, section.Ring.Keystone && section.Middle.Exists(member.Equals), face[0].Real < 0d) switch {
            (true, true, _) => "Keystone",
            (true, false, _) => "Voussoir",
            (false, _, true) => "Left jamb",
            _ => "Right jamb",
        };
        ArchivableDictionary data = new();
        return Fault.Unless(data.Set("Bay", bay + 1) && data.Set("CourseIndex", member + 1) && data.Set("Role", role)
            && data.Set(nameof(VolumeMassProperties.Volume), volume) && (!voussoir || RingData(data, span, section, member)),
            RhinoReason.Unwritable, (bay, member)).Map(_ => data);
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

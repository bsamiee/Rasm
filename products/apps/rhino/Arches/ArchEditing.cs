using System.Globalization;
using System.Runtime.InteropServices;
using Arches.Placement;
using Arches.Viewport;
using Arches.Viewport.Controls;
using Arches.Viewport.Drawing;
using Arches.Viewport.Inspection;
using Arches.Walls;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Masonry;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Documents.Views;
using Rasm.RhinoCommon.Panels;
using Rasm.RhinoCommon.PlugIns.Commands;
using Rasm.RhinoCommon.PlugIns.Input;
using Rasm.RhinoCommon.PlugIns.Notices;
using Rasm.RhinoCommon.Units;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Gumballs;
using Rasm.RhinoCommon.Widgets.Interactions;
using Rasm.Skia.Panels;
using Rasm.Traversals;
using Rhino;
using Rhino.Commands;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Input.Custom;

namespace Arches;

// --- [COMPOSITION] ---------------------------------------------------------------------

[Guid("19621927-ab9e-4357-9166-f36fd8b9a14e")]
internal static class ArchPanel {
    private static readonly Group<ArchState> s_depths = new() {
        Name = "Order depths",
        Content = static (snapshot, _) => snapshot.Targets.Head.Bind(static state => state.Arch.Ring).ToSeq()
            .Bind(static ring => ring.Orders.Map(static Row<ArchState> (_, index) => Row.Of(ArchParameters.OrderDepth(index)))),
    };

    internal static PanelDefinition<ArchState> Definition { get; } = new(
        new Interface<ArchState>(new Tool<ArchState>(nameof(Arches), new Group<ArchState>(ArchEditing.Fields), s_depths)),
        static doc => ArchState.Selected(doc)) {
        Identity = typeof(ArchPanel),
        Presentation = new(nameof(ArchPanel)) { Caption = nameof(Arches), Icon = ArchesPlugIn.Icon(nameof(ArchEditing.Edit)) },
        Clock = TimeProvider.System,
    };
}

internal static class ArchEditing {
    internal enum ThrustVisibility { Toggle, On, Off }

    internal sealed record StoneOutput(bool DeleteInput = true, bool Blocks = true);

    internal const string AlongCurve = "Along";
    internal const string Straight = nameof(Straight);

    internal static Prompt<Seq<Guid>> Arches(CommandRun run)
        => Prompt.Of("Select arches", new ObjectRequest(ObjectType.Curve | ObjectType.Brep) {
            Filter = Some<GetObjectGeometryFilter>(static (found, _, _) => ArchState.OwnerOf(found).IsSome), Maximum = None, HoldsPreselectedObjects = run.Mode is RunMode.Scripted,
        }, static picks => IO.lift(() => ArchState.OwnersOf(picks.Choose(static pick => Optional(pick.Object()))).Map(static owner => owner.Id).Strict()));

    // --- [VALUES]

    private static readonly HashSet<Key> s_ofRow = HashSet(ArchParameters.Bays.Key, ArchParameters.Piers.Key, ArchParameters.OneSpringer.Key, ArchParameters.Heading.Key, ArchParameters.Tilt.Key, ArchParameters.Thrust.Key);

    private static Seq<Property<ArchState>> OfOne(ArchState state) => s_values.Filter(handle => handle.Offered(state) && !s_ofRow.Contains(handle.Value.Key)).Map(static handle => handle.Value).Strict();

    private static readonly Seq<PropertyHandle<ArchState>> s_values = ArchParts.All.Filter(static handle => handle.Value.Key != ArchParameters.Pier.Key).Map(static handle =>
        handle is PropertyHandle<ArchState, ArchType> profile ? profile with { Member = profile.Member with { Domain = static _ => ArchParameters.Types } } : handle).Strict();

    internal static Seq<Row<ArchState>> Fields => s_values.Map(static Row<ArchState> (handle) => Row.Of(handle.Value) with { Shown = handle.Offered }).Strict();

    internal static Seq<Property<ArchState>> Values { get; } = s_values.Map(static handle => handle.Value).Strict();

    internal static IO<Unit> Edit(CommandRun run)
        => from held in ArchState.SelectedOwners(run.Document)
           from ids in held.IsEmpty ? Arches(run).Ask(run.Document) : IO.pure(held)
           from selected in Selected(run.Document, ids)
           let source = ArchState.Selected(run.Document, ids.Head)
           from edited in run.Edit("What to change", source, static state => s_values.Filter(handle => handle.Offered(state)).Map(static handle => handle.Value).Strict(),
               [.. RowOptions(run.Document, source, commit => run.Commit(commit.Name, source.Write(commit)) >> Notice.Tell(commit.Name)),
                   .. BayOptions(run, source), .. Placing(run, ids)])
           select edited;

    // --- [ARCHES]

    internal static IO<Unit> Selected(RhinoDoc doc, Seq<Guid> ids)
        => IO.lift(() => ids.Choose(id => Optional(doc.Objects.FindId(id))).Bind(ArchObjects.Definition.ObjectIds).Strict())
            .Bind(parts => SelectionSet.OfObjects(parts).Select(doc, SelectionChange.Replace));

    internal static Seq<Command<ArchState>> RowOptions(RhinoDoc doc, StateSource<ArchState> source, Func<Commit<ArchState>, IO<Unit>> written) => [
        new Command<ArchState>.Run(_ =>
            from targets in source.Targets.Map(static rows => toHashSet(rows.Map(static row => row.Key)))
            from rail in Prompt.Of("Curve the arches stand along", new ObjectRequest(ObjectType.Curve) {
                Filter = Some<GetObjectGeometryFilter>(static (found, _, _) => ArchState.OwnerOf(found).IsNone), PreSelect = false,
                DeselectAllBeforePostSelect = false, UnselectObjectsOnExit = true,
            }, static picks => Scopes.Acquired(Calls.Of(() => picks[0].Curve())).Bind(curve => IO.lift(() => ArcadeRail.Of(curve))).Bracket()).Ask(doc)
            from changed in written(new Commit<ArchState>("Arches along a curve",
                state => state.Arch.Rowed(state.Arch.Row with { Rail = Some(rail) }).Map(state.With)) { Selection = Some(targets) })
            select unit) { Name = AlongCurve },
        new Command<ArchState>.Change(static state => state.Arch.Rowed(state.Arch.Row with { Rail = None }).Map(state.With)) {
            Name = Straight, Shown = static state => state.Arch.Row.Rail.IsSome,
        },
    ];

    // --- [BAYS]

    private static Seq<Command<ArchState>> BayOptions(CommandRun run, StateSource<ArchState> source) => [
        new Command<ArchState>.Run(state =>
            from bay in AskBay(run.Document, state)
            from edited in run.Edit("What to change on this arch", ArchState.OneBay(source, bay), OfOne, [
                new Command<ArchState>.Run(_ => run.Commit("Arch like its row", source.Write(new Commit<ArchState>("Arch like its row",
                    row => row.Touched ? row.Arch.Matched(bay).Map(row.With) : row)))) { Name = "LikeRow" },
            ])
            select edited) { Name = "OneArch", Shown = static state => state.Bays > 1 },
        new Command<ArchState>.Run(_ => run.Edit("What to change on every arch", ArchState.EveryBay(source), OfOne)) {
            Name = "EveryArch", Shown = static state => !state.Arch.Row.Altered.IsEmpty,
        },
    ];

    private static IO<int> AskBay(RhinoDoc doc, ArchState row)
        => Prompt.Of("Arch to change, or its number in the row", new ObjectRequest(ObjectType.Curve | ObjectType.Brep) {
            Filter = Some<GetObjectGeometryFilter>((found, _, _) => ArchObjects.Definition.OwnerOf(found).Exists(owner => owner.Id == row.Owner)),
            PreSelect = false, DeselectAllBeforePostSelect = false, AlreadySelectedObjectSelect = true,
        }, picks => IO.lift(() => Conversions.Present(picks[0].SelectionPoint()).Map(at => row.Arch.Stood.Map((bay, index) => (Index: index, Distance: bay.Span.DistanceTo(at)))
                .MinBy(static bay => bay.Distance).Index).ToFin(Fault.Of(ArchReason.NoArch, row.Owner))))
            .OnTyped(new Domain<int>.Measured(Scale.Count.Within(1d, row.Bays)), static number => IO.pure(number - 1)).Ask(doc);

    // --- [PLACING]

    private static Seq<Command<ArchState>> Placing(CommandRun run, Seq<Guid> ids) => [
        .. Seq(("Transform", false), ("Copy", true)).Map(choice => new Command<ArchState>.Run(state =>
            from arches in ArchObjects.Definition.States(run.Document).Read.Map(rows => rows.Filter(row => ids.Exists(row.Owner.Id.Equals)).Map(static row => row.State).Strict())
            from moved in Transformed(run.Document, ids, state.Arch.Span.Frame, ViewportTarget.Active, choice.Item1, choice.Item2, (transform, _) =>
                Monoid.combine(arches.Map(arch => arch.Moved(transform).Map(static next => ArchPreview.Contour(next, ArchPreview.Previous)).IfFail(Widget.Empty))))
            select moved) { Name = choice.Item1, Shown = _ => run.Mode is RunMode.Interactive }),
    ];

    internal static IO<Unit> Transformed(RhinoDoc doc, Seq<Guid> owners, Plane datum, ViewportTarget target, string name, bool copy, Func<Transform, RhinoViewport, Widget> preview) {
        GumballPlacement placement = new() { Basis = Some<GumballBasis>(datum), Viewport = target };
        return from subjects in IO.lift(() => owners.Traverse(id => Conversions.Required(doc.Objects.FindId(id), subject: id)
                   .Bind(owner => Members(doc, owner))).As().Map(static groups => toSeq(groups.Flatten().DistinctBy(static member => member.RuntimeSerialNumber))
                       .Map(static held => new ObjectReference(held.Id) { RuntimeSerial = Some(held.RuntimeSerialNumber) }).Strict())).OnMainThread
               from gumball in GumballRequest.On(doc, subjects, placement)
               from moved in Viewports.With(doc, target, row => Prompt.Of(name, gumball
                   .Previewed(move => move.ObjectTransform.Map(transform => preview(transform, row.Viewport)).IfNone(Widget.Empty)) with { Steps = None }).Ask(doc))
               from changed in moved.ObjectTransform.Filter(static transform => !transform.IsIdentity).Traverse(transform =>
                   from accepted in GumballRequest.On(doc, subjects, placement)
                   from placed in Commits.Commit(doc, name, ObjectEdits.Transform(doc,
                       new ObjectTarget.Serials(accepted.Subjects.Choose(static subject => subject.RuntimeSerial)), transform,
                       deleteOriginal: !copy && !moved.Edits.HasFlag(GumballEdits.Copy)), new Redraw.AllViews(Deferred: true))
                   select placed).As()
               select unit;
    }

    // --- [THRUST]

    public static CommandDefinition Thrust { get; } = new("ArchThrust", static run =>
        from request in new Stages<ThrustVisibility, (Seq<Guid> Ids, ThrustVisibility Shown)>(ThrustVisibility.Toggle, shown => Arches(run)
            .Bind(ids => IO.pure(Next.Done<ThrustVisibility, (Seq<Guid> Ids, ThrustVisibility Shown)>((ids, shown))))) {
            Rows = [.. Enum.GetValues<ThrustVisibility>().Select(static choice => Row.Change<ThrustVisibility>(choice.ToString(), _ => choice))],
        }.Ask(run.Document)
        from arches in IO.lift(() => request.Ids.Choose(id => Optional(run.Document.Objects.FindId(id)).Bind(static owner => ArchObjects.Definition.State(owner).ToOption())
            .Filter(static arch => arch.Ring.IsSome).Map(arch => (Id: id, Arch: WallOpening.Current(run.Document, id, arch)))).Strict())
        from available in IO.lift(() => Fault.Unless(!arches.IsEmpty, ArchReason.NoStones, request.Ids))
        let ids = arches.Map(static row => row.Id)
        from changed in ArchState.Pinned(run.Document).SwapIO(prior => request.Shown switch {
            ThrustVisibility.On => prior.TryAddRange(ids),
            ThrustVisibility.Off => prior.RemoveRange(ids),
            _ => ids.ForAll(prior.Contains) ? prior.RemoveRange(ids) : prior.TryAddRange(ids),
        })
        from told in changed.Contains(ids[0])
            ? arches.IterM(row => Pushed(row.Arch, RhinoQuantities.Of(run.Document)).Bind(Notice.Tell))
            : Notice.Tell("Thrust line hidden")
        select unit) {
        Presentation = new("ArchThrust") { Caption = "Thrust", Help = "Show or hide the thrust line through stone arches, and read its push and safety factor", Icon = ArchesPlugIn.Icon(nameof(Thrust)) },
    };

    private static IO<string> Pushed(Arch arch, QuantityFormat format)
        => arch.Standard.Map(bay => ThrustSolutions.Solve(bay).Map(standing => ThrustSolutions.Sentence(standing, bay).Written(format))
            | @catch(RhinoResults.Refused, error => IO.pure(LocalText.Of(ThrustSolutions.Unavailable(bay, error)).Local))).IfNone(static () => IO.pure(LocalText.Of(ArchReason.NoStones.Message).Local))
            .Map(said => $"{ArchState.Titled(arch.Shape)} · {said}");

    // --- [STONES]

    internal static Property<StoneOutput, bool> DeleteInput { get; } = Property.Of(static (StoneOutput settings) => settings.DeleteInput);

    public static CommandDefinition Stones { get; } = CommandDefinition.Of("ArchStones", new StoneOutput(), static (run, output) =>
        (from ids in run.Ask(Arches(run))
         from chosen in output.Read
         from tolerances in Tolerances.Read(run.Document, Space.Model)
         let format = RhinoQuantities.Of(run.Document, coordinates: true)
         let volume = new Notation.Spatial { Power = 3 }
         from prepared in ids.MapM(id => Cut(run.Document, tolerances, id, chosen, value => format.Write(volume, value)))
         let count = prepared.Sum(static held => held.Units.Count)
         let said = LocalText.Of(count is 1 ? "1 stone, grouped and numbered" : "{0} stones, grouped and numbered", LocalText.Culture.Figure(count)).Local
         from placed in run.Commit(said, prepared.MapM(held => Loosened(run.Document, held))
             .Bind(pieces => Selected(run.Document, pieces.Flatten().Strict())))
         from told in said.Cons(MasonryUnit.Schedule(prepared.Bind(static held => held.Units).Filter(static unit => !unit.Kind.Is(UnitKind.Mortar)).Strict(), tolerances.Absolute)
             .Map(row => Scheduled(row.Unit, row.Count, value => format.Write(Scale.Length.Notation, value)))).IterM(Notice.Tell)
         select unit).Bracket()) with {
        Presentation = new("ArchStones") { Caption = "Stones", Help = "Number the stones from the left foot and list how many of each to cut. Equal stones share a block. Turn Blocks off for individual solids.", Icon = ArchesPlugIn.Icon("Stones") },
    };

    private static string Scheduled(MasonryUnit unit, int count, Func<double, string> measured) {
        return LocalText.Of("{0} × {1}   {2} by {3}, {4} deep", LocalText.Of(unit.Kind.Is(UnitKind.Voussoir) ? "Stone" : unit.Kind.Name).Local, LocalText.Culture.Figure(count),
            measured(unit.Size.Length), measured(unit.Size.Height), measured(unit.Depth.IfNone(0d))).Local;
    }

    private static Fin<Seq<RhinoObject>> Members(RhinoDoc doc, RhinoObject owner, bool writable = false)
        => ArchObjects.Definition.ObjectIds(owner).Traverse(id =>
            from member in Conversions.Required(doc.Objects.FindId(id), subject: id)
            from accepted in Fault.Unless(!writable || member.IsNormal && !member.IsReference && Optional(doc.Layers.FindIndex(member.Attributes.LayerIndex))
                .Exists(static layer => layer.IsVisible && !layer.IsLocked), RhinoReason.Unwritable, id)
            select member).As();

    private sealed record CutStones(Seq<RhinoObject> Source, string Name, Seq<GeometryPair> Loose, Seq<InstanceSeries> Blocks, Seq<MasonryUnit> Units);

    private static IO<CutStones> Cut(RhinoDoc doc, Tolerances tolerances, Guid id, StoneOutput output, Func<double, string> measured)
        => from owner in IO.lift(() => Conversions.Required(doc.Objects.FindId(id), subject: id)).OnMainThread
           from arch in IO.lift(() => ArchObjects.Definition.State(owner).Bind(held =>
               Fault.Unless(!output.DeleteInput || WallOpening.Cuts.CutBy(doc, id, held).IsEmpty, ArchReason.OpeningHeld, id).Map(_ => held))).OnMainThread
           from members in IO.lift(() => output.DeleteInput ? Members(doc, owner, writable: true) : Seq<RhinoObject>()).OnMainThread
           from rows in IO.lift(() => ArchGeometry.Laid(tolerances, arch))
           from source in Scopes.Acquired(Calls.Of(() => owner.Attributes.Duplicate()).OnMainThread)
           let profile = source.Name is { Length: > 0 } name ? name : LocalText.Of(arch.Shape.Type.Title).Local
           let parts = rows.Map((row, index) => (row.Row, row.Stone, Number: index + 1, Form: row.Stone.Form(source.LayerIndex, tolerances.Absolute)))
           let groups = output.Blocks ? toSeq(parts.GroupBy(static part => part.Form.Definition)).Map(static group => toSeq(group).Strict()) : parts.Map(static part => Seq(part))
           from pieces in groups.MapM(group => (
               from body in Scopes.Acquired(ArchGeometry.Solid(tolerances, group[0].Stone))
               from volume in IO.lift(() => body.GetVolume() is > 0d and<double.PositiveInfinity and var held ? Fin.Succ(held) : Fault.Of(RhinoReason.Unreadable, id, group[0].Number))
               from attributes in Scopes.Acquired(Scopes.Transfer(group.Map(part =>
                   Numbered(source, part.Number, measured(volume), next => part.Stone.Describe(next, part.Row, volume)))))
               from moved in when(group.Count > 1, Calls.Accepted(() => body.Transform(Transform.PlaneToPlane(group[0].Form.Frame, Plane.WorldXY)))).As()
               select(Loose: group.Count is 1 ? Some(new GeometryPair(body, attributes[0])) : None,
                   Block: group.Count is 1 ? None : Some(new InstanceSeries(group[0].Form.Definition, body, source.LayerIndex,
                       group.Zip(attributes, static (part, data) => (Seq(Transform.PlaneToPlane(Plane.WorldXY, part.Form.Frame)), data)).Strict())))))
           select new CutStones(members, LocalText.Of("Stones of {0}", profile).Local,
               pieces.Choose(static piece => piece.Loose).Strict(), pieces.Choose(static piece => piece.Block).Strict(),
               rows.Map(static row => row.Stone.Unit.Placed(0d, row.Stone.Bay.Length) with { Depth = row.Stone.Through.Length }).Strict());

    private static IO<Seq<Guid>> Loosened(RhinoDoc doc, CutStones stones)
        => from loose in ObjectEdits.Add(doc, stones.Loose)
           from blocks in Instances.Place(doc, stones.Blocks)
           let placed = (loose + blocks).Strict()
           from unique in IO.lift(() => stones.Name.Unused(taken => doc.Groups.FindName(taken) is not null))
           from grouped in Groups.Add(doc, new GroupSpec(unique, new ObjectTarget.Ids(placed)))
           from removed in stones.Source.IterM(original => Calls.Accepted(() => doc.Objects.Delete(original, quiet: true, ignoreModes: false)))
           select placed;

    private static IO<ObjectAttributes> Numbered(ObjectAttributes source, int number, string volume, Func<ObjectAttributes, Fin<Unit>> described)
        => Scopes.Transfer(source.Duplicate, attributes =>
            from groups in IO.lift(attributes.RemoveFromAllGroups)
            from identity in IO.lift(() => attributes.ObjectId = Guid.Empty)
            from named in IO.lift(() => attributes.Name = number.ToString(CultureInfo.InvariantCulture))
            from measured in Calls.Accepted(() => attributes.SetUserString(nameof(VolumeMassProperties.Volume), volume))
            from placed in IO.lift(() => described(attributes))
            select attributes);
}

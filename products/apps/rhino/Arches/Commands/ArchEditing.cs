using System.Globalization;
using System.Numerics;
using Arches.Modeling;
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
using Rasm.Geometry.Statics;
using Rasm.Masonry.Arches;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Input.Gumballs;
using Rasm.RhinoCommon.UI.Notices;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Interaction;
using Rasm.Traversals;
using Rhino;
using Rhino.Collections;
using Rhino.Commands;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Input.Custom;

namespace Arches.Commands;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class ArchEditing {
    internal enum ThrustVisibility { Toggle, On, Off }

    internal sealed record StoneOutput(bool DeleteInput = true);

    internal const string AlongCurve = "Along";
    internal const string Straight = nameof(Straight);

    private static readonly ObjectRequest s_pickArches = new(ObjectType.Curve | ObjectType.Brep) {
        Filter = Some<GetObjectGeometryFilter>(static (found, _, _) => ArchState.OwnerOf(found).IsSome), End = new SelectionEnd.OnEnter(),
    };

    private static readonly Prompt<Seq<ObjRef>, Seq<Guid>> s_arches = Prompt.Of("Select arches", s_pickArches,
        static picks => IO.pure(picks.Choose(static pick => Optional(pick.Object()).Bind(ArchState.OwnerOf).Map(static owner => owner.Id)).Distinct().Strict()));

    private static Prompt<StageStep<TState, (Seq<Guid> Ids, TState Settings)>> Arches<TState>(CommandRun run, TState settings) where TState : notnull
        => (s_arches with { Request = s_pickArches with { HoldsPreselectedObjects = run.Mode is RunMode.Scripted } })
            .Bind(ids => IO.pure<StageStep<TState, (Seq<Guid> Ids, TState Settings)>>(new StageStep<TState, (Seq<Guid> Ids, TState Settings)>.Done((ids, settings))));

    // --- [VALUES]

    private static readonly Domain<ArchType>.Offered s_profiles = new(toSeq(ArchType.Items));

    private static readonly HashSet<Key> s_ofRow = HashSet(ArchParameters.Bays.Key, ArchParameters.Piers.Key, ArchParameters.Heading.Key, ArchParameters.Tilt.Key, ArchParameters.Thrust.Key);

    private static readonly Seq<Handle<ArchState>> s_values = ArchParts.All.Filter(static handle => handle.Value.Key != ArchParameters.Pier.Key).Map(static handle =>
        handle is Handle<ArchState, ArchType> profile ? profile with { Member = profile.Member with { Domain = static _ => s_profiles } } : handle).Strict();

    internal static Seq<Property<ArchState>> Values { get; } = s_values.Map(static handle => handle.Value).Strict();

    internal static IO<Unit> Edit(CommandRun run)
        => from held in ArchState.SelectedOwners(run.Document)
           from ids in held.IsEmpty ? s_arches.Ask(run.Document) : IO.pure(held)
           from selected in Selected(run.Document, ids)
           let source = ArchState.Selected(run.Document, ids.Head)
           from edited in run.Edit("Value to change", source, static state => s_values.Filter(handle => handle.Offered(state)).Map(static handle => handle.Value).Strict(),
               [.. RowOptions(run.Document, source, commit => run.Commit(commit.Name, source.Write(commit)) >> Notice.Tell(commit.Name)),
                   .. BayOptions(run, source), .. Placing(run, ids)])
           select edited;

    // --- [ARCHES]

    internal static IO<Unit> Selected(RhinoDoc doc, Seq<Guid> ids)
        => IO.lift(() => ids.Choose(id => Optional(doc.Objects.FindId(id))).Bind(ArchObjects.Definition.ObjectIds).Strict())
            .Bind(parts => Selection.OfObjects(parts).Select(doc, SelectionChange.Replaced));

    internal static Seq<Command<ArchState>> RowOptions(RhinoDoc doc, StateSource<ArchState> source,
        Func<Commit<ArchState>, IO<Unit>> written) => [
        new Command<ArchState>.Run(_ =>
            from targets in source.Targets.Map(static rows => toHashSet(rows.Map(static row => row.Identity)))
            from rail in Prompt.Of("Curve the bays stand along", new ObjectRequest(ObjectType.Curve) {
                Filter = Some<GetObjectGeometryFilter>(static (found, _, _) => ArchState.OwnerOf(found).IsNone), PreSelect = false,
                DeselectAllBeforePostSelect = false, UnselectObjectsOnExit = true,
            }, static picks => Scopes.Acquired(Calls.Of(() => picks[0].Curve())).Bind(curve => IO.lift(() => ArcadeRail.Of(curve))).Bracket()).Ask(doc)
            from changed in written(new Commit<ArchState>("Bays along a curve",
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
            from edited in run.Edit(string.Create(CultureInfo.CurrentCulture, $"Value of arch {bay + 1} to change"), ArchState.OneBay(source, bay),
                static one => s_values.Filter(handle => handle.Offered(one) && !s_ofRow.Contains(handle.Value.Key)).Map(static handle => handle.Value).Strict(), [
                    new Command<ArchState>.Run(_ => run.Commit("Arch like its row", source.Write(new Commit<ArchState>("Arch like its row",
                        row => row.Touched ? row.Arch.Matched(bay).Map(row.With) : row)))) { Name = "LikeRow" },
                ])
            select edited) { Name = "OneArch", Shown = static state => state.Bays > 1 },
    ];

    private static IO<int> AskBay(RhinoDoc doc, ArchState row)
        => (Prompt.Of("Arch of the row to change, or its number", new ObjectRequest(ObjectType.Curve | ObjectType.Brep) {
            Filter = Some<GetObjectGeometryFilter>((found, _, _) => ArchObjects.Definition.OwnerOf(found).Exists(owner => owner.Id == row.Owner)),
            PreSelect = false, DeselectAllBeforePostSelect = false, AlreadySelectedObjectSelect = true,
        }, picks => IO.lift(() => Conversions.Present(picks[0].SelectionPoint()).Map(at => row.Arch.Stood.Map((bay, index) => (Index: index,
                Distance: new Line(bay.Span.Start, bay.Span.End).ClosestPoint(at, limitToFiniteSegment: true).DistanceTo(at)))
                .MinBy(static bay => bay.Distance).Index).ToFin(Fault.Of(ArchReason.NoArch, row.Owner)))) with {
            Accepts = new() { Values = [AcceptedValue.Of(new Domain<int>.Measured(Scale.Count.Within(1d, row.Bays)), static number => IO.pure(number - 1))] },
        }).Ask(doc);

    // --- [PLACING]

    private static Seq<Command<ArchState>> Placing(CommandRun run, Seq<Guid> ids) => [
        .. Seq(("Transform", false), ("Copy", true)).Map(choice => new Command<ArchState>.Run(state =>
            from arches in ArchObjects.Definition.States(run.Document).Read.Map(rows => rows.Filter(row => ids.Exists(row.Owner.Id.Equals)).Map(static row => row.State).Strict())
            from moved in Transformed(run.Document, ids, state.Arch.Span.Frame, new ViewportTarget.Active(), choice.Item1, choice.Item2, (transform, _) =>
                Monoid.combine(arches.Map(arch => arch.Moved(transform).Map(static next => ArchPreview.Contour(next, ArchPreview.Previous)).IfFail(Widget.Empty))))
            select moved) { Name = choice.Item1, Shown = _ => run.Mode is RunMode.Interactive }),
    ];

    internal static IO<Unit> Transformed(RhinoDoc doc, Seq<Guid> owners, Plane datum, ViewportTarget target, string name, bool copy, Func<Transform, RhinoViewport, Widget> preview) {
        GumballPlacement placement = new() { Basis = Some<GumballBasis>(datum), Viewport = target };
        return from subjects in IO.lift(() => owners.Traverse(id => Conversions.Required(doc.Objects.FindId(id), subject: id).Bind(owner => ArchObjects.Definition.ObjectIds(owner)
                   .Traverse(member => Conversions.Required(doc.Objects.FindId(member), subject: member)
                       .Map(static held => new GumballSubject(held.Id) { RuntimeSerial = Some(held.RuntimeSerialNumber) })).As())).As()
                   .Map(static groups => groups.Flatten().Distinct().Strict()))
               from frame in GumballFrames.Resolve(doc, subjects, placement)
               from moved in Viewports.With(doc, target, row => Prompt.Of(name, GumballRequest.For(frame) with {
                   Whole = true,
                   Preview = Some<Func<GumballMove, Widget>>(move => move.ObjectTransform.Map(transform => preview(transform, row.Viewport)).IfNone(Widget.Empty)),
               }).Ask(doc))
               from changed in moved.ObjectTransform.Filter(static transform => !transform.IsIdentity).Traverse(transform =>
                   from accepted in GumballFrames.Resolve(doc, subjects, placement)
                   from placed in Commits.Commit(doc, name, ObjectEdits.Transform(doc,
                       new ObjectTarget.Serials(accepted.Subjects.Choose(static subject => subject.RuntimeSerial)), transform,
                       deleteOriginal: !copy && !moved.Edits.HasFlag(GumballEdits.Copy)), new Redraw.AllViews())
                   select placed).As()
               select unit;
    }

    // --- [THRUST]

    public static CommandDefinition Thrust { get; } = new("ArchThrust", static run =>
        from request in new Stages<ThrustVisibility, (Seq<Guid> Ids, ThrustVisibility Shown)>(ThrustVisibility.Toggle, shown => Arches(run, shown) with {
            Options = PromptOptions.Choose(toSeq(Enum.GetValues<ThrustVisibility>()).Map(choice => (choice.ToString(),
                fun((RhinoDoc _) => IO.pure<StageStep<ThrustVisibility, (Seq<Guid>, ThrustVisibility)>>(
                    new StageStep<ThrustVisibility, (Seq<Guid>, ThrustVisibility)>.Next(choice) { Undoable = false })))).Strict()),
        }).Ask(run.Document)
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
        => arch.Standard.Map(bay => ThrustSolutions.Solve(bay).Map(standing => ThrustReadout.Sentence(standing, format, bay))
            | @catch(static error => error.IsExpected && !error.IsCancellation, error => IO.pure(ThrustSolutions.Unavailable(bay, error)))).IfNone(IO.pure(ArchReason.NoStones.Message))
            .Map(said => $"{arch.Shape.Type.Title} · {said}");

    // --- [STONES]

    internal static Property<StoneOutput, bool> DeleteInput { get; } = Property.Of(static (StoneOutput settings) => settings.DeleteInput);

    public static CommandDefinition Stones { get; } = new("ArchStones", static run =>
        (from request in new Stages<StoneOutput, (Seq<Guid> Ids, StoneOutput Output)>(new StoneOutput(), settings => Arches(run, settings)) {
            Properties = [DeleteInput],
        }.Ask(run.Document)
         from tolerances in Tolerances.Read(run.Document, Space.Model)
         let format = RhinoQuantities.Of(run.Document, coordinates: true)
         let volume = new Notation.Spatial { Power = 3 }
         from prepared in request.Ids.MapM(id => Cut(run.Document, tolerances, id, !request.Output.DeleteInput, value => format.Write(volume, value)))
         let said = Said(prepared.Sum(static held => held.Members.Count))
         from placed in run.Commit(said, prepared.MapM(held => Loosened(run.Document, held.Source, held.Name, held.Members))
             .Bind(pieces => Selected(run.Document, pieces.Flatten().Strict())))
         from told in Notice.Tell(said)
         select unit).Bracket(), CommandProperties.Of(Some(new StoneOutput()), [DeleteInput])) {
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
               bay.Section.ToFin(Fault.Of(ArchReason.Line, id)).Map(section =>
                   (Bay: bay, Section: section, Faces: section.FacesTo(bay.Floor).Strict()))).As()))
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

    private static IO<Seq<Guid>> Loosened(RhinoDoc doc, Seq<RhinoObject> source, string name, Seq<GeometryPair> pieces)
        => from placed in ObjectEdits.Add(doc, pieces)
           from unique in IO.lift(() => Enumerable.Range(1, doc.Groups.Count + 1).Select(index => index is 1 ? name : string.Create(CultureInfo.CurrentCulture, $"{name} {index}"))
               .First(candidate => doc.Groups.FindName(candidate) is null))
           from grouped in Groups.Add(doc, new GroupSpec(unique, new ObjectTarget.Ids(placed)))
           from removed in source.IterM(original => Calls.Accepted(() => doc.Objects.Delete(original, quiet: true, ignoreModes: false)))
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

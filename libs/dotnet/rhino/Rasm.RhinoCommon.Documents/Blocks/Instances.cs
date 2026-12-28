using System.ComponentModel;
using System.Text.RegularExpressions;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.Storage.Digests;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Documents.Blocks;

// --- [TYPES] ---------------------------------------------------------------------------

[Flags]
public enum BlockEntry {
    None = 0,
    Keep = 1 << 0,
    Open = 1 << 1,
}

[Description("One shape in local coordinates. Each set of placements gives the shape its color and material through the instance")]
public sealed record InstanceSeries(DefinitionMetadata Metadata, GeometryBase Shape, int Layer, Seq<(Seq<Transform> Places, ObjectAttributes Attributes)> Sets) {
    public static DefinitionMetadata Measured(string kind, Seq<double> measures)
        => new($"{kind} {ContentKeys.Of(kind, hash => hash.Rows(measures, static (held, number) => held.Number(number))):x32}");

    internal IO<Guid> Definition(RhinoDoc doc)
        => Definitions.Find(doc, Metadata.Name).Bind(found => found.Match(
            Some: static held => IO.pure(held.Id),
            None: () => use(() => new ObjectAttributes {
                LayerIndex = Layer,
                ColorSource = ObjectColorSource.ColorFromParent,
                MaterialSource = ObjectMaterialSource.MaterialFromParent,
                LinetypeSource = ObjectLinetypeSource.LinetypeFromParent,
                PlotColorSource = ObjectPlotColorSource.PlotColorFromParent,
                PlotWeightSource = ObjectPlotWeightSource.PlotWeightFromParent,
            }).Bind(style => Definitions.Add(doc, Metadata, Point3d.Origin, [new GeometryPair(Shape, style)])))).Bracket();
}

public sealed record PlacedObject(RhinoObject Object, Transform Placement, Seq<InstanceObject> Within) {
    public static implicit operator PlacedObject(RhinoObject standing) => new(standing, Transform.Identity, []);

    public Option<ComponentIndex> Part { get; internal init; }

    public Seq<Guid> Path => Within.Map(static outer => outer.Id).Add(Object.Id).Strict();

    public RhinoObject Owner => Within.Head.Map<RhinoObject>(static outer => outer).IfNone(Object);

    public bool IsLocal => !Object.IsReference && Within.ForAll(static block => !block.IsReference && block.InstanceDefinition is { IsLinkedType: false, IsReference: false });

    public bool IsShared => Within.Exists(static block => block.InstanceDefinition.UseCount() > 1);

    public bool Shows(Option<Guid> viewport = default) => Shows(Object, viewport) && Within.ForAll(outer => Shows(outer, viewport));

    internal static bool Shows(RhinoObject item, Option<Guid> viewport)
        => item.Visible && viewport.ForAll(id => !item.Attributes.HasHideInDetailOverrideSet(id)
            && Optional(item.Document?.Layers.FindIndex(item.Attributes.LayerIndex)).Exists(layer => layer.PerViewportIsVisible(id)));

    public IO<ObjectAttributes> Attributes(RhinoDoc doc, Option<Guid> viewport = default)
        => ResolvedStyle.Inherited(doc, Object, Within, viewport).Bind(held => IO.lift(() => { _ = held.Own.Transform(Placement); return held.Own; })).OnMainThread;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static partial class Instances {

    // --- [FACTS]

    [GeneratedRegex(@"%<\s*BlockAttributeText\s*\(", RegexOptions.IgnoreCase | RegexOptions.CultureInvariant)]
    private static partial Regex BlockAttributeText { get; }

    extension(InstanceDefinition definition) {
        public IO<Seq<TextFields.InstanceAttributeField>> AttributeFields
            => IO.lift(() => toSeq(Conversions.Rows(definition.GetObjects()).Choose(static member => Optional(member.Geometry as AnnotationBase))
                .Bind(static text => toSeq(TextFields.GetInstanceAttributeFields(BlockAttributeText.Replace(Conversions.Unset(Optional(text.PlainTextWithFields)), "%<UserText(\"block\","))))
                .DistinctBy(static entry => entry.Key, StringComparer.OrdinalIgnoreCase)).Strict()).OnMainThread;
    }

    extension(InstanceObject instance) {
        public IO<Seq<(TextFields.InstanceAttributeField Field, string Value)>> AttributeFields
            => IO.lift(() => Conversions.Required(instance.InstanceDefinition)).Bind(static definition => definition.AttributeFields)
                .Map(entries => entries.Map(entry => (Field: entry, Value: Conversions.Unset(Conversions.Present(instance.Attributes.GetUserString(entry.Key)) || Optional(entry.DefaultValue)))).Strict())
                .OnMainThread;

        public IO<Option<RhinoObject>> SubObject(ComponentIndex component)
            => IO.lift(() => Optional(instance.SubObjectFromComponentIndex(component))).OnMainThread;

        public IO<Option<int>> NestingLevel(RhinoDoc doc, Guid definition)
            => Definitions.Local(doc, definition).Map(local => instance.UsesDefinition(local.Index, out int level) ? Some(level) : None).Bracket().OnMainThread;
    }

    // --- [PIECES]

    public static IO<Seq<PlacedObject>> Placed(Seq<RhinoObject> objects, Func<PlacedObject, BlockEntry>? enters = null)
        => IO.lift(() => objects.Bind(new Walk(enters ?? (static _ => BlockEntry.Open)).Of).Strict()).OnMainThread;

    public static Seq<PlacedObject> Placed(InstanceObject block, ComponentIndex part) {
        Walk walk = new(static _ => BlockEntry.Open);
        return part.ComponentIndexType is ComponentIndexType.InstanceDefinitionPart ? walk.Of(block, part.Index) : walk.Of(block);
    }

    [Description("Finds a piece again after an edit that kept the order of members but changed their ids")]
    public static IO<PlacedObject> Current(RhinoDoc doc, Guid owner, Option<ComponentIndex> part)
        => Calls.Of(() => doc.Objects.FindId(owner)).Bind(found => part.Match(
            Some: index => IO.lift(() => Conversions.Cast<InstanceObject>(found, owner).Bind(block => Conversions.Required(Placed(block, index).Head, subject: index))),
            None: () => IO.pure<PlacedObject>(found))).OnMainThread;

    private sealed class Walk {
        private readonly Func<PlacedObject, BlockEntry> _enters;
        private readonly Func<InstanceDefinition, (Seq<(Option<RhinoObject> Piece, int Index, int Inside)> Pieces, int Count)> _parts;

        internal Walk(Func<PlacedObject, BlockEntry> enters) {
            _enters = enters;
            _parts = memoUnsafe((InstanceDefinition definition) => {
                Seq<Option<RhinoObject>> pieces = toSeq(definition.GetObjects()).Map(static piece => Optional(piece)).Strict();
                Seq<int> starts = pieces.Scan(pieces.Count, (start, piece) => start + piece.Bind(static item => Defined(item)).Map(nested => _parts!(nested).Count).IfNone(0)).Strict();
                return (pieces.Map((piece, index) => (piece, index, starts[index])).Strict(), starts[pieces.Count]);
            });
        }

        internal Seq<PlacedObject> Of(RhinoObject item) => Entered(item, 0);

        internal Seq<PlacedObject> Of(InstanceObject block, int part) => Part(new PlacedObject(block, Transform.Identity, []), block, 0, part);

        private Seq<PlacedObject> Part(PlacedObject at, InstanceObject instance, int start, int part)
            => Inside(at, instance, start)
                .Find(child => child.Index == part || Defined(child.Piece.Object).Exists(nested => part >= child.Start && part < child.Start + _parts(nested).Count))
                .ToSeq().Bind(child => child.Index != part && child.Piece.Object is InstanceObject nested
                    ? Part(child.Piece, nested, child.Start, part) : Entered(child.Piece, child.Start));

        private Seq<PlacedObject> Entered(PlacedObject at, int start) => (_enters(at), at.Object) switch {
            (BlockEntry.None, _) => [],
            (var entry, InstanceObject instance) => (entry.HasFlag(BlockEntry.Keep) ? Seq(at) : []) + (entry.HasFlag(BlockEntry.Open) ? Inside(at, instance, start).Bind(child => Entered(child.Piece, child.Start)) : []),
            _ => Seq(at),
        };

        private Seq<(PlacedObject Piece, int Index, int Start)> Inside(PlacedObject at, InstanceObject instance, int start) {
            Transform placement = at.Placement * instance.InstanceXform;
            Seq<InstanceObject> within = at.Within.Add(instance);
            return Defined(instance).ToSeq().Bind(definition => _parts(definition).Pieces).Bind(row => row.Piece.ToSeq().Map(piece => (
                new PlacedObject(piece, placement, within) { Part = Some(new ComponentIndex(ComponentIndexType.InstanceDefinitionPart, start + row.Index)) },
                start + row.Index, start + row.Inside)));
        }

        private static Option<InstanceDefinition> Defined(RhinoObject item) => Optional((item as InstanceObject)?.InstanceDefinition);
    }

    // --- [PLACEMENT]

    public static IO<Seq<Guid>> Place(RhinoDoc doc, Seq<InstanceSeries> series)
        => Commits.Write(doc, series.MapM(row =>
            from definition in row.Definition(doc)
            from sets in row.Sets.MapM(set => Place(doc, definition, set.Places, attributes: Some(set.Attributes)))
            select sets.Flatten().Strict()).Map(static ids => ids.Flatten().Strict()));

    public static Fin<Seq<Step<ObjectAttributes>>> Filled(HashMap<string, string> values)
        => Calls.Each(toSeq<(string Key, string Value)>(values), static (entry, index) =>
            Fault.Unless(!string.IsNullOrWhiteSpace(entry.Key), RhinoReason.Unqualified, entry.Key, index)
                .Map(_ => Step.Of<ObjectAttributes>(staged => staged.SetUserString(entry.Key, entry.Value))));

    public static IO<Seq<Guid>> Place(
        RhinoDoc doc, Guid definition, Seq<Transform> xforms, HashMap<string, string> fields = default, Option<ObjectAttributes> attributes = default,
        Option<HistoryRecord> history = default, bool reference = false)
        => (from local in Definitions.Local(doc, definition)
            from valid in IO.lift(Calls.Each(xforms, static (xform, index) => Fault.Unless(xform.IsValid, RhinoReason.Invalid, xform, index)))
            from steps in IO.lift(Filled(fields))
            from staged in use(() => attributes.Match(Some: static held => held.Duplicate(), None: doc.CreateDefaultAttributes))
            from filled in EditStage.InPlace<ObjectAttributes>().Apply(staged, steps)
            from placed in Commits.Write(doc, IO.lift(() => Calls.Each(xforms, (xform, index) =>
                Conversions.Required(Conversions.Present(doc.Objects.AddInstanceObject(local.Index, xform, filled, history.ValueUnsafe(), reference)), index, definition))))
            select placed).Bracket().OnMainThread;

    public static IO<Seq<Guid>> ReplaceDefinition(RhinoDoc doc, ObjectTarget instances, Guid definition)
        => Commits.Write(doc,
            (from local in Definitions.Local(doc, definition)
             from found in instances.In(doc)
             from typed in IO.lift(Calls.Each<RhinoObject, InstanceObject>(
                 found,
                 static (item, index) => item is InstanceObject instance ? instance : Fault.Of(RhinoReason.Mismatched, item.Id, index)))
             from replaced in IO.lift(Calls.Each(typed, (instance, index) =>
                 Fault.Unless(doc.Objects.ReplaceInstanceObject(instance.Id, local.Index), RhinoReason.Declined, instance.Id, index).Map(_ => instance.Id)))
             select replaced).Bracket());

    // --- [EDITING]

    [Description("Gives each local instance its own definitions down to the pieces named. They no longer follow edits to a shared definition. Returns the pieces as they stand after the last edit")]
    public static IO<Seq<PlacedObject>> Separate(RhinoDoc doc, Seq<PlacedObject> pieces)
        => (from places in IO.lift(() => pieces.Filter(static piece => piece.IsLocal).Map(static piece => (Owner: piece.Owner.Id, piece.Part)).Distinct().Strict())
            from separated in Commits.Write(doc, places.IterM(place => Current(doc, place.Owner, place.Part)
                .Bind(piece => piece.IsShared ? Edit(doc, [piece], static _ => []) : unitIO)))
            from current in places.MapM(place => Current(doc, place.Owner, place.Part))
            select current).OnMainThread;

    public static IO<Unit> Edit(
        RhinoDoc doc, Seq<PlacedObject> pieces, Func<RhinoObject, Seq<Step<ObjectAttributes>>> attributes, Option<Func<RhinoObject, Seq<Step<GeometryBase>>>> geometry = default) {
        (Seq<PlacedObject> standing, Seq<PlacedObject> parts) = pieces.Partition(static piece => piece.Within.IsEmpty);
        ObjectTarget objects = new ObjectTarget.Ids(standing.Map(static piece => piece.Object.Id).Distinct().Strict());
        Editing edit = new(attributes, geometry, AtomHashMap<Variation, Guid>());
        return Commits.Write(doc,
            from shaped in geometry.Traverse(steps => ObjectEdits.Edit(doc, objects, steps)).As()
            from styled in ObjectEdits.Attributes(doc, objects, attributes)
            from varied in toSeq(parts.GroupBy(static piece => piece.Owner.Id)
                    .Select(static owned => (Owner: owned.Key, Variation: Variation.Of(toSeq(owned).Map(static piece => (piece.Within, piece.Object.Id)).Strict())))
                    .GroupBy(static row => row.Variation, static row => row.Owner))
                .IterM(alike => Varied(doc, alike.Key, alike.Count(), edit).Bracket().Bind(definition =>
                    unless(definition == alike.Key.Definition, ReplaceDefinition(doc, new ObjectTarget.Ids(toSeq(alike).Strict()), definition).Map(unit)).As()))
            select varied);
    }

    private sealed record Editing(
        Func<RhinoObject, Seq<Step<ObjectAttributes>>> Attributes, Option<Func<RhinoObject, Seq<Step<GeometryBase>>>> Geometry, AtomHashMap<Variation, Guid> Made);

    private sealed record Variation(Guid Definition, HashMap<Guid, (bool Edited, Option<Variation> Inside)> Members) {
        internal static Variation Of(Seq<(Seq<InstanceObject> Within, Guid Object)> pieces)
            => new(pieces[0].Within[0].InstanceDefinition.Id, toHashMap(pieces.GroupBy(static row => row.Within.Tail.Head.Map(static nested => nested.Id).IfNone(row.Object)).Select(static group => {
                (Seq<(Seq<InstanceObject> Within, Guid Object)> inside, Seq<(Seq<InstanceObject> Within, Guid Object)> own) = toSeq(group).Partition(static row => row.Within.Count > 1);
                return (group.Key, (Edited: !own.IsEmpty, Inside: Conversions.Present(!inside.IsEmpty, inside).Map(static rows => Of(rows.Map(static row => (row.Within.Tail, row.Object)).Strict()))));
            })));
    }

    private static IO<Guid> Varied(RhinoDoc doc, Variation variation, int uses, Editing edit)
        => edit.Made.Find(variation).Match(Some: IO.pure, None: () =>
            from source in Definitions.Local(doc, variation.Definition)
            from sole in IO.lift(() => source.UseCount() == uses)
            from members in IO.lift(() => Conversions.Rows(source.GetObjects()).Map(member => (Object: member, Change: variation.Members.Find(member.Id))).Strict())
            from shapes in members.MapM(row => (row.Object, row.Change.Bind(static change => change.Inside)) switch {
                (InstanceObject nested, { IsSome: true } inside) => inside.Traverse(within => Varied(doc, within, sole ? members.Count(other => other.Change.Bind(static change => change.Inside) == inside) : 0, edit))
                    .As().Bind(made => use(() => new InstanceReferenceGeometry(made.IfNone(nested.InstanceDefinition.Id), nested.InstanceXform))).Map<GeometryBase>(static reference => reference),
                ( { Geometry: var shape } member, _) when row.Change.Exists(static change => change.Edited) => Scopes.Retained(shape, EditStage.Geometry<GeometryBase>()
                    .Apply(shape, edit.Geometry.Map(steps => steps(member)).IfNone([]))),
                ( { Geometry: var shape }, _) => IO.pure(shape),
            })
            from styles in members.MapM(row => row.Change.Exists(static change => change.Edited)
                ? use(Calls.Of(row.Object.Attributes.Duplicate)).Bind(held => EditStage.InPlace<ObjectAttributes>().Apply(held, edit.Attributes(row.Object)))
                : IO.pure(row.Object.Attributes))
            from named in Definitions.Named(source, styles)
            let pairs = shapes.Zip(named).Map(static row => new GeometryPair(row.First, Some(row.Second))).Strict()
            from made in sole
                ? Definitions.ModifyGeometry(doc, variation.Definition, pairs).Map(_ => variation.Definition)
                : Definitions.GetUnusedName(doc, Some(source.Name)).Bind(name => Definitions.Add(doc, DefinitionMetadata.Of(source) with { Name = name }, Point3d.Origin, pairs))
            from kept in IO.lift(() => edit.Made.AddOrUpdate(variation, made))
            select made);

    // --- [EXPLODING]

    [Description("A piece the filter refuses is left out with all it holds. PlacedObject.Shows as the filter leaves out what is hidden, in the model or in one viewport")]
    public static IO<Seq<Guid>> Explode(
        RhinoDoc doc, ObjectTarget instances, bool nested = false, Func<PlacedObject, bool>? filter = null, bool deleteInstances = true,
        Func<PlacedObject, Fin<Seq<Step<ObjectAttributes>>>>? attributes = null)
        => (from found in instances.In(doc)
            from blocks in IO.lift(Calls.Each(found, static (item, index) => Fault.Unless(item is InstanceObject, RhinoReason.Mismatched, item.Id, index)))
            from pieces in Placed(found, at => (at.Within.IsEmpty, nested, filter?.Invoke(at) ?? true) switch {
                (true, _, _) or (_, true, true) => BlockEntry.Open,
                (_, false, true) => BlockEntry.Keep,
                (_, _, false) => BlockEntry.None,
            })
            from baked in Commits.Write(doc,
                from added in pieces.Map(static (piece, index) => (Piece: piece, Index: index)).Strict().MapM(row => Baked(doc, row.Piece, row.Index, attributes ?? (static _ => Seq<Step<ObjectAttributes>>())).Bracket())
                from removed in when(deleteInstances, ObjectEdits.Remove(doc, new ObjectTarget.Ids(found.Map(static item => item.Id).Strict()), Prune.Delete).Map(unit)).As()
                select added)
            select baked).OnMainThread;

    private static IO<Guid> Baked(RhinoDoc doc, PlacedObject piece, int index, Func<PlacedObject, Fin<Seq<Step<ObjectAttributes>>>> edits)
        => IO.lift(() => edits(piece)).Bind(steps => piece.Attributes(doc).Bind(held => EditStage.InPlace<ObjectAttributes>().Apply(held, steps))).Bind(attributes => piece.Object switch {
            InstanceObject { InstanceDefinition: { } definition } instance => IO.lift(() => Conversions.Required(
                Conversions.Present(doc.Objects.AddInstanceObject(definition.Index, piece.Placement * instance.InstanceXform, attributes)), index, piece.Owner.Id)),
            var item => from shape in IO.lift(() => Conversions.Required(item.Geometry, index, item.Id))
                        from moved in Scopes.Retained(shape, EditStage.Geometry<GeometryBase>().Apply(shape, [Step.Transformed<GeometryBase>(piece.Placement)]))
                        from added in ObjectEdits.Add(doc, [new GeometryPair(moved, Some(attributes))])
                        from id in IO.lift(() => Conversions.Required(added.Head, index, item.Id))
                        select id,
        });
}

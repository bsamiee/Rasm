using System.Text;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Documents.Blocks;

// --- [MODELS] --------------------------------------------------------------------------

public closed record PieceVisibility {
    public sealed record Shown : PieceVisibility;

    public sealed record InViewport(Guid Viewport) : PieceVisibility;
}

public sealed record BlockAttributeField(string Key, string Prompt, string DefaultValue);

public closed record ExplodedPiece(Guid Instance, ObjectAttributes Attributes) {
    public sealed record Geometry(Guid Instance, GeometryBase Shape, ObjectAttributes Attributes, Transform Xform) : ExplodedPiece(Instance, Attributes);

    public sealed record Nested(Guid Instance, InstanceDefinition Definition, ObjectAttributes Attributes, Transform WorldXform) : ExplodedPiece(Instance, Attributes);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Instances {

    // --- [FACTS]

    extension(InstanceObject instance) {
        public IO<Seq<(BlockAttributeField Field, string Value)>> AttributeFields(RhinoDoc doc)
            => IO.lift(() => Conversions.Required(instance.InstanceDefinition).Map(definition => {
                ObjectAttributes attributes = instance.Attributes;
                return ExtractFields(doc, definition, HashSet<Guid>())
                    .Map(field => (Field: field, Value: Conversions.Present(attributes.GetUserString(field.Key)).IfNone(field.DefaultValue))).Strict();
            })).OnMainThread;

        public IO<Option<RhinoObject>> SubObject(ComponentIndex component)
            => IO.lift(() => Optional(instance.SubObjectFromComponentIndex(component))).OnMainThread;

        public IO<Option<int>> NestingLevel(RhinoDoc doc, Guid definition)
            => Definitions.Local(doc, definition).Map(local => instance.UsesDefinition(local.Index, out int level) ? Some(level) : None).Bracket().OnMainThread;
    }

    public static IO<Seq<BlockAttributeField>> AttributeFields(RhinoDoc doc, Guid definition)
        => Definitions.Local(doc, definition).Map(local => ExtractFields(doc, local, HashSet<Guid>())).Bracket().OnMainThread;

    // --- [ATTRIBUTES]

    public static Fin<Seq<Step<ObjectAttributes>>> Filled(HashMap<string, string> values)
        => Calls.Each(toSeq<(string Key, string Value)>(values), static (entry, index) =>
            Fault.Unless(!string.IsNullOrWhiteSpace(entry.Key), RhinoReason.Unqualified, entry.Key, index)
                .Map(_ => Step.Of<ObjectAttributes>(staged => staged.SetUserString(entry.Key, entry.Value))));

    // --- [WRITES]

    public static IO<Seq<Guid>> Place(
        RhinoDoc doc, Guid definition, Seq<Transform> xforms, HashMap<string, string> fields = default, Option<ObjectAttributes> attributes = default,
        Option<HistoryRecord> history = default, Option<RowOrigin> origin = default)
        => (from local in Definitions.Local(doc, definition)
            from valid in IO.lift(Calls.Each(xforms, static (xform, index) => Fault.Unless(xform.IsValid, RhinoReason.Invalid, xform, index)))
            from steps in IO.lift(Filled(fields))
            from staged in use(() => attributes.Match(Some: static held => held.Duplicate(), None: doc.CreateDefaultAttributes))
            from filled in EditStage.InPlace<ObjectAttributes>().Apply(staged, steps)
            let reference = origin == Some(RowOrigin.Reference)
            from placed in Commits.Commit(doc, nameof(Place), IO.lift(() => Calls.Each(xforms, (xform, index) =>
                Conversions.Required(Conversions.Present(doc.Objects.AddInstanceObject(local.Index, xform, filled, history.ValueUnsafe(), reference)), index, definition))),
                new Redraw.Silent())
            select placed.Value).Bracket().OnMainThread;

    public static IO<Seq<Guid>> ReplaceDefinition(RhinoDoc doc, ObjectTarget instances, Guid definition)
        => Commits.Commit(doc, nameof(ReplaceDefinition),
            (from local in Definitions.Local(doc, definition)
             from found in instances.In(doc)
             from typed in IO.lift(Calls.Each<RhinoObject, InstanceObject>(
                 found,
                 static (item, index) => item is InstanceObject instance ? instance : Fault.Of(RhinoReason.Mismatched, item.Id, index)))
             from replaced in IO.lift(Calls.Each(typed, (instance, index) =>
                 Fault.Unless(doc.Objects.ReplaceInstanceObject(instance.Id, local.Index), RhinoReason.Declined, instance.Id, index).Map(_ => instance.Id)))
             select replaced).Bracket(),
            new Redraw.Silent()).Map(static committed => committed.Value).OnMainThread;

    // --- [EXPLODING]

    public static IO<T> Explode<T>(
        RhinoDoc doc, ObjectTarget instances, Func<Seq<ExplodedPiece>, IO<T>> body, bool nested = false, Option<PieceVisibility> visibility = default)
        => Pieces(doc, instances, nested, visibility).Bind(result => body(result.Pieces)).Bracket().OnMainThread;

    public static IO<Seq<Guid>> Explode(
        RhinoDoc doc, ObjectTarget instances, bool nested = false, Option<PieceVisibility> visibility = default, bool deleteInstances = true)
        => (from result in Pieces(doc, instances, nested, visibility)
            from committed in Commits.Commit(doc, nameof(Explode), Replaced(doc, result.Instances, result.Pieces, deleteInstances), new Redraw.Silent())
            select committed.Value).Bracket().OnMainThread;

    private static IO<Seq<Guid>> Replaced(RhinoDoc doc, Seq<Guid> instances, Seq<ExplodedPiece> pieces, bool deleteInstances) {
        Seq<(int Index, ExplodedPiece Piece)> indexed = pieces.Map(static (piece, index) => (Index: index, Piece: piece)).Strict();
        Seq<(int Index, ExplodedPiece.Geometry Piece)> geometries = indexed.Choose(static row => row.Piece is ExplodedPiece.Geometry geometry ? Some((row.Index, geometry)) : None).Strict();
        Seq<(int Index, ExplodedPiece.Nested Piece)> nestedRows = indexed.Choose(static row => row.Piece is ExplodedPiece.Nested nested ? Some((row.Index, nested)) : None).Strict();
        return (from transformed in Scopes.Acquired(Scopes.Transfer(geometries.Map(static row =>
                    EditStage.Geometry<GeometryBase>().Apply(row.Piece.Shape, [Step.Transformed<GeometryBase>(row.Piece.Xform)]))))
                from geometryIds in transformed.IsEmpty
                    ? IO.pure(Seq<Guid>())
                    : ObjectEdits.Add(doc, transformed.Zip(geometries).Map(static pair => new GeometryPair(pair.First, Some(pair.Second.Piece.Attributes))).Strict())
                from nestedIds in IO.lift(() => Calls.Each(nestedRows, (row, _) =>
                    Conversions.Required(Conversions.Present(doc.Objects.AddInstanceObject(row.Piece.Definition.Index, row.Piece.WorldXform, row.Piece.Attributes)),
                        row.Index, row.Piece.Instance)))
                let byPosition = toHashMap(geometries.Zip(geometryIds).Map(static pair => (pair.First.Index, pair.Second))
                    + nestedRows.Zip(nestedIds).Map(static pair => (pair.First.Index, pair.Second)))
                let ordered = toSeq(Range(0, pieces.Count)).Map(index => byPosition[index]).Strict()
                from removed in when(deleteInstances, ObjectEdits.Remove(doc, new ObjectTarget.Ids(instances), Prune.Delete).Map(unit)).As()
                select ordered).Bracket();
    }

    private static IO<(Seq<Guid> Instances, Seq<ExplodedPiece> Pieces)> Pieces(RhinoDoc doc, ObjectTarget instances, bool nested, Option<PieceVisibility> visibility)
        => from viewport in IO.lift(() => visibility.Traverse(held => held switch {
            PieceVisibility.Shown => Guid.Empty,
            PieceVisibility.InViewport { Viewport: var id } => Optional(RhinoViewport.FromId(id))
                .Filter(view => view.ParentView?.Document?.RuntimeSerialNumber == doc.RuntimeSerialNumber)
                .Map(static view => view.Id).ToFin(Fault.Of(RhinoReason.Missing, id)),
        }).As())
           from found in instances.In(doc)
           from typed in IO.lift(Calls.Each<RhinoObject, InstanceObject>(found, static (item, index) => item is InstanceObject instance ? instance : Fault.Of(RhinoReason.Mismatched, item.Id, index)))
           from rows in typed.MapM(instance => Exploded(instance, viewport, nested))
           select (typed.Map(static instance => instance.Id).Strict(), rows.Flatten().Strict());

    private static IO<Seq<ExplodedPiece>> Exploded(InstanceObject instance, Option<Guid> viewport, bool nested)
        => from parts in Scopes.Acquired(IO.lift(() => {
            instance.Explode(viewport.IsSome, Conversions.Unset(viewport), nested, out RhinoObject?[] objects, out ObjectAttributes[] attributes, out Transform[] transforms);
            return (Objects: objects, Attributes: attributes, Transforms: transforms);
        }), static parts => IO.lift(() => Calls.Disposed(Conversions.Rows(parts.Attributes))))
           from aligned in IO.lift(Fault.Unless(parts.Objects.Length == parts.Attributes.Length && parts.Objects.Length == parts.Transforms.Length,
               RhinoReason.Mismatched, (instance.Id, Pieces: parts.Objects.Length, Attributes: parts.Attributes.Length, Transforms: parts.Transforms.Length)))
           from pieces in IO.lift(Calls.Each(toSeq(parts.Objects), (piece, index) => Piece(instance.Id, piece, parts.Attributes[index], parts.Transforms[index], index)))
           select pieces;

    private static Fin<ExplodedPiece> Piece(Guid instance, RhinoObject? piece, ObjectAttributes? attributes, Transform xform, int index)
        => from held in Conversions.Required(piece, index)
           from validAttributes in Conversions.Required(attributes, index)
           from valid in Fault.Unless(validAttributes.IsValidWithLog(out string log), RhinoReason.Invalid, log, index)
           from built in held switch {
               InstanceObject nested => Conversions.Required(nested.InstanceDefinition, index)
                   .Map<ExplodedPiece>(definition => new ExplodedPiece.Nested(instance, definition, validAttributes, xform * nested.InstanceXform)),
               _ => Conversions.Required(held.Geometry, index)
                   .Map<ExplodedPiece>(geometry => new ExplodedPiece.Geometry(instance, geometry, validAttributes, xform)),
           }
           select built;

    // --- [FIELD_PARSING]

    private static Seq<BlockAttributeField> ExtractFields(RhinoDoc doc, InstanceDefinition definition, HashSet<Guid> visited) {
        if (visited.Contains(definition.Id))
            return [];

        HashSet<Guid> nextVisited = visited.Add(definition.Id);
        Seq<BlockAttributeField> direct = Conversions.Rows(definition.GetObjects())
            .Bind(member => member.Geometry switch {
                AnnotationBase annotation => ParseBlockFields(annotation.PlainTextWithFields),
                InstanceReferenceGeometry reference => Optional(doc.InstanceDefinitions.Find(reference.ParentIdefId, ignoreDeletedInstanceDefinitions: true))
                    .Match(
                        Some: child => {
                            using InstanceDefinition held = child;
                            return ExtractFields(doc, held, nextVisited);
                        },
                        None: static () => Seq<BlockAttributeField>()),
                _ => [],
            }).Strict();
        return toSeq(direct.DistinctBy(static field => field.Key, StringComparer.OrdinalIgnoreCase)).Strict();
    }

    private static Seq<BlockAttributeField> ParseBlockFields(string? text) {
        if (string.IsNullOrEmpty(text))
            return [];

        return Scan(text, 0, []).Strict();

        static Seq<BlockAttributeField> Scan(string source, int offset, Seq<BlockAttributeField> found) {
            int start = source.IndexOf("%<", offset, StringComparison.Ordinal);
            if (start < 0)
                return found;

            int end = source.IndexOf(">%", start + 2, StringComparison.Ordinal);
            if (end < 0)
                return found;

            ReadOnlySpan<char> body = source.AsSpan(start + 2, end - start - 2).Trim();
            Option<BlockAttributeField> parsed = ParseCall(body);
            return Scan(source, end + 2, parsed.Match(Some: found.Add, None: () => found));
        }

        static Option<BlockAttributeField> ParseCall(ReadOnlySpan<char> expression) {
            const string Prefix = nameof(Rhino.Runtime.TextFields.BlockAttributeText);
            if (!expression.StartsWith(Prefix, StringComparison.OrdinalIgnoreCase))
                return None;

            ReadOnlySpan<char> rest = expression[Prefix.Length..].Trim();
            if (rest.Length < 2 || rest[0] is not '(' || rest[^1] is not ')')
                return None;

            Seq<string> arguments = ParseArguments(rest[1..^1]);
            return arguments.IsEmpty || string.IsNullOrWhiteSpace(arguments[0])
                ? None
                : Some(new BlockAttributeField(arguments[0], arguments.Count > 1 ? arguments[1] : "", arguments.Count > 2 ? arguments[2] : ""));
        }

        static Seq<string> ParseArguments(ReadOnlySpan<char> inner) {
            Seq<string> results = [];
            int index = 0;
            while (index < inner.Length) {
                while (index < inner.Length && char.IsWhiteSpace(inner[index])) index++;
                if (index >= inner.Length)
                    break;

                (string value, int next) = ParseOne(inner, index);
                results = results.Add(value);
                index = next;
                while (index < inner.Length && char.IsWhiteSpace(inner[index])) index++;
                if (index < inner.Length && inner[index] is ',') index++;
            }

            return results;
        }

        static (string Value, int Next) ParseOne(ReadOnlySpan<char> span, int start) {
            int pos = start;
            if (pos + 1 < span.Length && span[pos] is 'u' or 'U' or 'r' or 'R' && span[pos + 1] is '"' or '\'') pos++;
            if (pos < span.Length && span[pos] is '"' or '\'') {
                char quote = span[pos++];
                StringBuilder decoded = new();
                while (pos < span.Length && span[pos] != quote) {
                    if (span[pos] is '\\' && pos + 1 < span.Length) {
                        pos++;
                        _ = decoded.Append(span[pos] switch {
                            'n' => '\n',
                            'r' => '\r',
                            't' => '\t',
                            '\\' => '\\',
                            '"' => '"',
                            '\'' => '\'',
                            var other => other,
                        });
                        pos++;
                    } else
                        _ = decoded.Append(span[pos++]);
                }

                if (pos < span.Length && span[pos] == quote) pos++;
                return (decoded.ToString(), pos);
            }

            int comma = span[pos..].IndexOf(',');
            int end = comma < 0 ? span.Length : pos + comma;
            ReadOnlySpan<char> token = span[pos..end].Trim();
            return (token.Equals("None", StringComparison.OrdinalIgnoreCase) ? "" : token.ToString(), end);
        }
    }
}

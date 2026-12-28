using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Placement;
using Rasm.Traversals;
using Rhino;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record UnfoldedPlacement() : MaterialPlacement(TextureMappingType.MeshMappingPrimitive) {
    public Unfolding Folds { get; init; } = new();

    public override bool JoinsShapes => true;

    public override IO<Seq<TexturePlacement>> Laid(RhinoDoc doc, Option<UnitsNet.Length> repeat, int channel, Seq<(GeometryBase Shape, Transform Motion)> shapes)
        => (from units in DocumentUnits.Read(doc)
            let tolerance = units.Tolerances.Absolute
            from locals in IO.lift(() => Locals(shapes))
            from faces in shapes.MapM(row => Surfaces(row.Shape, surface => (IsRound: surface.TryGetSphere(out Sphere _, tolerance), IsFlat: surface.IsPlanar(tolerance))))
            let rows = shapes.Zip(faces, static (row, read) => (Row: row, IsDome: read.Exists(static face => face.IsRound) && read.ForAll(static face => face.IsRound || face.IsFlat)))
                .Map(static (row, index) => (row.Row, row.IsDome, Index: index)).Strict()
            let domes = rows.Filter(static row => row.IsDome).Strict()
            let walls = rows.Filter(static row => !row.IsDome).Strict()
            from round in new MappedPlacement(TextureMappingType.SphereMapping) { Frame = Frame, Up = Up, Width = Width, Height = Height }
                .Laid(doc, repeat, channel, domes.Map(static row => row.Row).Strict())
            from run in walls.IsEmpty ? IO.pure(Seq<TextureMapping>()) : Unrolled(doc, units, Size(repeat, units.Length), walls.Map(static row => row.Row).Strict())
            select toSeq((domes.Zip(round, static (row, placed) => (row.Index, Placed: placed))
                    + walls.Zip(run, (row, mapping) => (row.Index, Placed: new TexturePlacement(channel, mapping) { Local = locals[row.Index] })))
                .OrderBy(static row => row.Index).Select(static row => row.Placed)).Strict()).OnMainThread;

    private IO<Seq<TextureMapping>> Unrolled(RhinoDoc doc, DocumentUnits units, Vector2d size, Seq<(GeometryBase Shape, Transform Motion)> shapes)
        => from parts in shapes.MapM(row => Standing(row).Bind(shape => Tessellated(doc, shape)))
           from sheet in Unfolded(units.Tolerances, parts.Flatten().Strict())
           let corners = Corners(sheet)
           let nearest = Optional(sheet.Source.ClosestMeshPoint(Frame.Origin, 0d)).Map(found => sheet.Frames[found.FaceIndex])
               .Filter(face => double.Abs(face.ZAxis * Frame.XAxis) < double.Sqrt(0.5d)).IfNone(Level)
           let counts = parts.Map(static made => made.Sum(static part => part.Faces.Count)).Strict()
           from mappings in counts.Zip(counts.Scan(0, static (start, count) => start + count)).Strict()
               .MapM(run => MeshMapping(Level, Repeated(size, Turn(nearest, Frame.XAxis)), size.X, corners.Skip(run.Second).Take(run.First).Strict()))
           select mappings;

    private IO<UnfoldedMesh> Unfolded(Tolerances tolerances, Seq<Mesh> parts)
        => from joined in use(static () => new Mesh())
           from appended in IO.lift(() => joined.Append(parts))
           from sheet in Scopes.Acquired((Folds with { Up = Up, Origin = Some(Frame.Origin), Unit = 1d }).Run(tolerances, joined))
           select sheet;

    private static Seq<Seq<(Point3d At, Point2d Lengths)>> Corners(UnfoldedMesh sheet) {
        (Point3d[] points, Point3d[] places) = (sheet.Source.Vertices.ToPoint3dArray(), sheet.Flat.Vertices.ToPoint3dArray());
        return toSeq(sheet.Source.Faces.Zip(sheet.Flat.Faces, (face, flat) => toSeq(Enumerable.Range(0, face.IsTriangle ? 3 : 4))
            .Map(corner => (points[face[corner]], new Point2d(places[flat[corner]]))).Strict())).Strict();
    }

    // --- [RENEWAL]

    public static IO<Unit> Follow(RhinoDoc doc, string label)
        => DocumentEvents.ObjectReplaced.In(doc)
            .Choose(change => Conversions.Present(doc is { UndoActive: false, RedoActive: false }, change.Added.Id)).PerTurn()
            .Within(ids => Renew(doc, label, ids.Filter(id => doc.Objects.FindId(id) is not null).Strict()).Map(unit));

    public static IO<int> Renew(RhinoDoc doc, string label, Seq<Guid> objects)
        => (from units in DocumentUnits.Read(doc)
            from rows in objects.Distinct().Strict().MapM(id => Renewed(doc, units, id))
            let laid = rows.Flatten().Strict()
            from saved in unless(laid.IsEmpty, Commits.Commit(doc, label, laid.IterM(row => Calls.Of(() => doc.Objects.FindId(row.Owner)).Bind(row.Placed.Assign))).Map(static _ => unit)).As()
            select laid.Count).Bracket().OnMainThread;

    private static IO<Seq<(Guid Owner, TexturePlacement Placed)>> Renewed(RhinoDoc doc, DocumentUnits units, Guid owner)
        => from found in Calls.Of(() => doc.Objects.FindId(owner))
           from held in TexturePlacement.Read(found)
           from rows in held.Filter(static row => row.Mapping.MappingType is TextureMappingType.MeshMappingPrimitive).Strict()
               .MapM(earlier => Renewed(doc, units, found.Geometry, earlier))
           select rows.Somes().Map(placed => (owner, placed)).Strict();

    private static IO<Option<TexturePlacement>> Renewed(RhinoDoc doc, DocumentUnits units, GeometryBase shape, TexturePlacement earlier) {
        Transform repeated = earlier.Mapping.UvwTransform;
        double width = 1d / double.Hypot(repeated.M00, repeated.M01);
        double slack = 2d * units.Tolerances.Absolute + width / (1 << 16);
        return Datum(earlier, slack).Bind(datum => datum.Match(Some: Relaid, None: static () => IO.pure(Option<TexturePlacement>.None)));

        IO<Option<TexturePlacement>> Relaid(UnfoldedPlacement placement)
            => from parts in Tessellated(doc, shape)
               from sheet in placement.Unfolded(units.Tolerances, parts)
               let corners = Corners(sheet)
               from kept in Kept(earlier, corners, slack)
               from mapping in kept.ForAll(static start => start.IsSome)
                   ? IO.pure(Option<TextureMapping>.None)
                   : MeshMapping(placement.Frame, repeated, width, corners.Zip(Starts(sheet, kept), static (face, start) =>
                       face.Map(corner => (corner.At, new Point2d(start * new Point3d(corner.Lengths.X, corner.Lengths.Y, 0d)))).Strict()).Strict()).Map(static made => Some(made))
               select mapping.Map(made => new TexturePlacement(earlier.Channel, made));
    }

    private static IO<Option<UnfoldedPlacement>> Datum(TexturePlacement earlier, double slack)
        => Scopes.Acquired(Calls.Maybe(() => earlier.Mapping.TryGetMappingMesh(out Mesh? held) ? held : null)).Map(sheet => sheet.Filter(mesh => HoldsLengths(mesh, slack)).Bind(_ => {
            Transform moved = earlier.Local.IfNone(Transform.Identity);
            Plane level = Plane.WorldXY;
            return Conversions.Present(earlier.Mapping.PrimitiveTransform.TryGetInverse(out Transform placed) && level.Transform(moved * placed),
                new UnfoldedPlacement { Frame = level, Up = moved * Vector3d.ZAxis });
        }));

    private static bool HoldsLengths(Mesh sheet, double slack) {
        Point3d[] points = sheet.Vertices.ToPoint3dArray();
        MeshFace largest = sheet.Faces.MaxBy(face => Vector3d.CrossProduct(points[face.C] - points[face.A], points[face.D] - points[face.B]).Length);
        return Seq((From: largest.A, To: largest.B), (From: largest.B, To: largest.C), (From: largest.C, To: largest.A)).ForAll(side =>
            double.Abs(points[side.From].DistanceTo(points[side.To]) - new Point2d(sheet.TextureCoordinates[side.From]).DistanceTo(new Point2d(sheet.TextureCoordinates[side.To]))) <= slack);
    }

    private static IO<Seq<Option<Transform>>> Kept(TexturePlacement earlier, Seq<Seq<(Point3d At, Point2d Lengths)>> faces, double slack) {
        return from lengths in IO.lift(Fin<Transform> () => earlier.Mapping.UvwTransform.TryGetInverse(out Transform inverse) switch {
            true => inverse,
            false => Fault.Of(RhinoReason.Invalid, earlier.Mapping.UvwTransform),
        })
               let inner = faces.Map(static face => Seq((Along: 0.1d, Up: 0.1d), (Along: 0.8d, Up: 0.1d), (Along: 0.1d, Up: 0.8d)).Map(share => (
                   At: face[0].At + share.Along * (face[1].At - face[0].At) + share.Up * (face[2].At - face[0].At),
                   Lengths: face[0].Lengths + share.Along * (face[1].Lengths - face[0].Lengths) + share.Up * (face[2].Lengths - face[0].Lengths))).Strict()).Strict()
               from found in earlier.Evaluate(inner.Flatten().Map(static corner => (corner.At, Vector3d.Zero)).Strict())
               let rows = inner.Zip(toSeq(found.Chunk(3)), (corners, read) => corners.Zip(toSeq(read), (corner, at) =>
                   (Sheet: new Point3d(corner.Lengths.X, corner.Lengths.Y, 0d), Held: lengths * at.Texture)).Strict()).Strict()
               let starts = toSeq(rows.OrderByDescending(static row => Vector3d.CrossProduct(row[1].Sheet - row[0].Sheet, row[2].Sheet - row[0].Sheet).Length))
                   .Fold(Seq<Transform>(), (held, row) => held.Exists(start => Fits(start, row)) || !Fits(Matched(row), row) ? held : held.Add(Matched(row)))
               select rows.Map(row => starts.Find(start => Fits(start, row))).Strict();

        bool Fits(Transform start, Seq<(Point3d Sheet, Point3d Held)> row) => row.ForAll(at => (start * at.Sheet).DistanceTo(at.Held) <= slack);

        static Transform Matched(Seq<(Point3d Sheet, Point3d Held)> row) {
            (Vector3d sheet, Vector3d held) = (row[1].Sheet - row[0].Sheet, row[1].Held - row[0].Held);
            return Transform.Translation(row[0].Held - Point3d.Origin)
                * Transform.Rotation(double.Atan2(held.Y, held.X) - double.Atan2(sheet.Y, sheet.X), Vector3d.ZAxis, Point3d.Origin)
                * Transform.Translation(Point3d.Origin - row[0].Sheet);
        }
    }

    private static Seq<Transform> Starts(UnfoldedMesh sheet, Seq<Option<Transform>> kept) {
        Point3d[] centers = [.. Enumerable.Range(0, sheet.Source.Faces.Count).Select(sheet.Source.Faces.GetFaceCenter)];
        ILookup<int, (int Face, Transform Start)> held = kept.Map(static (start, face) => start.Map(at => (Face: face, Start: at))).Somes().ToLookup(row => sheet.Pieces[row.Face]);
        return kept.Map((start, face) => start.IfNone(() =>
            toSeq(held[sheet.Pieces[face]].OrderBy(row => centers[row.Face].DistanceToSquared(centers[face])).Take(1)).Head.Map(static row => row.Start).IfNone(Transform.Identity))).Strict();
    }
}

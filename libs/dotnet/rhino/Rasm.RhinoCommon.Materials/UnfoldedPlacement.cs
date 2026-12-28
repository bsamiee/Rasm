using System.ComponentModel;
using Rasm.Editing;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Events;
using Rasm.RhinoCommon.Modeling.Placement;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.RhinoCommon.Units;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.Render;

namespace Rasm.RhinoCommon.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record UnfoldedPlacement() : MaterialPlacement(TextureMappingType.MeshMappingPrimitive) {
    private sealed record WallFace(Seq<(Point3d At, Point2d Lengths)> Corners, Seq<Vector3d> Offsets) {
        private Vector3d Normal => Vector3d.CrossProduct(Corners[1].At - Corners[0].At, Corners[2].At - Corners[0].At);

        public double Area => Normal.Length;

        public Point3d Center => (Corners[0].At + Corners[1].At + Corners[2].At) / 3d;

        public bool Holds(double slack, double share = 0d) {
            (Vector2d along, Vector2d up) = (Corners[1].Lengths - Corners[0].Lengths, Corners[2].Lengths - Corners[0].Lengths);
            return along.X * up.Y - along.Y * up.X >= -slack * slack && Corners.Zip(Corners.Tail.Add(Corners[0]), static (start, end) => (Drawn: start.Lengths.DistanceTo(end.Lengths), True: start.At.DistanceTo(end.At)))
                .ForAll(side => double.Abs(side.True - side.Drawn) <= slack + share * side.True);
        }

        public bool Rests(double slack) => Offsets.ForAll(offset => offset.Length <= slack);

        public bool Stands(double slack) {
            Vector3d normal = Normal / Area;
            return Rests(slack) ? Holds(slack) : !Holds(slack) && Holds(slack, share: 1d / 32d)
                && Offsets.ForAll(offset => (offset - offset * normal * normal).Length <= slack + double.Abs(offset * normal) / 4d);
        }
    }

    private sealed record ChangedWall(UnfoldedPlacement Placement, Mesh Wall, Seq<WallFace> Faces, double Slack);

    public Unfolding Folds { get; init; } = new();

    public override bool JoinsShapes => true;

    public override IO<Seq<TexturePlacement>> Laid(RhinoDoc doc, Option<UnitsNet.Length> repeat, int channel, Seq<(GeometryBase Shape, Transform Motion)> shapes)
        => (from units in DocumentUnits.Read(doc)
            from meshing in Meshing(doc)
            from locals in IO.lift(() => Locals(shapes))
            from walls in shapes.MapM(row => Surfaces(row.Shape, surface => (IsRound: surface.TryGetSphere(out Sphere _, units.Tolerances.Absolute), IsFlat: surface.IsPlanar(units.Tolerances.Absolute)))
                .Bind(faces => faces.Exists(static face => face.IsRound) && faces.ForAll(static face => face.IsRound || face.IsFlat)
                    ? IO.pure(Option<Mesh>.None) : Tessellated(meshing, row.Shape, row.Motion).Map(static wall => Some(wall))))
            from sheet in walls.Somes().Strict() switch {
                [] => IO.pure(Option<UnfoldedMesh>.None),
                var standing => Unfolded(units.Tolerances, standing).Map(static unrolled => Some(unrolled)),
            }
            let size = Size(repeat, units.Length)
            let faces = sheet.Map(Unrolled).IfNone([])
            let turn = Turn(sheet.Bind(unrolled => Optional(unrolled.Source.ClosestMeshPoint(Frame.Origin, 0d)).Map(found => unrolled.Frames[found.FaceIndex]))
                .Filter(face => double.Abs(face.ZAxis * Frame.XAxis) < double.Sqrt(0.5d)).IfNone(Level), Frame.XAxis)
            let starts = walls.Scan(0, static (start, wall) => start + wall.Map(static mesh => mesh.Faces.Count).IfNone(0)).Strict()
            from laid in shapes.Map((row, index) => walls[index].Match(
                Some: wall => MeshMapping(Level, Repeated(size, turn), size.X, faces.Skip(starts[index]).Take(wall.Faces.Count).Strict())
                    .Map(mapping => new TexturePlacement(channel, mapping) { Local = locals[index] }),
                None: () => new MappedPlacement(TextureMappingType.SphereMapping) { Frame = Frame, Up = Up, Width = Width, Height = Height }
                    .Laid(doc, repeat, channel, [row]).Map(static dome => dome[0]))).MapM(identity)
            select laid).OnMainThread;

    private static IO<MeshingParameters> Meshing(RhinoDoc doc) => use(Calls.Of(() => MeshingParameters.DocumentCurrentSetting(doc)));

    private static IO<Mesh> Tessellated(MeshingParameters meshing, GeometryBase shape, Transform motion)
        => from parts in MeshRequest.Tessellate(shape, MeshType.Render, Some(meshing))
           from wall in use(static () => new Mesh())
           from joined in IO.lift(() => {
               wall.Append(parts);
               _ = wall.Faces.ConvertQuadsToTriangles();
           })
           from moved in PlacedMesh.Moved(wall, motion)
           select wall;

    private IO<UnfoldedMesh> Unfolded(Tolerances tolerances, Seq<Mesh> walls)
        => from joined in use(static () => new Mesh())
           from appended in IO.lift(() => joined.Append(walls))
           from sheet in Scopes.Acquired((Folds with { Up = Up, Origin = Some(Frame.Origin), Unit = 1d }).Run(tolerances, joined))
           select sheet;

    private static Seq<Seq<(Point3d At, Point2d Lengths)>> Unrolled(UnfoldedMesh sheet) {
        Seq<Point3d> corners = sheet.Flat.TriangleCorners;
        return Triangles(sheet.Source, (_, corner) => new Point2d(corners[corner]));
    }

    // --- [RENEWAL]

    [Description("Lays the faces an edit adds to a wall, as the last part of the undo step of that edit. A cut, a split and a union are heard alike. Walls that changed before it began are listed by Stale")]
    public static IO<Unit> Follow(RhinoDoc doc, string label)
        => from followed in Commits.Follow(doc, label, DocumentEvents.ObjectAdded.In(doc).Choose(static change => Optional(change.TheObject)
                   .Filter(static made => !made.IsInstanceDefinitionGeometry && made.HasTextureMapping()).Map(static made => made.Id)),
               ids => Renew(doc, label, ids.Filter(id => doc.Objects.FindId(id) is not null).Strict()).Map(unit))
           from changed in (DocumentEvents.ObjectMappingChanged.In(doc).Signal() + DocumentEvents.ObjectAdded.In(doc).Signal() + DocumentEvents.ObjectDeleted.In(doc).Signal()
               + DocumentEvents.UndoRedone.In(doc).Signal()).Within(_ => Held(doc).ValueIO.Bind(held => Checked(doc, held.Found)), Delivery.Latest)
           from opened in Scopes.Forked(unless(doc.IsHeadless, IO.lift(() => toSeq(doc.Objects.GetObjectList(new ObjectEnumeratorSettings { HiddenObjects = true, LockedObjects = true, ReferenceObjects = false }))
               .Filter(static found => found.HasTextureMapping()).Map(static found => found.Id).Strict()).OnMainThread.Bind(laid => Checked(doc, laid))).As())
           select unit;

    [Description("Walls whose faces changed since they were laid while nothing followed them, as by a cut in a Rhino without this library. Renew lays their new faces")]
    public static StateReading<Seq<Guid>> Stale(RhinoDoc doc) => new(Held(doc).ValueIO.Map(static held => held.Now), HostEvent.Of(Held(doc)).Signal().Feed);

    private static Ref<(Seq<Guid> Found, Seq<Guid> Now)> Held(RhinoDoc doc) => doc.RuntimeData.GetValue(typeof(UnfoldedPlacement), static _ => Ref((Found: Seq<Guid>(), Now: Seq<Guid>())));

    private static IO<Unit> Checked(RhinoDoc doc, Seq<Guid> laid) {
        return unless(laid.IsEmpty, from now in laid.FilterM(ChangedObject)
                                    from kept in Held(doc).Exchange(held => (Found: held.Found.IsEmpty ? now : held.Found, Now: now))
                                    select unit).As();

        IO<bool> ChangedObject(Guid id)
            => (from read in (from found in Calls.Maybe(() => doc.Objects.FindId(id))
                              from units in DocumentUnits.Read(doc)
                              from meshing in Meshing(doc)
                              from wall in found.Traverse(owner => from held in Laid(owner)
                                                                   from shape in Scopes.Acquired(Calls.Of(owner.Geometry.Duplicate))
                                                                   select (Shape: shape, Held: held)).As()
                              select (Units: units, Meshing: meshing, Wall: wall)).OnMainThread
                from changed in read.Wall.Traverse(wall => wall.Held.MapM(row => Changed(read.Units.Tolerances, read.Meshing, wall.Shape, row))).As()
                select changed.IfNone([]).Exists(static wall => wall.IsSome)).Bracket().OffMainThread;
    }

    private static IO<Seq<TexturePlacement>> Laid(RhinoObject owner)
        => TexturePlacement.Read(owner).Map(static held => held.Filter(static row => row.Mapping.MappingType is TextureMappingType.MeshMappingPrimitive).Strict());

    [Description("Lays the faces these objects have gained since they were laid, in one undo step, and answers how many mappings changed. Faces that stand keep their courses, and a new one goes on from its neighbor")]
    public static IO<int> Renew(RhinoDoc doc, string label, Seq<Guid> objects) {
        return (from units in DocumentUnits.Read(doc)
                from meshing in Meshing(doc)
                from rows in objects.Distinct().Strict().MapM(id => Placements(id, units.Tolerances, meshing))
                let laid = rows.Flatten().Strict()
                from saved in unless(laid.IsEmpty, Commits.Commit(doc, label, laid.IterM(row => Calls.Of(() => doc.Objects.FindId(row.Owner)).Bind(row.Placed.Assign)))).As()
                select laid.Count).Bracket().OnMainThread;

        IO<Seq<(Guid Owner, TexturePlacement Placed)>> Placements(Guid id, Tolerances tolerances, MeshingParameters meshing)
            => from found in Calls.Of(() => doc.Objects.FindId(id))
               from held in Laid(found)
               from renewed in held.ChooseM(row => Renewed(tolerances, meshing, found.Geometry, row))
               select renewed.Map(placed => (Owner: id, Placed: placed)).Strict();
    }

    private static double Repeat(Transform repeated) => 1d / double.Hypot(repeated.M00, repeated.M01);

    private static IO<Option<TexturePlacement>> Renewed(Tolerances tolerances, MeshingParameters meshing, GeometryBase shape, TexturePlacement earlier)
        => Changed(tolerances, meshing, shape, earlier).Bind(changed => changed.Traverse(found => found.Placement.Continued(tolerances, found.Wall, found.Faces, found.Slack)
            .Bind(laid => MeshMapping(found.Placement.Frame, earlier.Mapping.UvwTransform, Repeat(earlier.Mapping.UvwTransform), laid)).Map(mapping => new TexturePlacement(earlier.Channel, mapping))).As());

    private static IO<Option<ChangedWall>> Changed(Tolerances tolerances, MeshingParameters meshing, GeometryBase shape, TexturePlacement earlier) {
        double slack = 2d * tolerances.Absolute + Repeat(earlier.Mapping.UvwTransform) / (1 << 16);
        return earlier.Sheet.Bind(sheet => sheet.Filter(mesh => Textured(mesh).Map(static face => new WallFace(face, [])).MaxBy(static face => face.Area)?.Holds(slack) is true)
            .Match(Some: Followed, None: static () => IO.pure(Option<ChangedWall>.None)));

        IO<Option<ChangedWall>> Followed(Mesh sheet)
            => from moved in IO.lift(Fin<Transform> () => earlier.Mapping.PrimitiveTransform.TryGetInverse(out Transform placed)
                   ? earlier.Local.IfNone(Transform.Identity) * placed : Fault.Of(RhinoReason.Invalid, earlier.Mapping.PrimitiveTransform))
               from standing in Calls.Accepted(() => sheet.Transform(moved))
               from wall in Tessellated(meshing, shape, Transform.Identity)
               from faces in IO.lift(() => Standing(sheet, wall))
               from changed in IO.lift(() => {
                   Plane level = Plane.WorldXY;
                   bool stands = faces.ForAll(face => face.Rests(slack) && face.Holds(slack))
                       && wall.Vertices.ToPoint3dArray().All(at => sheet.ClosestMeshPoint(at, 0d) is { } found && found.Point.DistanceTo(at) <= slack);
                   return Conversions.Present(!stands && level.Transform(moved), new ChangedWall(new UnfoldedPlacement { Frame = level, Up = moved * Vector3d.ZAxis }, wall, faces, slack));
               })
               select changed;
    }

    private static Fin<Seq<WallFace>> Standing(Mesh sheet, Mesh wall) {
        const double Inset = 1d / 64d;
        const double Span = 1d - 3d * Inset;
        return Triangles(wall, static (_, _) => Point2d.Origin).Traverse(face =>
            Seq((Along: 0d, Up: 0d), (Along: Span, Up: 0d), (Along: 0d, Up: Span)).Traverse(share => {
                Point3d at = face[0].At + (Inset + share.Along) * (face[1].At - face[0].At) + (Inset + share.Up) * (face[2].At - face[0].At);
                return Conversions.Required(sheet.ClosestMeshPoint(at, 0d), subject: at).Map(found => (Offset: found.Point - at, Lengths: new Point2d(TexturePlacement.CoordinatesAt(found))));
            }).As().Map(read => {
                (Vector2d along, Vector2d up) = ((read[1].Lengths - read[0].Lengths) / Span, (read[2].Lengths - read[0].Lengths) / Span);
                Point2d first = read[0].Lengths - Inset * (along + up);
                return new WallFace([(face[0].At, first), (face[1].At, first + along), (face[2].At, first + up)], read.Map(static row => row.Offset).Strict());
            })).As();
    }

    private IO<Seq<Seq<(Point3d At, Point2d Lengths)>>> Continued(Tolerances tolerances, Mesh wall, Seq<WallFace> faces, double slack)
        => Unfolded(tolerances, [wall]).Map(sheet => {
            Seq<Seq<(Point3d At, Point2d Lengths)>> flat = Unrolled(sheet);
            ILookup<int, (WallFace Face, int Index)> kept = faces.Map(static (face, index) => (Face: face, Index: index)).Filter(row => row.Face.Stands(slack)).ToLookup(row => sheet.Pieces[row.Index]);
            FrozenSet<int> stands = kept.SelectMany(static piece => piece).Select(static row => row.Index).ToFrozenSet();
            return faces.Map((face, index) => stands.Contains(index) ? face.Corners : Joined(face.Center, index)).Strict();

            Seq<(Point3d At, Point2d Lengths)> Joined(Point3d center, int index) {
                Transform start = kept.Contains(sheet.Pieces[index]) ? Across(kept[sheet.Pieces[index]].MinBy(row => row.Face.Center.DistanceToSquared(center) / row.Face.Area)) : Transform.Identity;
                return flat[index].Map(corner => (corner.At, new Point2d(start * Raised(corner.Lengths)))).Strict();
            }

            Transform Across((WallFace Face, int Index) row) => Transform.PlaneToPlane(Based(flat[row.Index]), Based(row.Face.Corners));

            static Plane Based(Seq<(Point3d At, Point2d Lengths)> face) => new(Raised(face[0].Lengths), Raised(face[1].Lengths), Raised(face[2].Lengths));

            static Point3d Raised(Point2d at) => new(at.X, at.Y, 0d);
        });
}

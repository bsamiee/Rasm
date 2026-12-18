using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.History;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Modeling.Booleans;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.Input.Custom;

namespace Arches.Masonry;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class WallOpening {
    private const ObjectType Walls = ObjectType.Brep | ObjectType.Extrusion;

    // --- [WALLS]

    private static Fin<Either<Brep, Extrusion>> Material(RhinoObject found)
        => found.Geometry switch {
            Brep { IsSolid: true } wall when Arch.Definition.State(found).IsFail => Left<Brep, Extrusion>(wall),
            Extrusion { IsSolid: true } wall => Right<Brep, Extrusion>(wall),
            _ => Fault.Of(RhinoReason.Unsupported, found.ObjectType),
        };

    public static Fin<Brep> Solid(Extrusion wall) => Conversions.Required(wall.ToBrep(splitKinkyFaces: true), subject: wall.ObjectType);

    private static IO<Brep> Wall(Either<Brep, Extrusion> material) => material.Match(Left: static brep => IO.pure(brep), Right: static extrusion => Scopes.Acquired(IO.lift(() => Solid(extrusion))));

    public static double Thickness(RhinoObject found, Plane face) => found.Geometry.GetBoundingBox(face).Diagonal.Z;

    public static bool Walled(RhinoObject found, Option<Plane> face) => face.Exists(static plane => plane.ZAxis.IsPerpendicularTo(Vector3d.ZAxis)) && Material(found).IsSucc;

    public static ArchWall Around(GeometryBase wall, Arch arch) {
        BoundingBox box = Extent(wall, arch);
        return new ArchWall(box.Max.Y, box.Diagonal.Z);
    }

    private static Arch Stood(Arch arch, ArchWall wall) => arch with { Wall = Some(wall), Ring = arch.Ring.Map(ring => ring with { Depth = wall.Depth }) };

    private static BoundingBox Extent(GeometryBase wall, Arch arch) => wall.GetBoundingBox(new Plane(arch.Span.Frame.Origin, Vector3d.CrossProduct(arch.Up, arch.Inward), arch.Up));

    private static bool Holds(Brep wall, Arch arch, double tolerance)
        => Extent(wall, arch) is { Min.Z: var near, Max.Z: var far, Center.Z: var middle } && near <= tolerance && far >= -tolerance
            && wall.IsPointInside(arch.Facing.PointAt(0d, arch.Shape.Profile.Rise * arch.Length / 2d) + arch.Inward * middle, tolerance, strictlyIn: false);

    public static Option<string> Unavailable(RhinoDoc document, Arch arch) {
        bool Crosses(Brep wall) => Holds(wall, arch, document.ModelAbsoluteTolerance);
        bool Available(RhinoObject item)
            => Material(item).ToOption().Exists(material => material.Match(
                Left: Crosses,
                Right: extrusion => Solid(extrusion).ToOption().Exists(wall => {
                    using (wall)
                        return Crosses(wall);
                })));

        return arch.Wall.IsSome ? "It cuts its wall already"
            : document.Objects.GetObjectList(Walls).Any(Available) ? None
            : "No wall passes through this arch";
    }

    // --- [CUTS]

    private sealed record Opened((PickCapture Target, Either<Brep, Extrusion> Held) Wall, (PickCapture Target, Arch Held) Arch, Tolerances Tolerances) {
        public static HistoryKey<Opened> Key { get; } = HistoryKey.Object(Material).Zip(HistoryKey.Object(Arches.Arch.Definition.State)).Zip(HistoryKey.Doubles).Map(
            static held => held.Second switch {
                [var absolute, var relative, var angle] => Tolerances.Validated(absolute, relative, angle)
                    .Map(tolerances => new Opened(held.First.First, held.First.Second, tolerances)),
                var values => Fault.Of(RhinoReason.Mismatched, values),
            },
            static opened => ((opened.Wall, opened.Arch), Seq(opened.Tolerances.Absolute, opened.Tolerances.Relative, opened.Tolerances.Angle)));
    }

    private static readonly HistoryDefinition<Opened> s_history = new(Version: 1, Opened.Key, static opened => Cut(opened.Tolerances, opened.Wall.Held, opened.Arch.Held));

    public static HistoryReplay History => s_history;

    private static IO<Seq<GeometryPair>> Cut(Tolerances tolerances, Either<Brep, Extrusion> material, Arch arch)
        => (from wall in Wall(material)
            from voids in Scopes.Acquired(ArchGeometry.Voids(tolerances, arch, Through(Extent(wall, arch))))
            from cut in new SolidBoolean(SetOperation.Difference).Run(tolerances, new Operands<Brep>([wall], voids.Values))
            select cut.Values.Map(static piece => new GeometryPair(piece, None)).Strict()).Bracket();

    private static Interval Through(BoundingBox box) => new(box.Min.Z - box.Diagonal.Length / 100d, box.Max.Z + box.Diagonal.Length / 100d);

    public static IO<Unit> Open(CommandRun run, Guid wall, Seq<Guid> arches)
        => from tolerances in Tolerances.Read(run.Document, Space.Model)
           from cut in arches.FoldM(Seq(wall), (pieces, arch) => Pierced(run, tolerances, pieces, arch))
           select unit;

    private static IO<Seq<Guid>> Pierced(CommandRun run, Tolerances tolerances, Seq<Guid> pieces, Guid arch)
        => from opening in Found(run.Document, arch, Arch.Definition.State)
           from solids in pieces.MapM(piece => from found in Found(run.Document, piece, Material)
                                               from held in Wall(found.Held)
                                               select (found.Object, found.Capture, Held: held))
           from opened in solids.Find(solid => Holds(solid.Held, opening.Held, tolerances.Absolute)).Match(
               Some: solid => from stood in Arch.Definition.Edit(run.Document, opening.Object, held => Stood(held, Around(solid.Held, held)))
                              from moved in Found(run.Document, arch, Arch.Definition.State)
                              from cut in s_history.Run(run.Document, run.Command,
                                  new Opened((solid.Capture, solid.Held), (moved.Capture, moved.Held), tolerances), solid.Object.Attributes)
                              from hidden in Calls.Accepted(() => run.Document.Objects.Hide(solid.Object.Id, ignoreLayerMode: true))
                              select pieces.Filter(piece => piece != solid.Object.Id) + cut,
               None: () => IO.pure(pieces))
           select opened;

    private static IO<(RhinoObject Object, PickCapture Capture, T Held)> Found<T>(RhinoDoc doc, Guid id, Func<RhinoObject, Fin<T>> read)
        => (from reference in use(() => new ObjRef(doc, id))
            from capture in PickCapture.Of(reference)
            from found in IO.lift(() => Conversions.Required(doc.Objects.FindId(id), subject: id))
            from held in IO.lift(() => read(found))
            select (found, capture, held)).Bracket();

    // --- [COMMAND]

    public static CommandDefinition Definition { get; } = new("ArchOpening", new CommandInput.Document(static run =>
        from picked in Prompt.Of("Wall to open", new ObjectRequest(Walls) { Filter = Some<GetObjectGeometryFilter>(static (found, _, _) => Material(found).IsSucc) },
            static picks => IO.pure(picks[0].ObjectId)).Ask(run.Document)
        from found in Found(run.Document, picked, Material)
        from wall in Wall(found.Held)
        from tolerances in Tolerances.Read(run.Document, Space.Model)
        from all in Arch.Found(run.Document)
        let standing = all.Filter(row => Holds(wall, row.Arch, tolerances.Absolute)).Map(static row => row.Object.Id).Strict()
        from stands in IO.lift(Fault.Unless(!standing.IsEmpty, ArchReason.WallMissed, picked))
        from opened in run.Commit("Opening", Open(run, picked, standing))
        select opened)) {
        Presentation = new("ArchOpening") { Caption = "Opening", Help = "Cut a wall with the arches that stand in it", Icon = ArchesPlugIn.Icon("Opening") },
        History = Some(History),
    };
}

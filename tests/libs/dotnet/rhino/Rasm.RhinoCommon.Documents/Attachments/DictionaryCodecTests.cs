using System.Text.Json.Nodes;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.Traversals;
using Rhino;
using Rhino.Collections;
using Rhino.DocObjects;
using Rhino.FileIO;
using Rhino.Runtime;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Attachments;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class DictionaryCodecTests(Fixtures fixtures) {
    private sealed record Brick(string Identity, Seq<Point3d> Stroke);

    private static readonly DictionaryCodec<int> s_count = DictionaryCodec.Json<int>("Survey", 4);

    private static readonly DictionaryCodec<Brick> s_bricks = DictionaryCodec.Json<Brick>("Brick", 1) with {
        Transformed = Some<Func<Brick, Transform, Fin<Brick>>>(static (brick, move) => brick with { Stroke = brick.Stroke.Map(point => move * point).Strict() }),
    };

    private static readonly Brick s_painted = new("W-17", [new Point3d(2, 3, 5), new Point3d(7, 11, 13)]);

    private static IO<ObjectTarget> Wall(RhinoDoc doc) => IO.lift<ObjectTarget>(() => new ObjectTarget.Ids([doc.Objects.AddPoint(Point3d.Origin)]));

    private static void Follows(Brick expected, Transform move, Fin<Brick> actual) {
        Brick held = actual.ThrowIfFail();
        Assert.Equal(expected.Identity, held.Identity);
        Assert.Equal(expected.Stroke.Count, held.Stroke.Count);
        Assert.All(expected.Stroke.Zip(held.Stroke), pair => RhinoHost.PointsClose(move * pair.First, pair.Second, RhinoMath.SqrtEpsilon));
    }

    // --- [OBJECTS]

    [Fact]
    public async Task RecordsFollowAMoveAnUnevenScaleAndAMirrorAndARepaintedOneStartsAgainFromWhereItIs() {
        Transform moved = Transform.Translation(1, 2, 3);
        Transform scaled = Transform.Scale(Plane.WorldXY, 2, 4, 8);
        Transform mirrored = Transform.Mirror(Plane.WorldYZ);
        Brick repainted = new("W-18", [new Point3d(17, 19, 23)]);
        DictionaryCodec<Seq<Placed<int>>> courses = DictionaryCodec.Placed<int>("Course", 1);
        Placed<int> laid = new(new Point3d(2, 3, 5), new Vector3d(0, 2, 0), new Vector3d(0, 0, 2), new Vector3d(2, 0, 0), 17);
        (Fin<Brick> first, Fin<Seq<Placed<int>>> course, Fin<Brick> second) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from wall in Wall(doc)
            from painted in s_bricks.Save(doc, wall, s_painted)
            from stored in courses.Save(doc, wall, [laid])
            from follow in Seq(moved, scaled, mirrored).MapM(move => ObjectEdits.Transform(doc, wall, move))
            from followed in s_bricks.Read(doc, wall)
            from stands in courses.Read(doc, wall)
            from again in s_bricks.Save(doc, wall, repainted)
            from turned in ObjectEdits.Transform(doc, wall, scaled)
            from read in s_bricks.Read(doc, wall)
            select (Assert.Single(followed).Value, Assert.Single(stands).Value, Assert.Single(read).Value)));

        Transform motion = mirrored * scaled * moved;
        Placed<int> held = Assert.Single(course.ThrowIfFail());
        Follows(s_painted, motion, first);
        Assert.Equal(17, held.Value);
        RhinoHost.PointsClose(motion * new Point3d(8, 5, 9), held.ToModel * new Point3d(1, 2, 3), RhinoMath.SqrtEpsilon);
        Follows(repainted, scaled, second);
    }

    [Fact]
    public async Task ACopyLosesAndChangesRecordsOfItsOwnAndUndoRestoresTheOneItReplaced() {
        Brick revised = s_painted with { Identity = "W-18" };
        (Seq<int> counts, Seq<Fin<Brick>> edited, Fin<Brick> undone) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from wall in Wall(doc)
            from painted in s_bricks.Save(doc, wall, s_painted)
            from counted in s_count.Save(doc, wall, 18)
            from copies in ObjectEdits.Each(doc, wall, found => Some(IO.lift(() =>
                Conversions.Present(doc.Objects.Duplicate(found)).ToFin(Fault.Of(RhinoReason.Declined, found.Id)))))
            let copy = new ObjectTarget.Ids(copies)
            from cleared in s_count.Edit(doc, copy, static _ => Option<int>.None)
            from counts in Seq(wall, copy).MapM(held => s_count.Read(doc, held))
            from changed in s_bricks.Edit(doc, copy, static held => held.Map(static brick => brick with { Identity = "W-18" }))
            from edited in Seq(wall, copy).MapM(held => s_bricks.Read(doc, held))
            from reverted in IO.lift(() => Assert.True(doc.Undo()))
            from restored in s_bricks.Read(doc, copy)
            select (counts.Flatten().Map(static row => row.Value.ThrowIfFail()).Strict(), edited.Flatten().Map(static row => row.Value).Strict(), Assert.Single(restored).Value)));

        Assert.Equal(18, Assert.Single(counts));
        Assert.Equal([s_painted, revised], edited.Map(static brick => brick.ThrowIfFail()));
        Assert.Equal(s_painted, undone.ThrowIfFail());
    }

    // --- [FILES]

    [Fact]
    public async Task AStrokeFollowsAnObjectMovedAndSavedByAProgramThatNeverReadsIt() {
        string painted = await fixtures.PathAsync("painted.3dm");
        string moved = await fixtures.PathAsync("moved.3dm");
        Transform scaled = Transform.Scale(Plane.WorldXY, 2, 4, 8);
        Guid id = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from placed in IO.lift(() => doc.Objects.AddPoint(Point3d.Origin))
            from stored in s_bricks.Save(doc, new ObjectTarget.Ids([placed]), s_painted)
            from saved in RhinoHost.Write(doc, painted)
            select placed));
        await RhinoHost.RunAsync((
            from doc in use(() => Assert.IsType<RhinoDoc>(RhinoDoc.OpenHeadless(painted)))
            from placed in IO.lift(() => Assert.Equal(id, doc.Objects.Transform(id, scaled, deleteOriginal: true)))
            from saved in RhinoHost.Write(doc, moved)
            select saved).Bracket());

        using File3dm reopened = Assert.IsType<File3dm>(File3dm.Read(moved));
        Follows(s_painted, scaled, s_bricks.Read(Assert.IsType<File3dmObject>(reopened.Objects.FindId(id)).Attributes).Map(static held => Assert.Single(held.ToSeq())));
    }

    // --- [BLOCKS]

    [Fact]
    public async Task ANestedBlockYieldsItsMembersStrokeInTheWorldForEachInstanceBesideTheRecordAnInstanceHolds() {
        using Point mark = new(Point3d.Origin);
        Vector3d datum = new(1, 1, 1);
        Transform inner = Transform.Translation(7, 11, 13);
        Transform outer = Transform.Scale(Plane.WorldXY, 2, 4, 8);
        Transform mirrored = Transform.Mirror(Plane.WorldYZ);
        Brick own = s_painted with { Identity = "W-18" };
        (Guid plain, Guid overridden, Seq<(Seq<Guid> Path, Fin<Brick> Value)> rows) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            (from attributes in use(static () => new ObjectAttributes())
             from painted in s_bricks.Save<ObjectAttributes>(s_painted).Run(attributes)
             from child in Definitions.Add(doc, new DefinitionMetadata("Brick"), Point3d.Origin + datum, [new GeometryPair(mark, Some(attributes))])
             from nested in use(() => new InstanceReferenceGeometry(child, inner))
             from parent in Definitions.Add(doc, new DefinitionMetadata("Wall"), Point3d.Origin, [new GeometryPair(nested, None)])
             from placed in Instances.Place(doc, parent, [outer, mirrored])
             from replaced in s_bricks.Save(doc, new ObjectTarget.Ids([placed[1]]), own)
             from found in s_bricks.Read(doc, new ObjectTarget.Ids(placed), nested: true)
             select (placed[0], placed[1], found)).Bracket()));

        Transform member = inner * Transform.Translation(-datum);
        Follows(s_painted, outer * member, Assert.Single(rows.Filter(row => row.Path is [var root, _, _] && root == plain)).Value);
        Follows(s_painted, mirrored * member, Assert.Single(rows.Filter(row => row.Path is [var root, _, _] && root == overridden)).Value);
        Assert.Equal(own, Assert.Single(rows.Filter(static row => row.Path.Count is 1)).Value.ThrowIfFail());
        Assert.Equal(3, rows.Count);
    }

    [Fact]
    public async Task AnExplodedPieceHasTheStrokeOfItsEditedBlockWhereItStandsAndWhatItsInstanceKeptInOneUndoStep() {
        using Point mark = new(Point3d.Origin);
        Seq<Transform> places = [Transform.Scale(Plane.WorldXY, 2, 4, 8) * Transform.Translation(7, 11, 13), Transform.Mirror(Plane.WorldYZ)];
        (Seq<Fin<Brick>> strokes, Seq<int> kept, int steps) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            (from attributes in use(static () => new ObjectAttributes())
             from painted in s_bricks.Save<ObjectAttributes>(s_painted).Run(attributes)
             from definition in Definitions.Add(doc, new DefinitionMetadata("Brick"), Point3d.Origin, [new GeometryPair(mark, Some(attributes))])
             from renamed in Definitions.EditMembers(doc, definition, static _ => [Step.Set(static (ObjectAttributes held) => held.Name, "Repaired")])
             from placed in Instances.Place(doc, definition, places)
             from first in s_count.Save(doc, new ObjectTarget.Ids([placed[0]]), 18)
             from second in s_count.Save(doc, new ObjectTarget.Ids([placed[1]]), 37)
             let before = doc.GetUndoRecords().Length
             from exploded in Instances.Explode(doc, new ObjectTarget.Ids(placed), attributes: static piece =>
                 s_count.Read(piece.Owner).Map(static count => count.ToSeq().Map(static value => s_count.Save<ObjectAttributes>(value)).Strict()))
             let pieces = new ObjectTarget.Ids(exploded)
             from bricks in s_bricks.Read(doc, pieces)
             from counts in s_count.Read(doc, pieces)
             select (bricks.Map(static row => row.Value).Strict(), counts.Map(static row => row.Value.ThrowIfFail()).Strict(), doc.GetUndoRecords().Length - before)).Bracket()));

        Assert.Equal((2, 1), (strokes.Count, steps));
        Assert.All(places.Zip(strokes), static pair => Follows(s_painted, pair.First, pair.Second));
        Assert.Equal([18, 37], kept);
    }

    // --- [OWNERSHIP]

    [Fact]
    public async Task ReadingAnAbsentRecordNeverAttachesDataToGeometryOrAttributes()
        => await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            (from loose in use(static () => new Point(Point3d.Origin))
             from file in use(static () => new File3dm())
             from archived in IO.lift(() => file.Objects.AddPoint(Point3d.Origin))
             let live = Assert.IsType<PointObject>(doc.Objects.FindId(doc.Objects.AddPoint(Point3d.Origin)))
             let saved = Assert.IsType<File3dmObject>(file.Objects.FindId(archived))
             from read in Seq<CommonObject>(loose, live.Geometry, live.Attributes, saved.Geometry, saved.Attributes).MapM(static owner => IO.lift(() => {
                 int count = owner.UserData.Count;
                 Assert.Equal(Option<int>.None, s_count.Read(owner).ThrowIfFail());
                 Assert.Equal(count, owner.UserData.Count);
             }))
             select unit).Bracket()));

    [Fact]
    public void AnOlderRecordIsBroughtForwardFromTheVersionThatWroteIt() {
        using Point geometry = new(Point3d.Origin);
        ArchivableDictionary past = new() { Version = 2, Name = "Survey" };
        Assert.True(past.Set("Json", "3"u8.ToArray()) && geometry.UserDictionary.Set("Survey", past));
        DictionaryCodec<int> current = DictionaryCodec.Json<int>("Survey", 4,
            static _ => Fault.Of(RhinoReason.Unreadable, 1), static node => JsonValue.Create(node.GetValue<int>() + 4), static node => JsonValue.Create(node.GetValue<int>() * 10));

        Assert.Equal(Some(70), current.Read(geometry).ThrowIfFail());
    }

    [Fact]
    public async Task ANewerRecordIsReportedAndNeitherReplacedNorRemoved() {
        using Point geometry = new(Point3d.Origin);
        ArchivableDictionary future = new() { Version = s_count.Version + 1, Name = s_count.Name };
        byte[] opaque = [0, 0xff, 0x80, 1];
        Assert.True(future.Set("Opaque", opaque) && geometry.UserDictionary.Set(s_count.Name, future));

        Expect.FailedReason(s_count.Read(geometry), RhinoReason.Unreadable);
        await Expect.FailReasonAsync(s_count.Save<Point>(18).Run(geometry), RhinoReason.Unreadable);
        await Expect.FailReasonAsync(s_count.Edit<Point>(static _ => Option<int>.None).Run(geometry), RhinoReason.Unreadable);

        ArchivableDictionary retained = Assert.IsType<ArchivableDictionary>(geometry.UserDictionary[s_count.Name]);
        Assert.Equal((5, "Opaque"), (retained.Version, Assert.Single(retained.Keys)));
        Assert.Equal(opaque, Assert.IsType<byte[]>(retained["Opaque"]));
    }
}

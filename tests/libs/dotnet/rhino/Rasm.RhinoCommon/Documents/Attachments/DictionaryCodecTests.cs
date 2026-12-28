using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.Storage.Serialization;
using Rasm.Traversals;
using Rhino;
using Rhino.Collections;
using Rhino.DocObjects;
using Rhino.FileIO;
using Rhino.Runtime;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Documents.Attachments;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class DictionaryCodecTests(Fixtures fixtures) {
    private static readonly DictionaryCodec<int> s_count = DictionaryCodec.Json<int>("Survey", 4);

    // --- [ARCHIVES]

    public static TheoryData<StoreCodec<int>, string, byte[]> Encodings
        => new() {
            { RhinoJson.Info<int>(), nameof(CodecKind.Json), "37"u8.ToArray() },
            { new StoreCodec<int>.MsgPack(), nameof(CodecKind.MsgPack), [0x25] },
            { new StoreCodec<int>.Cbor(static (writer, value) => { writer.WriteInt32(value); return unit; }, static reader => reader.ReadInt32()), nameof(CodecKind.Cbor), [0x18, 0x25] },
        };

    [Theory]
    [MemberData(nameof(Encodings), DisableDiscoveryEnumeration = true)]
    public async Task ReopenedGeometryPreservesTheEncodingAndVersionAlongsideUnrelatedData(StoreCodec<int> encoding, string key, byte[] bytes) {
        string path = await fixtures.PathAsync("survey.3dm");
        using LineCurve owner = new(Point3d.Origin, new Point3d(1, 0, 0));
        Assert.True(owner.UserDictionary.Set("Custodian", "Design"));
        _ = await RhinoHost.RunAsync(DictionaryCodec.Of("Doors", 3, encoding).Save<LineCurve>(37).Run(owner));
        using File3dm model = new();
        Guid id = model.Objects.AddCurve(owner);
        Assert.True(model.Write(path, new File3dmWriteOptions { SaveUserData = true }));

        using File3dm saved = Assert.IsType<File3dm>(File3dm.Read(path));
        ArchivableDictionary root = Assert.IsType<File3dmObject>(saved.Objects.FindId(id)).Geometry.UserDictionary;
        Assert.True(root.TryGetValue("Doors", out object branch));
        ArchivableDictionary doors = Assert.IsType<ArchivableDictionary>(branch);
        Assert.True(root.TryGetValue("Custodian", out object custodian));
        Assert.Equal(("Design", 3, key), (Assert.IsType<string>(custodian), doors.Version, Assert.Single(doors.Keys)));
        Assert.True(doors.TryGetValue(key, out object data));
        Assert.Equal(bytes, Assert.IsType<byte[]>(data));
    }

    [Fact]
    public async Task RevisingACopiedAttachmentCannotChangeTheOriginalsArchivedRecord() {
        string path = await fixtures.PathAsync("copies.3dm");
        DictionaryCodec<int> course = DictionaryCodec.Json<int>("Course", 1);
        (Guid kept, Guid revised) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from id in IO.lift(() => doc.Objects.AddPoint(Point3d.Origin))
            let original = new ObjectTarget.Ids([id])
            from counted in s_count.Save(doc, original, 37)
            from laid in course.Save(doc, original, 18)
            from copies in ObjectEdits.Each(doc, original, found => Some(IO.lift(() =>
                Conversions.Present(doc.Objects.Duplicate(found)).ToFin(Fault.Of(RhinoReason.Declined, found.Id)))))
            let copy = new ObjectTarget.Ids(copies)
            from changed in s_count.Save(doc, copy, 41)
            from cleared in course.Edit(doc, copy, static _ => Option<int>.None)
            from saved in RhinoHost.Write(doc, path)
            select (id, Assert.Single(copies))));

        using File3dm reopened = Assert.IsType<File3dm>(File3dm.Read(path));
        Assert.Equal((Some(37), Some(18)), Stored(kept));
        Assert.Equal((Some(41), Option<int>.None), Stored(revised));

        (Option<int> Count, Option<int> Course) Stored(Guid id) {
            ObjectAttributes attributes = Assert.IsType<File3dmObject>(reopened.Objects.FindId(id)).Attributes;
            return (s_count.Read(attributes).ThrowIfFail(), course.Read(attributes).ThrowIfFail());
        }
    }

    [Fact]
    public async Task AMarkFollowsItsObjectFromWhereItWasLastPaintedThroughAProgramThatNeverReadsIt() {
        string painted = await fixtures.PathAsync("painted.3dm");
        string moved = await fixtures.PathAsync("moved.3dm");
        DictionaryCodec<Point3d> marks = DictionaryCodec.Json<Point3d>("Mark", 1) with {
            Transformed = Some<Func<Point3d, Transform, Fin<Point3d>>>(static (point, move) => move * point),
        };
        Guid id = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from placed in IO.lift(() => doc.Objects.AddPoint(Point3d.Origin))
            let wall = new ObjectTarget.Ids([placed])
            from first in marks.Save(doc, wall, new Point3d(17, 19, 23))
            from shifted in ObjectEdits.Transform(doc, wall, Transform.Translation(1, 2, 3))
            from repainted in marks.Save(doc, wall, new Point3d(2, 3, 5))
            from saved in RhinoHost.Write(doc, painted)
            select placed));
        await RhinoHost.RunAsync((
            from doc in use(() => Assert.IsType<RhinoDoc>(RhinoDoc.OpenHeadless(painted)))
            from placed in IO.lift(() => Assert.Equal(id, doc.Objects.Transform(id, Transform.Scale(Plane.WorldXY, 2, 4, 8), deleteOriginal: true)))
            from saved in RhinoHost.Write(doc, moved)
            select saved).Bracket());

        using File3dm reopened = Assert.IsType<File3dm>(File3dm.Read(moved));
        Option<Point3d> read = marks.Read(Assert.IsType<File3dmObject>(reopened.Objects.FindId(id)).Attributes).ThrowIfFail();
        RhinoHost.PointsClose(new Point3d(4, 12, 40), Assert.Single(read.ToSeq()), RhinoMath.SqrtEpsilon);
    }

    // --- [OWNERSHIP]

    [Fact]
    public async Task ReadingAnAbsentRecordNeverAttachesDataToGeometryOrAttributes()
        => await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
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
    public async Task AnOlderWriterCannotReplaceOrRemoveAnOpaqueFutureRecord() {
        using Point geometry = new(Point3d.Origin);
        ArchivableDictionary future = new() { Version = s_count.Version + 1, Name = s_count.Name };
        byte[] opaque = [0, 0xff, 0x80, 1];
        Assert.True(future.Set("Opaque", opaque) && geometry.UserDictionary.Set(s_count.Name, future));

        Expect.FailedReason(s_count.Read(geometry), RhinoReason.Unreadable);
        await Expect.FailReasonAsync(s_count.Save<Point>(18).Run(geometry), RhinoReason.Unreadable);
        await Expect.FailReasonAsync(s_count.Edit<Point>(static _ => Option<int>.None).Run(geometry), RhinoReason.Unreadable);

        Assert.True(geometry.UserDictionary.TryGetValue(s_count.Name, out object restored));
        ArchivableDictionary retained = Assert.IsType<ArchivableDictionary>(restored);
        Assert.Equal((5, "Opaque"), (retained.Version, Assert.Single(retained.Keys)));
        Assert.True(retained.TryGetValue("Opaque", out object payload));
        Assert.Equal(opaque, Assert.IsType<byte[]>(payload));
    }
}

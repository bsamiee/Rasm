using System.Runtime.InteropServices;
using System.Text.Json;
using NodaTime;
using Rasm.Data;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino.Collections;
using Rhino.DocObjects;
using Rhino.FileIO;
using Rhino.PlugIns;
using Rhino.Runtime;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Attachments;

// --- [SERVICES] ------------------------------------------------------------------------

[Guid("a7ae8c26-b958-451c-b90c-485b22eb8666")]
public sealed class SurveyData : AttachedDocuments;

public sealed class ArchivePlugIn : PlugIn;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class DictionariesTests(Fixtures fixtures) {

    // --- [ARCHIVES]

    private static readonly Instant s_written = Instant.FromUnixTimeTicks(0x0102_0304_0506_0708);
    private static readonly IO<Instant> s_now = IO.pure(s_written);
    private static readonly StoreCodec<int> s_integer = DictionaryCodec.Info<int>();

    public static TheoryData<CodecKind, string, byte[]> Payloads
        => new() {
            { CodecKind.Json, nameof(CodecKind.Json), "37"u8.ToArray() },
            { CodecKind.MsgPack, nameof(CodecKind.MsgPack), [0x25] },
            { CodecKind.Cbor, nameof(CodecKind.Cbor), [0x18, 0x25] },
        };

    [Theory]
    [MemberData(nameof(Payloads), DisableDiscoveryEnumeration = true)]
    public async Task ReopenedGeometryPreservesTheEncodingAndTimestampAlongsideUnrelatedData(CodecKind kind, string key, byte[] bytes) {
        string path = await fixtures.PathAsync("survey.3dm");
        using LineCurve owner = new(Point3d.Origin, new Point3d(1, 0, 0));
        Assert.True(owner.UserDictionary.Set("Custodian", "Design"));
        await RhinoHost.RunAsync(new AttachmentAddress.Entries(owner, "Schedules").Use(s_now,
            store => store.Run(Document.Put("Doors", "West", new EncodedBytes(kind, bytes), schemaVersion: 3))));
        using File3dm model = new();
        using ObjectAttributes attributes = new();
        Guid id = model.Objects.AddCurve(owner, attributes);
        Assert.True(model.Write(path, new File3dmWriteOptions { SaveUserData = true }));

        using File3dm saved = Assert.IsType<File3dm>(File3dm.Read(path));
        Assert.NotNull(saved);
        ArchivableDictionary root = Assert.IsType<File3dmObject>(saved.Objects.FindId(id)).Geometry.UserDictionary;
        Assert.True(root.TryGetString("Custodian", out string sibling));
        Assert.Equal("Design", sibling);
        Assert.True(root.TryGetDictionary("Schedules", out ArchivableDictionary schedules));
        Assert.True(schedules.TryGetDictionary("Doors", out ArchivableDictionary doors));
        Assert.True(doors.TryGetDictionary("West", out ArchivableDictionary entry));
        Assert.True(entry.TryGetInteger("Schema", out int version));
        Assert.Equal(3, version);
        Assert.True(entry.TryGetValue("At", out object at));
        Assert.True(entry.TryGetValue(key, out object stored));
        Assert.Equal(s_written.ToUnixTimeTicks(), Assert.IsType<long>(at));
        Assert.Equal(bytes, Assert.IsType<byte[]>(stored));
    }

    [Fact]
    public async Task RevisingACopiedAttachmentCannotChangeTheOriginalsArchivedRecord() {
        string path = await fixtures.PathAsync("copies.3dm");
        (Guid kept, Guid revised) = await RhinoHost.RunAsync(RhinoHost.Bound(
            from registered in IO.lift(static () => Assert.IsType<ArchivePlugIn>(HostUtils.CreatePlugIn(typeof(ArchivePlugIn), printDebugMessages: false)))
            from original in use(static () => new LineCurve(Point3d.Origin, new Point3d(1, 0, 0)))
            from placed in new AttachmentAddress.Attached(original, "Schedules", static () => new SurveyData()).Use(s_now,
                static store => store.Run(Document.Put("Doors", "West", 37, s_integer)))
            from copy in use(() => original.DuplicateCurve())
            from inherited in new AttachmentAddress.Attached(copy, "Schedules", static () => new SurveyData()).Use(s_now,
                static store => store.Run(Document.Get("Doors", "West", s_integer)))
            from preserved in IO.lift(() => Assert.Equal(placed, Assert.Single(inherited.Present.ToSeq()).Revision))
            from changed in new AttachmentAddress.Attached(copy, "Schedules", static () => new SurveyData()).Use(s_now,
                static store => store.Run(Document.Put("Doors", "West", 41, s_integer)))
            from file in use(static () => new File3dm())
            from attributes in use(static () => new ObjectAttributes())
            from first in IO.lift(() => file.Objects.AddCurve(original, attributes))
            from second in IO.lift(() => file.Objects.AddCurve(copy, attributes))
            from saved in Calls.Accepted(() => file.Write(path, new File3dmWriteOptions { SaveUserData = true }))
            select (first, second)));

        using File3dm reopened = Assert.IsType<File3dm>(File3dm.Read(path));
        Assert.All(Seq((Id: kept, Count: 37), (Id: revised, Count: 41)), row => {
            File3dmObject saved = Assert.IsType<File3dmObject>(reopened.Objects.FindId(row.Id));
            SurveyData data = Assert.IsType<SurveyData>(saved.Geometry.UserData.Find(typeof(SurveyData)));
            Assert.True(data.Documents.TryGetDictionary("Schedules", out ArchivableDictionary schedules));
            Assert.True(schedules.TryGetDictionary("Doors", out ArchivableDictionary doors));
            Assert.True(doors.TryGetDictionary("West", out ArchivableDictionary entry));
            Assert.True(entry.TryGetBytes(nameof(CodecKind.Json), out byte[] bytes));
            Assert.Equal(row.Count, JsonSerializer.Deserialize<int>(bytes));
        });
    }

    // --- [OWNERSHIP]

    [Fact]
    public async Task ReadingAnAbsentRecordNeverAttachesDataToGeometryOrAttributes() {
        DictionaryCodec<int> codec = DictionaryCodec.Json<int>("Survey", 1);
        await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from loose in use(static () => new Point(Point3d.Origin))
            from file in use(static () => new File3dm())
            from archived in IO.lift(() => file.Objects.AddPoint(Point3d.Origin))
            from placed in IO.lift(() => doc.Objects.AddPoint(Point3d.Origin))
            let live = doc.Objects.FindId(placed)
            let saved = file.Objects.FindId(archived)
            from read in Seq<Rhino.Runtime.CommonObject>(loose, live.Geometry, live.Attributes, saved.Geometry, saved.Attributes)
                .MapM(owner => {
                    int count = owner.UserData.Count;
                    return DictionaryOwner.Of(IO.pure(owner)).Load(codec).Bind(value => IO.lift(() => {
                        Assert.Equal(Option<int>.None, value);
                        Assert.Equal(count, owner.UserData.Count);
                    }));
                })
            select unit));
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task AnOlderWriterCannotReplaceOrRemoveAnOpaqueFutureRecord(bool remove) {
        using Point geometry = new(Point3d.Origin);
        DictionaryCodec<int> codec = DictionaryCodec.Json<int>("Survey", 4);
        ArchivableDictionary future = new() { Version = codec.Version + 1, Name = codec.Name };
        byte[] opaque = [0, 0xff, 0x80, 1];
        Assert.True(future.Set("Opaque", opaque));
        Assert.True(geometry.UserDictionary.Set(codec.Name, future));
        DictionaryOwner owner = DictionaryOwner.Of(IO.pure(geometry));

        Assert.Equal(Option<int>.None, await RhinoHost.RunAsync(owner.Load(codec)));
        await Expect.FailReasonAsync(remove ? owner.Remove(codec) : owner.Save(codec, 18), RhinoReason.Unreadable);
        Assert.True(geometry.UserDictionary.TryGetDictionary(codec.Name, out ArchivableDictionary retained));
        Assert.Equal(future.Version, retained.Version);
        Assert.Equal("Opaque", Assert.Single(retained.Keys));
        Assert.True(retained.TryGetBytes("Opaque", out byte[] bytes));
        Assert.Equal(opaque, bytes);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task UnsupportedConditionsFailBeforeTheFirstDictionaryIsAttached(bool delete) {
        using Point point = new(Point3d.Origin);
        IO<Unit> edit = new AttachmentAddress.Entries(point, "Schedules").Use(s_now, store => delete
            ? store.Run(Document.Delete("Doors", "West", new Precondition.Exists())).Map(unit)
            : store.Run(Document.Put("Doors", "West", 37, s_integer, new Precondition.Absent())).Map(unit));
        _ = await Expect.FailReasonAsync(edit, DataReason.Unsupported);
        Assert.Equal(0, point.UserData.Count);
    }

    [Fact]
    public async Task TwoEncodingsInOneEntryAreCorruptionEvenWhenOneWouldDecode() {
        using Point point = new(Point3d.Origin);
        ArchivableDictionary entry = new();
        Assert.True(entry.Set(nameof(CodecKind.Json), "37"u8.ToArray()));
        Assert.True(entry.Set(nameof(CodecKind.MsgPack), ")"u8.ToArray()));
        Assert.True(entry.Set("At", s_written.ToUnixTimeTicks()));
        ArchivableDictionary doors = new();
        Assert.True(doors.Set("West", entry));
        ArchivableDictionary schedules = new();
        Assert.True(schedules.Set("Doors", doors));
        Assert.True(point.UserDictionary.Set("Schedules", schedules));

        await Expect.FailReasonAsync(new AttachmentAddress.Entries(point, "Schedules").Use(s_now,
            static store => store.Run(Document.Get("Doors", "West", s_integer))), DataReason.Unreadable);
    }
}

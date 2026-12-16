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
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests;

[Guid("a7ae8c26-b958-451c-b90c-485b22eb8666")]
public sealed class SurveyData : AttachedDocuments;

public sealed class PersistenceArchivesTests(Fixtures fixtures) {
    private static readonly Instant s_written = Instant.FromUnixTimeTicks(0x0102_0304_0506_0708);
    private static readonly IO<Instant> s_now = IO.pure(s_written);
    private static readonly StoreCodec<int> s_integer = DictionaryCodec.Info<int>();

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

    public static TheoryData<CodecKind, string, byte[]> Payloads => new() {
        { CodecKind.Json, nameof(CodecKind.Json), "37"u8.ToArray() },
        { CodecKind.MsgPack, nameof(CodecKind.MsgPack), [0x25] },
        { CodecKind.Cbor, nameof(CodecKind.Cbor), [0x18, 0x25] },
    };

    [Theory]
    [MemberData(nameof(Payloads), DisableDiscoveryEnumeration = true)]
    public async Task ReopenedGeometryPreservesTheEncodingAndTimestampAlongsideUnrelatedData(CodecKind kind, string key, byte[] bytes) {
        string path = await fixtures.PathAsync("survey.3dm");
        using Point owner = new(Point3d.Origin);
        Assert.True(owner.UserDictionary.Set("Custodian", "Design"));
        await RhinoHost.RunAsync(new AttachmentAddress.Entries(owner, "Schedules").Use(s_now,
            store => store.Run(Document.Put("Doors", "West", new EncodedBytes(kind, bytes), schemaVersion: 3))));
        using File3dm model = new();
        using ObjectAttributes attributes = new();
        Guid id = model.Objects.Add(owner, attributes);
        Assert.True(model.Write(path, new File3dmWriteOptions { SaveUserData = true }));

        using File3dm saved = Assert.IsType<File3dm>(File3dm.Read(path));
        ArchivableDictionary root = saved.Objects.FindId(id).Geometry.UserDictionary;
        Assert.True(root.TryGetString("Custodian", out string sibling));
        Assert.Equal("Design", sibling);
        Assert.True(root.TryGetDictionary("Schedules", out ArchivableDictionary schedules));
        Assert.True(schedules.TryGetDictionary("Doors", out ArchivableDictionary doors));
        Assert.True(doors.TryGetDictionary("West", out ArchivableDictionary entry));
        Assert.True(entry.TryGetInteger("Schema", out int version));
        Assert.Equal(3, version);
        Assert.Equal(s_written.ToUnixTimeTicks(), Assert.IsType<long>(entry["At"]));
        Assert.Equal(bytes, Assert.IsType<byte[]>(entry[key]));
        Assert.Equal(3, entry.Count);
    }

    [Fact]
    public async Task RevisingACopiedAttachmentCannotChangeTheOriginalsArchivedRecord() {
        string path = await fixtures.PathAsync("copies.3dm");
        (Guid first, Guid second) = await RhinoHost.RunAsync(RhinoHost.Bound(
            from original in use(static () => new Point(Point3d.Origin))
            from placed in new AttachmentAddress.Attached(original, "Schedules", static () => new SurveyData()).Use(s_now,
                static store => store.Run(Document.Put("Doors", "West", 37, s_integer)))
            from copy in use(() => original.Duplicate())
            from inherited in new AttachmentAddress.Attached(copy, "Schedules", static () => new SurveyData()).Use(s_now,
                static store => store.Run(Document.Get("Doors", "West", s_integer)))
            from preserved in IO.lift(() => Assert.Equal(placed, Assert.Single(inherited.ToSeq()).Revision))
            from changed in new AttachmentAddress.Attached(copy, "Schedules", static () => new SurveyData()).Use(s_now,
                static store => store.Run(Document.Put("Doors", "West", 41, s_integer)))
            from file in use(static () => new File3dm())
            from attributes in use(static () => new ObjectAttributes())
            from first in IO.lift(() => file.Objects.Add(original, attributes))
            from second in IO.lift(() => file.Objects.Add(copy, attributes))
            from saved in Products.Accepted(() => file.Write(path, new File3dmWriteOptions { SaveUserData = true }))
            select (first, second)));

        using File3dm reopened = Assert.IsType<File3dm>(File3dm.Read(path));
        Assert.All(new[] { (Id: first, Count: 37), (Id: second, Count: 41) }, row =>
            Assert.True(reopened.Objects.FindId(row.Id).TryReadUserData(typeof(SurveyData).GUID, false, (_, reader) => {
                Assert.True(reader.ReadDictionary().TryGetDictionary("Schedules", out ArchivableDictionary schedules));
                Assert.True(schedules.TryGetDictionary("Doors", out ArchivableDictionary doors));
                Assert.True(doors.TryGetDictionary("West", out ArchivableDictionary entry));
                Assert.True(entry.TryGetBytes(nameof(CodecKind.Json), out byte[] bytes));
                return JsonSerializer.Deserialize<int>(bytes) == row.Count;
            })));
    }

    [Fact]
    public async Task ObjectUserTextKeepsOtherScopesAndSurvivesAnArchiveWrite() {
        string path = await fixtures.PathAsync("objects.3dm");
        Guid target = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from attributes in use(static () => new ObjectAttributes())
            from seeded in Products.Accepted(() => attributes.SetUserString("Hardware.Count", "17"))
            from id in IO.lift(() => doc.Objects.AddPoint(Point3d.Origin, attributes))
            from written in new AttachmentAddress.UserText(doc.Objects.FindId(id)).Use(s_now,
                static store => store.Run(KeyValue.Set("Doors", "Count", 23, s_integer)))
            from saved in RhinoHost.Write(doc, path)
            select id));

        using File3dm reopened = Assert.IsType<File3dm>(File3dm.Read(path));
        ObjectAttributes attributes = reopened.Objects.FindId(target).Attributes;
        Assert.Equal(("17", "23"), (attributes.GetUserString("Hardware.Count"), attributes.GetUserString("Doors.Count")));
    }

    public static TheoryData<Func<Store, Fin<Unit>>> ConditionalChanges => new() {
        static store => store.Check(Document.Put("Doors", "West", 37, s_integer, new Precondition.Absent())),
        static store => store.Check(Document.Delete("Doors", "West", new Precondition.Exists())),
    };

    [Theory]
    [MemberData(nameof(ConditionalChanges), DisableDiscoveryEnumeration = true)]
    public async Task PlanningAConditionalChangeFailsBeforeAttachingADictionary(Func<Store, Fin<Unit>> plan) {
        using Point point = new(Point3d.Origin);
        Fin<Unit> planned = await RhinoHost.RunAsync(new AttachmentAddress.Entries(point, "Schedules").Use(s_now, store => IO.pure(plan(store))));
        Expect.FailedReason(planned, DataReason.Unsupported);
        Assert.Equal(0, point.UserData.Count);
    }

    [Fact]
    public async Task TwoEncodingsInOneEntryAreCorruptionEvenWhenOneWouldDecode() {
        using Point point = new(Point3d.Origin);
        ArchivableDictionary entry = new();
        Assert.True(entry.Set(nameof(CodecKind.Json), "37"u8.ToArray()));
        Assert.True(entry.Set(nameof(CodecKind.MsgPack), new byte[] { 0x29 }));
        Assert.True(entry.Set("At", s_written.ToUnixTimeTicks()));
        ArchivableDictionary doors = new();
        Assert.True(doors.Set("West", entry));
        ArchivableDictionary schedules = new();
        Assert.True(schedules.Set("Doors", doors));
        Assert.True(point.UserDictionary.Set("Schedules", schedules));

        await Expect.FailReasonAsync(new AttachmentAddress.Entries(point, "Schedules").Use(s_now,
            static store => store.Run(Document.Get("Doors", "West", s_integer))), DataReason.Unreadable);
    }

    [Fact]
    public async Task ScanningASectionSkipsOtherScopesAndResumesAfterTheLastKeyRegardlessOfCase() {
        using File3dm file = new();
        KeyName section = KeyName.Validated("Survey").ThrowIfFail();
        file.Strings.SetString(section, "Doors.A1", "17");
        file.Strings.SetString(section, "Doors.a2", "18");
        file.Strings.SetString(section, "Doors.A3", "19");
        file.Strings.SetString(section, "DoorsExtra.A2", "20");
        file.Strings.SetString("Hardware", "Doors.A11", "21");
        Seq<string> keys = await RhinoHost.RunAsync(new AttachmentAddress.UserText(file, section).Use(s_now,
            static store => store.Run(KeyValue.Scan("doors", new Page(Prefix: "A", After: "a1", Limit: 1)))));
        Assert.Equal("a2", Assert.Single(keys));
    }
}

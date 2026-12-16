using System.Runtime.InteropServices;
using System.Text.Json;
using NodaTime;
using Rasm.Data;
using Rasm.Data.Documents;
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
    private static readonly IO<Instant> s_now = IO.pure(Instant.FromUnixTimeTicks(0x0102_0304_0506_0708));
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

    [Fact]
    public async Task ANewerRecordIsPreservedByteForByteWhenAnOlderWriterTriesToSave() {
        using Point geometry = new(Point3d.Origin);
        DictionaryCodec<int> codec = DictionaryCodec.Json<int>("Survey", 4);
        ArchivableDictionary future = new() { Version = codec.Version + 1, Name = codec.Name };
        byte[] opaque = [0, 0xff, 0x80, 1];
        Assert.True(future.Set("Opaque", opaque));
        Assert.True(geometry.UserDictionary.Set(codec.Name, future));
        DictionaryOwner owner = DictionaryOwner.Of(IO.pure(geometry));

        Assert.Equal(Option<int>.None, await RhinoHost.RunAsync(owner.Load(codec)));
        await Expect.FailReasonAsync(owner.Save(codec, 18), RhinoReason.Unreadable);
        Assert.True(geometry.UserDictionary.TryGetDictionary(codec.Name, out ArchivableDictionary retained));
        Assert.Equal(future.Version, retained.Version);
        Assert.Equal("Opaque", Assert.Single(retained.Keys));
        Assert.True(retained.TryGetBytes("Opaque", out byte[] bytes));
        Assert.Equal(opaque, bytes);
    }

    [Fact]
    public async Task AnEntrySurvivesARealGeometryCopyAndCanBeReadWithoutTheStoreCodec() {
        string path = Path.Combine((await fixtures.TakeAsync(Fixtures.Folder)).FullName, "survey.3dm");
        using Point owner = new(Point3d.Origin);
        Assert.True(owner.UserDictionary.Set("Custodian", "Design"));
        await RhinoHost.RunAsync(new AttachmentAddress.Entries(owner, "Schedules").Use(s_now,
            static store => store.Run(Document.Put("Doors", "West", 37, s_integer, schemaVersion: 3))));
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
        Assert.True(entry.TryGetBytes(CodecKind.Json.Key, out byte[] bytes));
        Assert.Equal(37, JsonSerializer.Deserialize<int>(bytes));
    }

    [Fact]
    public async Task RevisingACopiedAttachmentCannotChangeTheOriginalsArchivedRecord() {
        string path = Path.Combine((await fixtures.TakeAsync(Fixtures.Folder)).FullName, "copies.3dm");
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
                Assert.True(entry.TryGetBytes(CodecKind.Json.Key, out byte[] bytes));
                return JsonSerializer.Deserialize<int>(bytes) == row.Count;
            })));
    }

    [Fact]
    public async Task ObjectUserTextKeepsOtherScopesAndSurvivesAnArchiveWrite() {
        string path = Path.Combine((await fixtures.TakeAsync(Fixtures.Folder)).FullName, "objects.3dm");
        Guid target = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from attributes in use(static () => new ObjectAttributes())
            from seeded in Products.Accepted(() => attributes.SetUserString("Hardware.Count", "17"))
            from id in IO.lift(() => doc.Objects.AddPoint(Point3d.Origin, attributes))
            from written in new AttachmentAddress.UserText(doc.Objects.FindId(id)).Use(s_now,
                static store => store.Run(KeyValue.Set("Doors", "Count", 23, s_integer)))
            from options in use(static () => new FileWriteOptions { SuppressDialogBoxes = true })
            from saved in Products.Accepted(() => doc.Write3dmFile(path, options))
            select id));

        using File3dm reopened = Assert.IsType<File3dm>(File3dm.Read(path));
        ObjectAttributes attributes = reopened.Objects.FindId(target).Attributes;
        Assert.Equal(("17", "23"), (attributes.GetUserString("Hardware.Count"), attributes.GetUserString("Doors.Count")));
    }

    [Fact]
    public async Task AnUnsupportedConditionalDeleteIsRefusedBeforeTheOwnerIsTouched() {
        using Point point = new(Point3d.Origin);
        Fin<Unit> planned = await RhinoHost.RunAsync(new AttachmentAddress.Entries(point, "Schedules").Use(s_now,
            static store => IO.pure(store.Check(Document.Delete("Doors", "West", new Precondition.Exists())))));

        Expect.FailedReason(planned, DataReason.Unsupported);
        Assert.Equal(0, point.UserData.Count);
    }
}

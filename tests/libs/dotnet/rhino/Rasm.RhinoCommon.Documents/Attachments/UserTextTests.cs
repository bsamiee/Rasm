using LanguageExt.ClassInstances;
using NodaTime;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Storage.Documents;
using Rasm.Storage.Serialization;
using Rhino.DocObjects;
using Rhino.FileIO;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Attachments;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class UserTextTests(Fixtures fixtures) {
    private static readonly IO<Instant> s_now = IO.pure(Instant.FromUnixTimeTicks(0x0102_0304_0506_0708));

    private static HashMap<EqStringOrdinalIgnoreCase, string, Option<string>> Edits(params Seq<(string Key, Option<string> Value)> edits)
        => toHashMap<EqStringOrdinalIgnoreCase, string, Option<string>>(edits);

    // --- [SECTIONS]

    [Fact]
    public async Task ASectionEditRemovesObsoleteKeysWithoutErasingSameNamedEntriesElsewhere() {
        string path = await fixtures.PathAsync("survey.3dm");
        using File3dm file = new();
        file.Strings.SetString("Survey", "Height", "2");
        file.Strings.SetString("Survey", "Depth", "3");
        file.Strings.SetString("Hardware", "Depth", "5");
        await RhinoHost.RunAsync(UserText.Write(file, Edits(("Height", Some("7")), ("Depth", None), ("Width", Some("11"))), KeyName.Validated("Survey").ThrowIfFail()));
        Assert.True(file.Write(path, new File3dmWriteOptions { SaveUserData = true }));

        using File3dm saved = Assert.IsType<File3dm>(File3dm.Read(path));
        Assert.Equal(["Hardware\\Depth=5", "Survey\\Height=7", "Survey\\Width=11"],
            Enumerable.Range(0, saved.Strings.Count).Select(at => $"{saved.Strings.GetKey(at)}={saved.Strings.GetValue(at)}").Order(StringComparer.Ordinal), StringComparer.Ordinal);
    }

    [Fact]
    public async Task AQualifiedKeyCannotSmuggleASectionChangeIntoARootEdit() {
        using File3dm file = new();
        file.Strings.SetString("Height", "2");
        file.Strings.SetString("Survey", "Depth", "3");

        Fault<RhinoReason> fault = await Expect.FailReasonAsync(UserText.Write(file, Edits(("Height", Some("7")), ("Survey\\Depth", Some("11")))), RhinoReason.Unqualified);

        Assert.Equal("Survey\\Depth", fault.Subject);
        Assert.Equal(("2", "3"), (file.Strings.GetValue("Height"), file.Strings.GetValue("Survey", "Depth")));
    }

    // --- [KEYSPACES]

    [Fact]
    public async Task ObjectUserTextKeepsOtherScopesAndSurvivesAnArchiveWrite() {
        string path = await fixtures.PathAsync("objects.3dm");
        Guid target = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from attributes in use(static () => new ObjectAttributes())
            from seeded in Calls.Accepted(() => attributes.SetUserString("Hardware.Count", "17"))
            let id = doc.Objects.AddPoint(Point3d.Origin, attributes)
            from written in new UserTextAddress(Assert.IsType<PointObject>(doc.Objects.FindId(id))).Use(static store =>
                store.Run(KeyValue.Set("Doors", "Count", 23, RhinoJson.Info<int>()))
                    >> store.Run(Document.Put("Rooms", "West", new EncodedBytes(CodecKind.Json, "37"u8.ToArray()), schemaVersion: 3)), s_now)
            from saved in RhinoHost.Write(doc, path)
            select id));

        using File3dm reopened = Assert.IsType<File3dm>(File3dm.Read(path));
        ObjectAttributes attributes = Assert.IsType<File3dmObject>(reopened.Objects.FindId(target)).Attributes;
        Assert.Equal(("17", "23", """{"schema":3,"at":72623859790382856,"content":37}"""),
            (attributes.GetUserString("Hardware.Count"), attributes.GetUserString("Doors.Count"), attributes.GetUserString("Rooms.West")));
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task UnsupportedConditionsFailBeforeTheFirstTextIsAttached(bool delete) {
        using Point point = new(Point3d.Origin);
        IO<Unit> edit = new UserTextAddress(point).Use(store => delete
            ? store.Run(Document.Delete("Doors", "West", new Precondition.Exists())).Map(unit)
            : store.Run(new DocumentSet<int>("Doors", RhinoJson.Info<int>()).Put("West", 37, new Precondition.Absent())).Map(unit), s_now);

        _ = await Expect.FailReasonAsync(edit, StorageReason.Unsupported);
        Assert.Equal(0, point.UserStringCount);
    }

    [Fact]
    public async Task RemovingFromADottedKeyspaceCannotDeleteAKeyInItsParent() {
        using File3dm file = new();
        KeyName section = KeyName.Validated("Survey").ThrowIfFail();
        await using Store store = await RhinoHost.RunAsync(new UserTextAddress(file, section).Open(s_now));
        _ = await RhinoHost.RunAsync(store.Run(KeyValue.Set("Doors", "West.Count", 17, RhinoJson.Info<int>())));

        Fault<RhinoReason> fault = await Expect.FailReasonAsync(store.Run(KeyValue.Remove("Doors.West", "Count")), RhinoReason.Unqualified);

        Assert.Equal(("Doors.West", "17"), (fault.Subject, file.Strings.GetValue(section, "Doors.West.Count")));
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

        Seq<string> keys = await RhinoHost.RunAsync(new UserTextAddress(file, section).Use(
            static store => store.Run(KeyValue.Scan("doors", new Page(Prefix: "A", After: "a1", Limit: 1))), s_now));

        Assert.Equal("a2", Assert.Single(keys));
    }
}

using LanguageExt.ClassInstances;
using NodaTime;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Storage.Documents;
using Rhino.DocObjects;
using Rhino.FileIO;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Attachments;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class UserTextTests(Fixtures fixtures) {
    private static readonly IO<Instant> s_now = IO.pure(Instant.FromUnixTimeSeconds(0));

    // --- [SECTIONS]

    [Fact]
    public async Task ASectionEditRemovesObsoleteKeysWithoutErasingSameNamedEntriesElsewhere() {
        string path = await fixtures.PathAsync("survey.3dm");
        using File3dm file = new();
        file.Strings.SetString("Survey", "Height", "2");
        file.Strings.SetString("Survey", "Depth", "3");
        file.Strings.SetString("Hardware", "Depth", "5");
        KeyName section = KeyName.Validated("Survey").ThrowIfFail();
        await RhinoHost.RunAsync(UserText.Write(file, HashMap<EqStringOrdinalIgnoreCase, string, Option<string>>(
            ("Height", Some("7")), ("Depth", None), ("Width", Some("11"))), section));
        Assert.True(file.Write(path, new File3dmWriteOptions { SaveUserData = true }));

        using File3dm saved = Assert.IsType<File3dm>(File3dm.Read(path));
        Assert.Equal(("7", "11", "5"), (saved.Strings.GetValue("Survey", "Height"), saved.Strings.GetValue("Survey", "Width"), saved.Strings.GetValue("Hardware", "Depth")));
        Assert.DoesNotContain("Survey\\Depth", Enumerable.Range(0, saved.Strings.Count).Select(saved.Strings.GetKey), StringComparer.Ordinal);
    }

    [Fact]
    public async Task AQualifiedKeyCannotSmuggleASectionChangeIntoARootEdit() {
        using File3dm file = new();
        file.Strings.SetString("Height", "2");
        file.Strings.SetString("Survey", "Depth", "3");
        HashMap<EqStringOrdinalIgnoreCase, string, Option<string>> edits =
            HashMap<EqStringOrdinalIgnoreCase, string, Option<string>>(("Height", Some("7")), ("Survey\\Depth", Some("11")));
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(UserText.Write(file, edits), RhinoReason.Unqualified);
        Assert.Equal("Survey\\Depth", fault.Subject);
        Assert.Equal(("2", "3"), (file.Strings.GetValue("Height"), file.Strings.GetValue("Survey", "Depth")));
    }

    [Fact]
    public async Task ARefusedEditInsideAnotherCommitGivesDocumentTextItsValuesBack() {
        HashMap<EqStringOrdinalIgnoreCase, string, Option<string>> edits = HashMap<EqStringOrdinalIgnoreCase, string, Option<string>>(("Height", Some("7")), ("Depth", Some("3")));
        (string? height, string? depth) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from seeded in IO.lift(() => doc.Strings.SetString("Height", "2"))
            from outer in Commits.Commit(doc, "Outer", Commits.Write(doc, UserText.Write(doc, edits) >> IO.fail<Unit>(Errors.Closed)).Try().Run().As())
            select (doc.Strings.GetValue("Height"), doc.Strings.GetValue("Depth"))));

        Assert.Equal("2", height);
        Assert.True(string.IsNullOrEmpty(depth));
    }

    // --- [KEYSPACES]

    [Fact]
    public async Task ValuesAndDocumentsInObjectUserTextKeepOtherScopesAndSurviveAnArchiveWrite() {
        string path = await fixtures.PathAsync("objects.3dm");
        DocumentSet<int> rooms = new("Rooms", DictionaryCodec.Info<int>());
        Guid target = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from attributes in use(static () => new ObjectAttributes())
            from seeded in Calls.Accepted(() => attributes.SetUserString("Hardware.Count", "17"))
            from id in IO.lift(() => doc.Objects.AddPoint(Point3d.Origin, attributes))
            from written in new UserTextAddress(Assert.IsType<RhinoObject>(doc.Objects.FindId(id), exactMatch: false)).Use(s_now,
                store => store.Run(KeyValue.Set("Doors", "Count", 23, DictionaryCodec.Info<int>())) >> store.Run(rooms.Put("West", 37)))
            from saved in RhinoHost.Write(doc, path)
            select id));

        using File3dm reopened = Assert.IsType<File3dm>(File3dm.Read(path));
        ObjectAttributes attributes = Assert.IsType<File3dmObject>(reopened.Objects.FindId(target)).Attributes;
        Assert.Equal(("17", "23"), (attributes.GetUserString("Hardware.Count"), attributes.GetUserString("Doors.Count")));
        DocumentEntry<int> room = await RhinoHost.RunAsync(new UserTextAddress(attributes).Use(s_now, store => store.Run(rooms.Read("West"))));
        Assert.Equal(37, Assert.Single(room.Present.ToSeq()).Value);
    }

    [Fact]
    public async Task RemovingFromADottedKeyspaceCannotDeleteAKeyInItsParent() {
        using File3dm file = new();
        KeyName section = KeyName.Validated("Survey").ThrowIfFail();
        await using Store store = await RhinoHost.RunAsync(new UserTextAddress(file, section).Open(s_now));
        _ = await RhinoHost.RunAsync(store.Run(KeyValue.Set("Doors", "West.Count", 17, DictionaryCodec.Info<int>())));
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
        Seq<string> keys = await RhinoHost.RunAsync(new UserTextAddress(file, section).Use(s_now,
            static store => store.Run(KeyValue.Scan("doors", new Page(Prefix: "A", After: "a1", Limit: 1)))));
        Assert.Equal("a2", Assert.Single(keys));
    }
}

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

public sealed class UserTextTests {
    private static readonly IO<Instant> s_now = IO.pure(Instant.FromUnixTimeSeconds(0));

    private static HashMap<EqStringOrdinalIgnoreCase, string, Option<string>> Edits(params Seq<(string Key, Option<string> Value)> edits)
        => toHashMap<EqStringOrdinalIgnoreCase, string, Option<string>>(edits);

    // --- [SECTIONS]

    [Fact]
    public async Task ASectionEditRemovesItsObsoleteKeysAndLeavesTheSameNamesElsewhere() {
        using File3dm file = new();
        file.Strings.SetString("Survey", "Height", "2");
        file.Strings.SetString("Survey", "Depth", "3");
        file.Strings.SetString("Hardware", "Depth", "5");

        await RhinoHost.RunAsync(UserText.Write(file, Edits(("Height", Some("7")), ("Depth", None), ("Width", Some("11"))), KeyName.Validated("Survey").ThrowIfFail()));

        Assert.Equal(["Hardware\\Depth=5", "Survey\\Height=7", "Survey\\Width=11"],
            Enumerable.Range(0, file.Strings.Count).Select(at => $"{file.Strings.GetKey(at)}={file.Strings.GetValue(at)}").Order(StringComparer.Ordinal), StringComparer.Ordinal);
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

    [Fact]
    public async Task ARefusedEditInsideAnotherCommitGivesDocumentTextItsValuesBack() {
        (string? height, string? depth) = await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from seeded in IO.lift(() => doc.Strings.SetString("Height", "2"))
            from outer in Commits.Commit(doc, "Outer", Commits.Write(doc,
                UserText.Write(doc, Edits(("Height", Some("7")), ("Depth", Some("3")))) >> IO.fail<Unit>(Errors.Closed)).Try().Run().As())
            select (doc.Strings.GetValue("Height"), doc.Strings.GetValue("Depth"))));

        Assert.Equal("2", height);
        Assert.True(string.IsNullOrEmpty(depth));
    }

    // --- [KEYSPACES]

    [Fact]
    public async Task ValuesAndDocumentsOfAnObjectAreUserTextAPersonCanReadBesideOtherScopes() {
        DocumentSet<int> rooms = new("Rooms", DictionaryCodec.Info<int>());
        (string? hardware, string? doors, string? west) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from attributes in use(static () => new ObjectAttributes())
            from seeded in Calls.Accepted(() => attributes.SetUserString("Hardware.Count", "17"))
            let id = doc.Objects.AddPoint(Point3d.Origin, attributes)
            from written in new UserTextAddress(Assert.IsType<PointObject>(doc.Objects.FindId(id))).Use(s_now,
                store => store.Run(KeyValue.Set("Doors", "Count", 23, DictionaryCodec.Info<int>())) >> store.Run(rooms.Put("West", 37)))
            let held = doc.Objects.FindId(id).Attributes
            select (held.GetUserString("Hardware.Count"), held.GetUserString("Doors.Count"), held.GetUserString("Rooms.West"))));

        Assert.Equal(("17", "23", """{"at":0,"content":37}"""), (hardware, doors, west));
    }

    [Fact]
    public async Task AKeyspaceInASectionScansItsOwnKeysInAnyCaseAndCannotRemoveThoseOfItsParent() {
        using File3dm file = new();
        KeyName section = KeyName.Validated("Survey").ThrowIfFail();
        file.Strings.SetString(section, "Doors.A1", "17");
        file.Strings.SetString(section, "Doors.a2.Count", "18");
        file.Strings.SetString(section, "Doors.A3", "19");
        file.Strings.SetString(section, "DoorsExtra.A2", "20");
        file.Strings.SetString("Hardware", "Doors.A11", "21");
        await using Store store = await RhinoHost.RunAsync(new UserTextAddress(file, section).Open(s_now));

        Seq<string> keys = await RhinoHost.RunAsync(store.Run(KeyValue.Scan("doors", new Page(Prefix: "A", After: "a1", Limit: 1))));
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(store.Run(KeyValue.Remove("Doors.a2", "Count")), RhinoReason.Unqualified);

        Assert.Equal("a2.Count", Assert.Single(keys));
        Assert.Equal(("Doors.a2", "18"), (fault.Subject, file.Strings.GetValue(section, "Doors.a2.Count")));
    }
}

using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.Collections;
using Rhino.FileIO;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Attachments;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class DocumentDataTests(Fixtures fixtures) {
    private static readonly Guid s_plugIn = Guid.Parse("5f0c2a53-4c41-4d0e-9f0e-2f0d9d1a7b11");

    private static DocumentData<int> Counted(string name, Atom<int> held)
        => new(DictionaryCodec.Json<int>(name, 1), 0, (_, _) => held.ValueIO, (_, value) => held.SwapIO(_ => value).Map(static _ => unit));

    private static ArchivableDictionary Record(int version, string key, byte[] bytes) {
        ArchivableDictionary record = new() { Version = version };
        Assert.True(record.Set(key, bytes));
        return record;
    }

    private static IO<T> Archived<T>(string path, BinaryArchiveMode mode, Func<BinaryArchiveFile, IO<T>> body)
        => use(() => new BinaryArchiveFile(path, mode)).Bind(file => Calls.Accepted(file.Open).Bind(_ => body(file))).Bracket();

    private static IO<Unit> Written(string path, ArchivableDictionary root)
        => Archived(path, BinaryArchiveMode.Write3dm, file => IO.lift(() => file.Writer.WriteDictionary(root)));

    private static IO<Unit> Read(RhinoDoc doc, string path, Seq<DocumentData> data)
        => use(static () => new FileReadOptions { OpenMode = true })
            .Bind(options => Archived(path, BinaryArchiveMode.Read3dm, file => DocumentData.Read(doc, s_plugIn, file.Reader, options, data))).Bracket();

    [Fact]
    public async Task ASaveKeepsRecordsOfANewerPlugInBesideTheOnesThisOneChanged() {
        string opened = await fixtures.PathAsync("opened.bin");
        string saved = await fixtures.PathAsync("saved.bin");
        byte[] opaque = [0, 0xff, 0x80, 1];
        ArchivableDictionary root = new();
        Assert.True(root.Set("Rooms", Record(2, "Opaque", opaque)) && root.Set("Later", Record(1, "Opaque", opaque)) && root.Set("Doors", Record(1, "Json", "37"u8.ToArray())));
        (Atom<int> doors, Atom<int> rooms) = (Atom(0), Atom(5));
        Seq<DocumentData> data = [Counted("Doors", doors), Counted("Rooms", rooms)];

        ArchivableDictionary kept = await RhinoHost.RunAsync(Written(opened, root) >> RhinoHost.Headless(doc =>
            (from read in Read(doc, opened, data)
             from changed in doors.SwapIO(static count => count + 4)
             from options in use(static () => new FileWriteOptions { WriteUserData = true })
             from written in Archived(saved, BinaryArchiveMode.Write3dm, file => DocumentData.Write(doc, s_plugIn, file.Writer, options, data))
             from found in Archived(saved, BinaryArchiveMode.Read3dm, static file => IO.lift(file.Reader.ReadDictionary))
             select found).Bracket()));

        Assert.Equal(5, rooms.Value);
        Assert.Equal(["Doors", "Later", "Rooms"], kept.Keys.Order(StringComparer.Ordinal));
        Assert.Equal("41"u8.ToArray(), Assert.IsType<byte[]>(Assert.IsType<ArchivableDictionary>(kept["Doors"])["Json"]));
        Assert.All(Seq((Name: "Rooms", Version: 2), (Name: "Later", Version: 1)), row => {
            ArchivableDictionary record = Assert.IsType<ArchivableDictionary>(kept[row.Name]);
            Assert.Equal(row.Version, record.Version);
            Assert.Equal(opaque, Assert.IsType<byte[]>(record["Opaque"]));
        });
    }

    [Fact]
    public async Task ADamagedRecordIsNamedAndTheOthersAreRestored() {
        string path = await fixtures.PathAsync("damaged.bin");
        ArchivableDictionary root = new();
        Assert.True(root.Set("Rooms", Record(1, "Json", "{"u8.ToArray())) && root.Set("Doors", Record(1, "Json", "37"u8.ToArray())));
        (Atom<int> doors, Atom<int> rooms) = (Atom(0), Atom(5));

        Fault<RhinoReason> fault = await Expect.FailReasonAsync(Written(path, root) >> RhinoHost.Headless(doc =>
            Read(doc, path, [Counted("Rooms", rooms), Counted("Doors", doors)])), RhinoReason.Unreadable);

        Assert.Equal(("Rooms", 37, 5), (fault.Subject, doors.Value, rooms.Value));
    }
}

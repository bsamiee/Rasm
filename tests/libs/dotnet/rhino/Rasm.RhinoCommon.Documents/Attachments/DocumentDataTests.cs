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

    private static IO<T> Archived<T>(string path, BinaryArchiveMode mode, Func<BinaryArchiveFile, IO<T>> body)
        => use(() => new BinaryArchiveFile(path, mode)).Bind(file => Calls.Accepted(file.Open).Bind(_ => body(file))).Bracket();

    private static IO<Unit> Written(string path, params Seq<(string Name, int Version, string Key, byte[] Bytes)> records)
        => Archived(path, BinaryArchiveMode.Write3dm, file => IO.lift(() => {
            ArchivableDictionary root = new();
            Assert.All(records, row => {
                ArchivableDictionary record = new() { Version = row.Version };
                Assert.True(record.Set(row.Key, row.Bytes) && root.Set(row.Name, record));
            });
            file.Writer.WriteDictionary(root);
        }));

    private static IO<Unit> Read(RhinoDoc doc, string path, Seq<DocumentData> data)
        => use(static () => new FileReadOptions { OpenMode = true })
            .Bind(options => Archived(path, BinaryArchiveMode.Read3dm, file => DocumentData.Read(doc, s_plugIn, file.Reader, options, data))).Bracket();

    [Fact]
    public async Task ASaveKeepsRecordsOfANewerPlugInBesideTheOnesThisOneChanged() {
        string opened = await fixtures.PathAsync("opened.bin");
        string saved = await fixtures.PathAsync("saved.bin");
        byte[] opaque = [0, 0xff, 0x80, 1];
        (Atom<int> doors, Atom<int> rooms) = (Atom(0), Atom(5));
        Seq<DocumentData> data = [Counted("Doors", doors), Counted("Rooms", rooms)];

        ArchivableDictionary kept = await RhinoHost.RunAsync(
            Written(opened, ("Rooms", 2, "Opaque", opaque), ("Later", 1, "Opaque", opaque), ("Doors", 1, "Json", "37"u8.ToArray())) >> RhinoHost.Headless(doc =>
                (from read in Read(doc, opened, data)
                 from changed in doors.SwapIO(static count => count + 4)
                 from options in use(static () => new FileWriteOptions { WriteUserData = true })
                 from written in Archived(saved, BinaryArchiveMode.Write3dm, file => DocumentData.Write(doc, s_plugIn, file.Writer, options, data))
                 from found in Archived(saved, BinaryArchiveMode.Read3dm, static file => IO.lift(file.Reader.ReadDictionary))
                 select found).Bracket()));

        Assert.Equal(5, rooms.Value);
        Assert.Equal([("Doors", 1, "Json", "3431"), ("Later", 1, "Opaque", "00FF8001"), ("Rooms", 2, "Opaque", "00FF8001")], kept.Keys.Order(StringComparer.Ordinal).Select(name => {
            ArchivableDictionary record = Assert.IsType<ArchivableDictionary>(kept[name]);
            string key = Assert.Single(record.Keys);
            return (name, record.Version, key, Convert.ToHexString(Assert.IsType<byte[]>(record[key])));
        }));
    }

    [Fact]
    public async Task ADamagedRecordIsNamedAndTheOthersAreRestored() {
        string path = await fixtures.PathAsync("damaged.bin");
        (Atom<int> doors, Atom<int> rooms) = (Atom(0), Atom(5));

        Fault<RhinoReason> fault = await Expect.FailReasonAsync(
            Written(path, ("Rooms", 1, "Json", "{"u8.ToArray()), ("Doors", 1, "Json", "37"u8.ToArray()))
                >> RhinoHost.Headless(doc => Read(doc, path, [Counted("Rooms", rooms), Counted("Doors", doors)])), RhinoReason.Unreadable);

        Assert.Equal(("Rooms", 37, 5), (fault.Subject, doors.Value, rooms.Value));
    }
}

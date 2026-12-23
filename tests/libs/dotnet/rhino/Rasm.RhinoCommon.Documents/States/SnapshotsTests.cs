using NodaTime;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.States;
using Rasm.Storage.Documents;
using Rhino;
using Rhino.FileIO;
#if !WINDOWS
using System.Buffers.Binary;
using System.Runtime.Versioning;
using LanguageExt.ClassInstances;
using System.Text.Json;
using Rasm.Storage.Files;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Storage.Serialization;
using Rhino.DocObjects.SnapShots;
#endif
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.States;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class SnapshotsTests(Fixtures fixtures) {

    // --- [ADDRESSING]

    [Fact]
    public async Task AFileCannotAcceptLiveSnapshotClientData() {
        using File3dm file = new();
        SnapshotAddress address = new(file, SnapshotName.Validated("North").ThrowIfFail());
        DocumentSet<int> client = new(Guid.NewGuid().ToString(), DictionaryCodec.Info<int>());
        await Expect.FailReasonAsync(address.Use(IO.pure(Instant.MinValue), store =>
            store.Run(client.Put(address.Name, 2))), StorageReason.Unsupported);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task PlanningRejectsAnInvalidClientOrAForeignSnapshotBeforeLookingUpEither(bool invalidClient) {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        SnapshotName name = SnapshotName.Validated("North").ThrowIfFail();
        DocumentSet<int> client = new(invalidClient ? "unassigned" : Guid.NewGuid().ToString(), DictionaryCodec.Info<int>());
        Fin<Unit> planned = await RhinoHost.RunAsync(new SnapshotAddress(doc, name).Use(IO.pure(Instant.MinValue),
            store => IO.pure(store.Check(client.Put(invalidClient ? "North" : "South", 2)))));

        Expect.FailedReason(planned, StorageReason.Invalid);
    }

#if !WINDOWS

    // --- [CLIENT_CHUNKS]

    private static SnapshotDefinition<int, Unit> PrecisionClient
        => new(Guid.NewGuid(), "Dimension precision", SnapShotsClient.DocumentCategory) {
            Document = new SnapshotRecord<RhinoDoc, int>(File3dmTypeCodes.TCODE_ANONYMOUS_CHUNK, DictionaryCodec.Json<int>("Precision", 1),
                static doc => IO.lift(() => doc.ModelDistanceDisplayPrecision),
                static (doc, precision) => IO.lift(() => { doc.ModelDistanceDisplayPrecision = precision; })),
        };

    public static TheoryData<byte[]> InvalidChunks
        => [
            new byte[sizeof(int) + sizeof(long)],
            new byte[] { 0xfe, 0xff, 0xff, 0xff, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x31 },
            new byte[] { 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0x31 },
        ];

    [Theory]
    [MemberData(nameof(InvalidChunks))]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    [SupportedOSPlatform("macos")]
    public async Task ACorruptClientHeaderCannotMasqueradeAsAnAbsentSnapshot(byte[] chunk) {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        SnapshotName name = SnapshotName.Validated("Plan").ThrowIfFail();
        SnapshotDefinition<int, Unit> client = PrecisionClient;
        DocumentSet<int> records = new(client.Client.ToString(), DictionaryCodec.Info<int>());
        Fin<Envelope<Stored<int>, Stored<EncodedBytes>>> result = await RhinoHost.RunAsync(RhinoHost.Native(
            from registered in client.Register
            from state in IO.lift(StateName.Validated(name))
            from snapshot in NamedStates.Apply(doc, [new SnapshotState(state, Some(Seq(client.Client)))])
            from changed in Commits.Commit(doc, nameof(SnapshotEdit.ClientData),
                Snapshots.Edit(doc, name, new SnapshotEdit.ClientData(client.Client, chunk)), new Redraw.Silent())
            from read in new SnapshotAddress(doc, name).Use(IO.pure(Instant.MinValue),
                store => store.Run(records.Read(name).MapFin(static entry => entry.Envelope()))).Try().Run().As()
            select read));
        Expect.FailedReason(result, StorageReason.Unreadable);
    }

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    [SupportedOSPlatform("macos")]
    public async Task ReopeningASnapshotPreservesTheClientSchemaUnixTicksAndJsonPayload() {
        FilePath path = FilePath.From(await fixtures.PathAsync("snapshot.3dm")).ThrowIfFail();
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        SnapshotName name = SnapshotName.Validated("Plan").ThrowIfFail();
        Instant saved = Instant.FromUnixTimeTicks(0x1020_3040_5060_708);
        SnapshotDefinition<int, Unit> client = PrecisionClient;
        DocumentSet<int[]> records = new(client.Client.ToString(), DictionaryCodec.Info<int[]>(), WriteVersion: 258);
        int[] revisions = [7, 11, 13];
        ReadOnlyMemory<byte> chunk = await RhinoHost.RunAsync(RhinoHost.Native(
            from registered in client.Register
            from state in IO.lift(StateName.Validated(name))
            from snapshot in NamedStates.Apply(doc, [new SnapshotState(state, Some(Seq(client.Client)))])
            from write in Commits.Commit(doc, "Revise", new SnapshotAddress(doc, name).Use(IO.pure(saved), store =>
                store.Run(records.Put(name, revisions))), new Redraw.Silent())
            from written in RhinoHost.Write(doc, path)
            from bytes in new DocumentSource.Read(path).Use(reopened => Snapshots.Data(reopened, name, client.Client))
            select bytes));

        Assert.Equal(258, BinaryPrimitives.ReadInt32LittleEndian(chunk.Span));
        Assert.Equal(saved.ToUnixTimeTicks(), BinaryPrimitives.ReadInt64LittleEndian(chunk.Span[sizeof(int)..]));
        Assert.Equal(revisions, JsonSerializer.Deserialize<int[]>(chunk.Span[(sizeof(int) + sizeof(long) + sizeof(byte))..]));
    }

    // --- [TEXTS]

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    [SupportedOSPlatform("macos")]
    public async Task OnlyAReplacementDropsOmittedKeysBesideAnExplicitDeletion(bool replaces) {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        SnapshotName name = SnapshotName.Validated("S").ThrowIfFail();
        SnapshotEdit.Texts edit = new(toHashMap<EqStringOrdinalIgnoreCase, string, Option<string>>([("A", Some("revised")), ("B", Option<string>.None)]), replaces);
        (Committed<Unit> _, HashMap<EqStringOrdinalIgnoreCase, string, string> texts) = await RhinoHost.RunAsync(TextsAfter(doc, name,
            Commits.Commit(doc, nameof(SnapshotEdit.Texts), Snapshots.Edit(doc, name, edit), new Redraw.Silent())));

        Assert.Equal(Some("revised"), texts.Find("A"));
        Assert.Equal(Option<string>.None, texts.Find("B"));
        Assert.Equal(replaces ? Option<string>.None : Some("omitted"), texts.Find("C"));
    }

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    [SupportedOSPlatform("macos")]
    public async Task AnEmptyTextIsRefusedBeforeAnyKeyOfTheEditIsWritten() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        SnapshotName name = SnapshotName.Validated("S").ThrowIfFail();
        SnapshotEdit.Texts edit = new(toHashMap<EqStringOrdinalIgnoreCase, string, Option<string>>([("A", Some("revised")), ("B", Some(""))]));
        (Fin<Unit> result, HashMap<EqStringOrdinalIgnoreCase, string, string> texts) = await RhinoHost.RunAsync(TextsAfter(doc, name,
            Snapshots.Edit(doc, name, edit).Try().Run().As()));

        Expect.FailedReason(result, RhinoReason.Unqualified);
        Assert.Equal(Some("original"), texts.Find("A"));
        Assert.Equal(Some("removed"), texts.Find("B"));
    }

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    [SupportedOSPlatform("macos")]
    public async Task ALateInvalidKeyLeavesEveryEarlierTextOfTheBatchUnwritten() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        SnapshotName name = SnapshotName.Validated("S").ThrowIfFail();
        IO<rhino_status> change = IO.lift(() => {
            unsafe {
                return Native.Sent(name, title => Native.Sent("A", key => {
                    ReadOnlySpan<rhino_text_pair> rows = [new() { key = key, value = key }, default];
                    fixed (rhino_text_pair* pairs = rows) {
                        rhino_snapshot_change edit = new() {
                            name = title,
                            kind = rhino_snapshot_change_kind.texts,
                            data = new rhino_snapshot_change_data { texts = new rhino_snapshot_texts { pairs = pairs, count = (nuint)rows.Length } },
                        };
                        return DocumentNative.rhino_snapshot_change_apply(doc.RuntimeSerialNumber, &edit);
                    }
                }));
            }
        });
        (rhino_status status, HashMap<EqStringOrdinalIgnoreCase, string, string> texts) = await RhinoHost.RunAsync(TextsAfter(doc, name, change));

        Assert.Equal(rhino_status.invalid, status);
        Assert.Equal(Some("original"), texts.Find("A"));
        Assert.Equal(Some("removed"), texts.Find("B"));
        Assert.Equal(Some("omitted"), texts.Find("C"));
    }

    private static IO<(T Result, HashMap<EqStringOrdinalIgnoreCase, string, string> Texts)> TextsAfter<T>(RhinoDoc doc, SnapshotName name, IO<T> change)
        => RhinoHost.Native(
            from state in IO.lift(StateName.Validated(name))
            from saved in NamedStates.Apply(doc, [new SnapshotState(state)])
            from seeded in Commits.Commit(doc, nameof(SnapshotEdit.Texts), Snapshots.Edit(doc, name, new SnapshotEdit.Texts(
                toHashMap<EqStringOrdinalIgnoreCase, string, Option<string>>([("A", Some("original")), ("B", Some("removed")), ("C", Some("omitted"))]))), new Redraw.Silent())
            from result in change
            from facts in Snapshots.Read(doc)
            select (result, Assert.Single(facts, row => row.Name == name).Text));
#endif
}

using NodaTime;
using Rasm.Data;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.States;
using Rhino;
using Rhino.FileIO;
#if !WINDOWS
using System.Runtime.Versioning;
using System.Text.Json;
using Rasm.Data.Files;
using Rasm.RhinoCommon.Documents.Editing;
using Rhino.DocObjects.SnapShots;
#endif
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.States;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class SnapshotsTests(Fixtures fixtures) {

    // --- [ADDRESSING]

    [Fact]
    public async Task AFileCannotAcceptLiveSnapshotClientData() {
        using File3dm file = new();
        SnapshotAddress address = new(file, SnapshotName.Validated("North").ThrowIfFail());
        StoreCodec<int> codec = DictionaryCodec.Info<int>();
        await Expect.FailReasonAsync(address.Use(IO.pure(Instant.MinValue), store =>
            store.Run(Document.Put(Guid.NewGuid().ToString(), address.Name, 2, codec))), DataReason.Unsupported);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task PlanningRejectsAnInvalidClientOrAForeignSnapshotBeforeLookingUpEither(bool invalidClient) {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        SnapshotName name = SnapshotName.Validated("North").ThrowIfFail();
        StoreCodec<int> codec = DictionaryCodec.Info<int>();
        Fin<Unit> planned = await RhinoHost.RunAsync(new SnapshotAddress(doc, name).Use(IO.pure(Instant.MinValue),
            store => IO.pure(store.Check(Document.Put(invalidClient ? "unassigned" : Guid.NewGuid().ToString(), invalidClient ? "North" : "South", 2, codec)))));

        Expect.FailedReason(planned, DataReason.Invalid);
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
        StoreCodec<int> codec = DictionaryCodec.Info<int>();
        Fin<Envelope<Stored<int>, Stored<EncodedBytes>>> result = await RhinoHost.RunAsync(RhinoHost.Native(
            from registered in client.Register
            from state in IO.lift(StateName.Validated(name))
            from snapshot in NamedStates.Apply(doc, [new SnapshotState(state, Some(Seq(client.Client)))])
            from changed in Commits.Commit(doc, nameof(SnapshotEdit.ClientData),
                Snapshots.Edit(doc, name, new SnapshotEdit.ClientData(client.Client, chunk)), new Redraw.Silent())
            from read in new SnapshotAddress(doc, name).Use(IO.pure(Instant.MinValue),
                store => store.Run(Document.Get(client.Client.ToString(), name, codec))).Try().Run().As()
            select read));
        Expect.FailedReason(result, DataReason.Unreadable);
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
        StoreCodec<int[]> codec = DictionaryCodec.Info<int[]>();
        int[] revisions = [7, 11, 13];
        ReadOnlyMemory<byte> chunk = await RhinoHost.RunAsync(RhinoHost.Native(
            from registered in client.Register
            from state in IO.lift(StateName.Validated(name))
            from snapshot in NamedStates.Apply(doc, [new SnapshotState(state, Some(Seq(client.Client)))])
            from write in Commits.Commit(doc, "Revise", new SnapshotAddress(doc, name).Use(IO.pure(saved), store =>
                store.Run(Document.Put(client.Client.ToString(), name, revisions, codec, schemaVersion: 258))), new Redraw.Silent())
            from written in RhinoHost.Write(doc, path)
            from bytes in new DocumentSource.Read(path).Use(reopened => Snapshots.Data(reopened, name, client.Client))
            select bytes));

        await using MemoryStream stream = new(chunk.ToArray());
        using BinaryReader reader = new(stream);
        Assert.Equal(258, reader.ReadInt32());
        Assert.Equal(saved.ToUnixTimeTicks(), reader.ReadInt64());
        _ = reader.ReadByte();
        Assert.Equal(revisions, await JsonSerializer.DeserializeAsync<int[]>(stream, cancellationToken: TestContext.Current.CancellationToken));
    }
#endif
}

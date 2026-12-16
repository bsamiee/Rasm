using NodaTime;
using Rasm.Data;
using Rasm.Data.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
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

namespace Rasm.RhinoCommon.Documents.Tests.Tables;

public sealed class NamedStatesTests(Fixtures fixtures) {
    [Fact]
    public async Task AFailedSecondSaveRestoresTheMembersOfAnOverwrittenNamedSelection() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        StateName name = StateName.Validated("Steel").ThrowIfFail();
        StateName other = StateName.Validated("Glass").ThrowIfFail();
        Guid missing = Guid.NewGuid();
        (Guid original, Fin<Unit> failure, Guid restored, string[] names) = await RhinoHost.RunAsync((
            from original in IO.lift(() => doc.Objects.AddPoint(Point3d.Origin))
            from replacement in IO.lift(() => doc.Objects.AddPoint(new Point3d(2, 3, 5)))
            from seeded in NamedStates.Apply(doc, [new SelectionState(name, new ObjectTarget.Ids([original]), SelectionChange.Replaced)])
            from result in NamedStates.Apply(doc, [
                new SelectionState(name, new ObjectTarget.Ids([replacement]), SelectionChange.Replaced),
                new SelectionState(other, new ObjectTarget.Ids([missing]), SelectionChange.Replaced),
            ]).Map(unit).Try().runFin.As()
            from selected in Products.Accepted(() => doc.NamedSelections.Select(name) > 0)
            select (original, result, Assert.Single(doc.Objects.GetSelectedObjects(false, false)).Id, doc.NamedSelections.Names.ToArray())).OnMainThread);

        Assert.Equal(missing, Assert.IsType<Guid>(Expect.FailedReason(failure, RhinoReason.Missing).Subject));
        Assert.Equal(original, restored);
        Assert.Equal((string)name, Assert.Single(names));
    }

    [Fact]
    public async Task AFileCannotAcceptLiveSnapshotClientData() {
        using File3dm file = new();
        SnapshotAddress address = new(file, SnapshotName.Validated("North").ThrowIfFail());
        await Expect.FailReasonAsync(address.Use(IO.pure(Instant.MinValue), static _ => unitIO), DataReason.Unsupported);
    }

    [Fact]
    public async Task AClientCannotAddressAnotherSnapshotsChunk() {
        SnapshotName name = SnapshotName.Validated("North").ThrowIfFail();
        StoreCodec<int> codec = DictionaryCodec.Info<int>();
        Fin<Unit> planned = await RhinoHost.RunAsync(RhinoHost.Headless(doc => new SnapshotAddress(doc, name).Use(IO.pure(Instant.MinValue),
            store => IO.pure(store.Check(Document.Put(Guid.NewGuid().ToString(), "South", 2, codec))))));

        Expect.FailedReason(planned, DataReason.Invalid);
    }

#if !WINDOWS
    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    [SupportedOSPlatform("macos")]
    public async Task ReopeningASnapshotPreservesTheClientSchemaUnixTicksAndJsonPayload() {
        FilePath path = FilePath.From(Path.Combine((await fixtures.TakeAsync(Fixtures.Folder)).FullName, "snapshot.3dm")).ThrowIfFail();
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        SnapshotName name = SnapshotName.Validated("Plan").ThrowIfFail();
        Instant saved = Instant.FromUnixTimeTicks(0x1020_3040_5060_708);
        SnapshotDefinition<int, Unit> client = new(Guid.NewGuid(), "Dimension precision", SnapShotsClient.DocumentCategory) {
            Document = new SnapshotRecord<RhinoDoc, int>(0x5052_4543, DictionaryCodec.Json<int>("Precision", 1),
                static doc => IO.lift(() => doc.ModelDistanceDisplayPrecision),
                static (doc, precision) => IO.lift(() => { doc.ModelDistanceDisplayPrecision = precision; })),
        };
        StoreCodec<int[]> codec = DictionaryCodec.Info<int[]>();
        int[] revisions = [7, 11, 13];
        ReadOnlyMemory<byte> chunk = await RhinoHost.RunAsync(RhinoHost.Native(
            from registered in client.Register
            from snapshot in NamedStates.Apply(doc, [new SnapshotState(StateName.Validated(name).ThrowIfFail(), Some(Seq(client.Client)))])
            from write in Commits.Commit(doc, "Revise", new SnapshotAddress(doc, name).Use(IO.pure(saved), store =>
                store.Run(Document.Put(client.Client.ToString(), name, revisions, codec, schemaVersion: 258))), new Redraw.Silent())
            from options in use(static () => new FileWriteOptions { SuppressDialogBoxes = true, WriteUserData = true })
            from written in Products.Accepted(() => doc.Write3dmFile(path, options))
            from bytes in new DocumentSource.Read(path).Use(reopened => Snapshots.Data(reopened, name, client.Client))
            select bytes));

        using MemoryStream stream = new(chunk.ToArray());
        using BinaryReader reader = new(stream);
        Assert.Equal(258, reader.ReadInt32());
        Assert.Equal(saved.ToUnixTimeTicks(), reader.ReadInt64());
        Assert.Equal(CodecKind.Json, CodecKind.Items[reader.ReadByte()]);
        Assert.Equal(revisions, JsonSerializer.Deserialize<int[]>(stream));
    }
#endif
}

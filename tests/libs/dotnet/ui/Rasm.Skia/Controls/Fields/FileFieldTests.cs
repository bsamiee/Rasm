using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Interactions;
using Rasm.Skia.Tests.Rendering;
using Rasm.Testing;
using Xunit;
using static Rasm.Testing.DrawnViews;

namespace Rasm.Skia.Tests.Controls.Fields;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class FileFieldTests(RasterFixture ui) {
    public static TheoryData<DataTransfer, SkiaReason> InvalidFileDrops
        => new() {
            { new DataTransfer.Files([]), SkiaReason.Missing },
            { new DataTransfer.Keys([[new Key.Ordinal(0u)]]), SkiaReason.Unfit },
        };

    [Theory]
    [MemberData(nameof(InvalidFileDrops), DisableDiscoveryEnumeration = true)]
    public void AFileFieldDistinguishesAnEmptyFileDropFromAnUnsupportedPayload(DataTransfer transfer, SkiaReason reason) {
        Atom<Seq<Edit<FileInfo>>> edits = Atom(Seq<Edit<FileInfo>>());
        FileField<FileInfo> field = new(new Bound<FileInfo>(new Key.Ordinal(0u), nameof(field), None, Observe(edits)) { Settable = true });
        Drop drop = Assert.Single(field.Build(ui.Context).Behavior.Drop.ToSeq());

        Expect.FailedReason(drop.Accepted(transfer, None, Placement.Inside), reason);
        Assert.Empty(edits.Value);
    }

    [Fact]
    public void RenamingAFileByItsShownNameKeepsItInItsFolder() {
        string folder = Path.Combine(Path.GetTempPath(), nameof(RenamingAFileByItsShownNameKeepsItInItsFolder));
        FileInfo original = new(Path.Combine(folder, "a.txt"));
        Atom<Seq<Edit<FileInfo>>> edits = Atom(Seq<Edit<FileInfo>>());
        FileField<FileInfo> field = new(new Bound<FileInfo>(new Key.Ordinal(0u), nameof(field), Some(original), Observe(edits)) { Settable = true });
        TextField entry = Assert.Single(Flattened(field, ui.Context).OfType<TextField>());

        _ = entry.Value.Write(EditPhase.Commit, "b.txt").Run();

        Assert.Equal(Path.Combine(folder, "b.txt"), Assert.Single(edits.Value).Change(original).ThrowIfFail().FullName);
    }
}

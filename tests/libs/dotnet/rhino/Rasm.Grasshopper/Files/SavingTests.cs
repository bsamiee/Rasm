using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Grasshopper2.Data;
using Grasshopper2.Doc;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Files;
using Rasm.Grasshopper.Tests.Components;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Storage.Files;
using Xunit;

namespace Rasm.Grasshopper.Tests.Files;

// --- [TESTS] ---------------------------------------------------------------------------

[Collection(typeof(Grasshopper2PlugIn))]
public sealed class SavingTests(Fixtures fixtures) {
    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public async Task ASaveThatFailsHalfwayKeepsTheLastGoodFileAndTheUnsavedEdit() {
        FilePath path = FilePath.From(await fixtures.PathAsync("facade.ghz")).ThrowIfFail();
        (Fin<Unit> failed, byte[] before, byte[] after, bool modified) = await RhinoHost.RunAsync((
            from graph in Definition.With<Subtraction>(Garden.TreeFromList([11d]), Garden.TreeFromList([7d]))
            from first in graph.Document.Save(path, new Saving { Contents = FileContents.Objects })
            from good in IO.lift(() => File.ReadAllBytes(path.To()))
            from edited in graph.Document.Edit(("Change", "Stock"), DocumentEdit.SetData(graph.Component.Parameters.Input(0), Garden.TreeFromList([23d])))
            from second in graph.Document.Save(path, new Saving {
                Contents = FileContents.Objects,
                Sidecars = Some<Action<GrasshopperIO.DataBase.Archive>>(static _ => throw new IOException("The disk is full")),
            }).Try().Run().As()
            select (second, good, File.ReadAllBytes(path.To()), graph.Document.Modified)).Bracket());

        Assert.Equal(path, Expect.FailedReason(failed, RhinoReason.Unwritable).Subject);
        Assert.Equal(before, after);
        Assert.True(modified);
        Assert.Equal([path.To()], Directory.GetFiles(path.Folder.To()));
    }

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public async Task AnEditMadeWhileTheFileIsWrittenStaysUnsaved() {
        FilePath path = FilePath.From(await fixtures.PathAsync("roof.ghz")).ThrowIfFail();
        (bool quiet, bool edited, string note) = await RhinoHost.RunAsync((
            from graph in Definition.With<Subtraction>(Garden.TreeFromList([3d]), Garden.TreeFromList([1d]))
            from first in graph.Document.Save(path, new Saving { Contents = FileContents.Objects })
            let settled = graph.Document.Modified
            from second in graph.Document.Save(path, new Saving {
                Contents = FileContents.Objects,
                Sidecars = Some<Action<GrasshopperIO.DataBase.Archive>>(archive => {
                    archive.AddText("Studio.txt", "Issue C");
                    graph.Document.Modify();
                }),
            })
            from archive in GrasshopperIO.DataBase.Archive.Load(path)
            select (settled, graph.Document.Modified, archive.GetText("Studio.txt"))).Bracket().OnMainThread);
        Assert.Equal((false, true, "Issue C"), (quiet, edited, note));
    }

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public async Task ABackupHoldsTheReplacedFileBesideTheNewOne() {
        FilePath path = FilePath.From(await fixtures.PathAsync("tower.ghz")).ThrowIfFail();
        byte[] replaced = await RhinoHost.RunAsync((
            from graph in Definition.With<Subtraction>(Garden.TreeFromList([8d]), Garden.TreeFromList([5d]))
            from first in graph.Document.SaveCopy(path, new Saving { Contents = FileContents.Objects })
            from kept in IO.lift(() => File.ReadAllBytes(path.To()))
            from edited in graph.Document.Edit(("Change", "Stock"), DocumentEdit.SetData(graph.Component.Parameters.Input(0), Garden.TreeFromList([80d])))
            from second in graph.Document.SaveCopy(path, new Saving { Contents = FileContents.Objects, Backup = BackupMethod.SameFolder, Stamp = Some("yyyy") })
            select kept).Bracket());
        string backup = Assert.Single(Directory.GetFiles(path.Folder.To()), file => file.EndsWith(DocumentIO.G2BackupExtension, StringComparison.Ordinal));
        Assert.Equal(replaced, await File.ReadAllBytesAsync(backup, TestContext.Current.CancellationToken));
        Assert.NotEqual(replaced, await File.ReadAllBytesAsync(path.To(), TestContext.Current.CancellationToken));
    }
}

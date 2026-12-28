using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Eto.Drawing;
using Grasshopper2.Components.Standard;
using Grasshopper2.Data;
using Grasshopper2.Doc;
using Grasshopper2.Framework;
using Grasshopper2.Parameters.Special;
using Grasshopper2.Parameters.Standard;
using Grasshopper2.SpecialObjects;
using GrasshopperIO.DataBase;
using Rasm.Grasshopper.Files;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Storage.Files;
using Xunit;

namespace Rasm.Grasshopper.Tests.Files;

// --- [TESTS] ---------------------------------------------------------------------------

[Collection(typeof(Grasshopper2PlugIn))]
public sealed class SummaryTests(Fixtures fixtures) {
    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public async Task AFolderListsPluginsAndMissingImagesInsideClustersAndReportsADamagedFileOnItsOwnRow() {
        FilePath complete = FilePath.From(await fixtures.PathAsync("a.ghz")).ThrowIfFail();
        FilePath damaged = complete.Folder[NamePart.Create("b"), FileExtension.Create(DocumentIO.G2ZipExtension)];
        FilePath present = complete.Folder[NamePart.Create("brick"), FileExtension.Create(".png")];
        FilePath absent = complete.Folder[NamePart.Create("slate"), FileExtension.Create(".png")];
        await File.WriteAllBytesAsync(present.To(), [1], TestContext.Current.CancellationToken);
        await File.WriteAllTextAsync(damaged.To(), "not an archive", TestContext.Current.CancellationToken);
        PluginRequirement ghost = new(Guid.NewGuid(), "Weaver", new Version(3, 2), core: false, [Guid.NewGuid()]);

        (Guid sampler, Guid reader, Guid scribble, Plugin owner, Seq<(FilePath File, Fin<DefinitionSummary> Summary)> rows) = await RhinoHost.RunAsync((
            from inner in GrasshopperHost.Inert
            from outer in GrasshopperHost.Inert
            from placed in IO.lift(() => {
                ImageSamplerObject image = new() { ImageUri = absent.To() };
                TextParameter file = new() { Flavour = TextFlavour.OpenFile, PersistentDataWeak = Garden.TreeFromList([present.To()]) };
                ScribbleObject note = new("Ask the mason");
                Assert.True(inner.Objects.Add(image, PointF.Empty));
                Assert.True(inner.Objects.Add(file, new PointF(200, 0)));
                Assert.True(inner.Objects.Add(note, new PointF(0, 200)));
                Assert.True(outer.Objects.Add(new Cluster { InnerDocument = inner }, PointF.Empty));
                Archive archive = new(complete.To());
                Node root = Node.Create(nameof(Document));
                outer.Store(root, FileContents.Objects);
                archive.AddRoot("Document.root", root);
                new PluginRequirements([ghost]).Write(archive);
                archive.Write(complete.To());
                return (image, file, note);
            })
            from listed in DefinitionSummary.List(complete.Folder)
            select (placed.image.InstanceId, placed.file.InstanceId, placed.note.InstanceId, PluginServer.FindPluginForObject(placed.image), listed)).Bracket().OnMainThread);

        Assert.Equal([complete, damaged], rows.Map(static row => row.File));
        Assert.Equal(damaged, Expect.FailedReason(rows[1].Summary, RhinoReason.Unreadable).Subject);
        DefinitionSummary summary = rows[0].Summary.ThrowIfFail();
        Assert.Equal(ghost.Id, Assert.Single(summary.Requirements.Missing).Id);
        Assert.Contains(summary.Requirements.All, requirement => requirement.Id == owner.Id && requirement.IsLoaded);
        Assert.Equal((scribble, "Ask the mason"), Assert.Single(summary.Scribbles));
        Assert.Equal(
            [new ReferencedFile(sampler, absent.To(), None), new ReferencedFile(reader, present.To(), Some(present))],
            summary.Files);
    }

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public async Task ACorruptEntryFailsTheSummaryInPlaceOfReadingAsAnEmptyDefinition() {
        FilePath path = FilePath.From(await fixtures.PathAsync("c.ghz")).ThrowIfFail();
        Archive archive = new(path.To());
        archive.AddText("Notes.txt", new string('n', 512));
        archive.Write(path.To());
        byte[] bytes = await File.ReadAllBytesAsync(path.To(), TestContext.Current.CancellationToken);
        int entry = bytes.AsSpan().IndexOf("Notes.txt"u8) + "Notes.txt"u8.Length;
        bytes.AsSpan(entry, 4).Fill(byte.MaxValue);
        await File.WriteAllBytesAsync(path.To(), bytes, TestContext.Current.CancellationToken);
        Fin<DefinitionSummary> read = await RhinoHost.RunSafeAsync(DefinitionSummary.Read(path));
        Assert.Equal(path.To(), Expect.FailedReason(read, RhinoReason.Unreadable).Subject);
    }
}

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
using Rasm.RhinoCommon;
using Rasm.Storage.Files;
using Xunit;

namespace Rasm.Grasshopper.Tests.Files;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class SummaryTests(Fixtures fixtures) {
    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public async Task AFolderListsPluginsAndMissingImagesInsideClustersAndReportsADamagedFileOnItsOwnRow() {
        FilePath complete = await fixtures.FileAsync("a.ghz");
        FilePath damaged = complete.Folder[NamePart.Create("b"), FileExtension.Create(DocumentIO.G2ZipExtension)];
        FilePath present = complete.Folder[NamePart.Create("brick"), FileExtension.Create(".png")];
        FilePath absent = complete.Folder[NamePart.Create("slate"), FileExtension.Create(".png")];
        await File.WriteAllBytesAsync(present.To(), [1], TestContext.Current.CancellationToken);
        Archive notes = new(damaged.To());
        notes.AddText("Notes.txt", new string('n', 512));
        notes.Write(damaged.To());
        byte[] bytes = await File.ReadAllBytesAsync(damaged.To(), TestContext.Current.CancellationToken);
        bytes.AsSpan(bytes.AsSpan().IndexOf("Notes.txt"u8) + "Notes.txt"u8.Length, 4).Fill(byte.MaxValue);
        await File.WriteAllBytesAsync(damaged.To(), bytes, TestContext.Current.CancellationToken);
        PluginRequirement ghost = new(Guid.NewGuid(), "Weaver", new(3, 2, 0, 0), core: false, [Guid.NewGuid()]);

        await RhinoHost.RunOnMainThreadAsync(
            from inner in GrasshopperHost.Inert
            from outer in GrasshopperHost.Inert
            let image = new ImageSamplerObject { ImageUri = absent.To() }
            let text = new TextParameter { Flavour = TextFlavour.OpenFile, PersistentDataWeak = Garden.TreeFromList([present.To()]) }
            let note = new ScribbleObject("Ask the mason")
            from written in IO.lift(() => {
                Assert.All(Seq<IDocumentObject>(image, text, note), item => Assert.True(inner.Objects.Add(item, PointF.Empty)));
                Assert.True(outer.Objects.Add(new Cluster { InnerDocument = inner }, PointF.Empty));
                Archive archive = new(complete.To());
                Node root = Node.Create(nameof(Document));
                outer.Store(root, FileContents.Objects);
                archive.AddRoot("Document.root", root);
                new PluginRequirements([ghost]).Write(archive);
                archive.Write(complete.To());
            })
            from rows in DefinitionSummary.List(complete.Folder)
            from observed in IO.lift(() => {
                Assert.Equal([complete, damaged], rows.Map(static row => row.File));
                Assert.Equal(damaged.To(), Expect.FailedReason(rows[1].Summary, RhinoReason.Unreadable).Subject);
                DefinitionSummary summary = rows[0].Summary.ThrowIfFail();
                PluginRequirement missing = Assert.Single(summary.Requirements.Missing);
                Assert.Equal((ghost.Id, ghost.Version), (missing.Id, missing.Version));
                Assert.Contains(summary.Requirements.All, requirement => requirement.IsLoaded && requirement.Id == PluginServer.FindPluginForObject(image).Id);
                Assert.Equal((note.InstanceId, "Ask the mason"), Assert.Single(summary.Scribbles));
                Assert.Equal(
                    [new ReferencedFile(image.InstanceId, absent.To(), None), new ReferencedFile(text.InstanceId, present.To(), Some(present))], summary.Files);
            })
            select unit);
    }
}

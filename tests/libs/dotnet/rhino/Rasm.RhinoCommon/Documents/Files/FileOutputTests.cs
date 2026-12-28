using Rasm.RhinoCommon.Documents.Files;
using Rasm.Storage.Files;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Documents.Files;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class FileOutputTests(Fixtures fixtures) {
    [Fact]
    public async Task AnOutputFolderIsCreatedOnlyOnceEverySheetHasANameOfItsOwn() {
        FolderPath folder = FolderPath.From(await fixtures.PathAsync("sheets")).ThrowIfFail();
        FileOutput output = new(new OutputFolder.Absolute(folder), new Stem.Literal(NamePart.Create("section")));
        FileOutput named = output with { Stem = new Stem.DocumentName() };
        OutputName north = new([], new OutputVersioning.Unversioned(), [NamePart.Create("North")], None, FileExtension.Create(".pdf"));

        await Expect.FailReasonAsync(RhinoHost.Headless(doc => output.Resolve(doc, [north, north with { Parts = [NamePart.Create("NORTH")] }])), StorageReason.Invalid);
        Fault<RhinoReason> untitled = await Expect.FailReasonAsync(RhinoHost.Headless(doc => named.Resolve(doc, [north])), RhinoReason.Missing);
        Assert.Equal(named.Stem, untitled.Subject);
        Assert.False(Directory.Exists(folder.To()));

        OutputName south = north with { Parts = [NamePart.Create("South")] };
        Seq<(OutputName Name, FilePath Path)> resolved = await RhinoHost.RunAsync(RhinoHost.Headless(doc => output.Resolve(doc, [north, south])));
        Assert.Equal([north, south], resolved.Map(static row => row.Name));
        Assert.True(Directory.Exists(folder.To()));
    }
}

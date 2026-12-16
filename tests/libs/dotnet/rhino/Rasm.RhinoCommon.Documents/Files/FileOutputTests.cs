using Rasm.Data;
using Rasm.Data.Files;
using Rasm.RhinoCommon.Documents.Files;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Files;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class FileOutputTests(Fixtures fixtures) {
    [Fact]
    public async Task CollidingSheetNamesFailBeforeTheOutputFolderIsCreated() {
        FolderPath folder = FolderPath.Create(await fixtures.PathAsync("sheets"));
        FileOutput output = new(new OutputFolder.Absolute(folder), new Stem.Literal(NamePart.Create("section")));
        OutputName north = new([], new OutputVersioning.Unversioned(), [NamePart.Create("North")], None, FileExtension.Create(".pdf"));

        await Expect.FailReasonAsync(RhinoHost.Headless(doc => output.Resolve(doc, [north, north with { Parts = [NamePart.Create("NORTH")] }])), DataReason.Invalid);

        Assert.False(Directory.Exists(folder.To()));
    }

    [Fact]
    public async Task AnUntitledDocumentCannotSupplyAnImplicitStemEvenWithAnAbsoluteDestination() {
        FolderPath folder = FolderPath.Create(await fixtures.PathAsync("details"));
        FileOutput output = new(new OutputFolder.Absolute(folder), new Stem.DocumentName());
        OutputName detail = new([], new OutputVersioning.Unversioned(), [], None, FileExtension.Create(".svg"));

        Fault<RhinoReason> failure = await Expect.FailReasonAsync(RhinoHost.Headless(doc => output.Resolve(doc, [detail])), RhinoReason.Missing);

        Assert.Equal(output.Stem, failure.Subject);
        Assert.False(Directory.Exists(folder.To()));
    }
}

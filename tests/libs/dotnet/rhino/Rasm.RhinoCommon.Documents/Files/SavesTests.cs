using Rasm.Data.Files;
using Rasm.RhinoCommon.Documents.Files;
using Rhino.FileIO;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Files;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class SavesTests(Fixtures fixtures) {
    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task AnExplicitTextureSettingStillAllowsSaveAsToChangeTheDocumentsSaveTarget(bool textures) {
        FilePath path = FilePath.From(await fixtures.PathAsync("revision.3dm")).ThrowIfFail();
        (Guid added, string target) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from point in IO.lift(() => doc.Objects.AddPoint(Point3d.Origin))
            from first in Exchange.Write(doc, new WriteTarget.SaveAs(path), ModelFormat.Default with { Textures = Some(textures) })
            select (point, doc.Path)));

        using File3dm saved = Assert.IsType<File3dm>(File3dm.Read(path));
        Assert.Equal((added, textures), (Assert.Single(saved.Objects).Id, saved.Settings.SaveTextureBitmapsInFile));
        Assert.Equal(path, FilePath.From(target).ThrowIfFail());
    }

    [Fact]
    public async Task SavingAnOlderTemplateDoesNotMakeItTheDocumentsSaveTarget() {
        const int templateVersion = 7;
        FilePath path = FilePath.Create(await fixtures.PathAsync("template.3dm"));

        (string? previous, string? current) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from added in IO.lift(() => doc.Objects.AddPoint(Point3d.Origin))
            let previous = doc.Path
            from saved in Exchange.Write(doc, new WriteTarget.Template(path), ModelFormat.Default with { Version = Some(templateVersion) })
            select (previous, doc.Path)));

        Assert.Equal(previous, current);
        Assert.Equal(10 * templateVersion, File3dm.ReadArchiveVersion(path));
    }
}

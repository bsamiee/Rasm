#if !WINDOWS
using System.Runtime.Versioning;
using Rhino.FileIO;
#endif
using Rasm.Storage.Files;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Files;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class DocumentSaveTests(Fixtures fixtures) {
#if !WINDOWS
    [Theory]
    [InlineData(HostSetting.Disabled, false)]
    [InlineData(HostSetting.Enabled, true)]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    [SupportedOSPlatform("macos")]
    public async Task SaveAsEmbedsAnExternalPictureOnlyWhenTheWriterIncludesTextures(HostSetting textures, bool embedded) {
        string texture = await fixtures.PathAsync("finish.png");
        using System.Drawing.Bitmap image = new(2, 3);
        image.Save(texture, System.Drawing.Imaging.ImageFormat.Png);
        FilePath path = FilePath.From(await fixtures.PathAsync("revision.3dm")).ThrowIfFail();
        (Guid added, string target) = await RhinoHost.RunAsync(RhinoHost.Bound(RhinoHost.Headless(doc =>
            from picture in IO.lift(() => doc.Objects.AddPictureFrame(Plane.WorldXY, texture, asMesh: false,
                image.Width, image.Height, selfIllumination: false, embedBitmap: false))
            from written in doc.Write([new DocumentFile(path, ModelFormat.Default with { Textures = textures }) { UpdateDocumentPath = true }])
            select (picture, doc.Path))));

        using File3dm saved = Assert.IsType<File3dm>(File3dm.Read(path));
        Assert.Equal(added, Assert.Single(saved.Objects).Id);
        Assert.Equal(embedded, saved.EmbeddedFiles.Any(file => string.Equals(Path.GetFileName(file.Filename), Path.GetFileName(texture), StringComparison.Ordinal)));
        Assert.Equal(path, FilePath.From(target).ThrowIfFail());
    }
#endif

    [Theory]
    [InlineData(HostSetting.Disabled)]
    [InlineData(HostSetting.Enabled)]
    public async Task AStatedTextureSettingWithoutTheNativeWriterIsRefusedBeforeAnythingIsWritten(HostSetting textures) {
        FilePath path = FilePath.From(await fixtures.PathAsync("unwritten.3dm")).ThrowIfFail();
        Fin<Seq<DocumentSave>> result = await RhinoHost.RunSafeAsync(RhinoHost.Headless(doc =>
            IO.lift(() => doc.Objects.AddPoint(Point3d.Origin))
                .Bind(_ => doc.Write([new DocumentFile(path, ModelFormat.Default with { Textures = textures }) { UpdateDocumentPath = true }]))));

        _ = Expect.FailedReason(result, RhinoReason.Unavailable);
        Assert.False(File.Exists(path));
    }
}

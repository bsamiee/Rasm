using System.Diagnostics;
using System.Globalization;
using System.Text.Json;
using Rasm.RhinoCommon.Host;
using Xunit;

namespace Darkroom.Installed.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

[Trait("Category", "E2E")]
public sealed class InstalledTests(ITestOutputHelper output) {

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public void ScratchProfileCopiesOnlyLicenseFilesForTheSelectedRelease(bool registered) {
        DirectoryInfo root = Directory.CreateTempSubdirectory("rhino-profile-");
        try {
            DirectoryInfo source = root.CreateSubdirectory("owner");
            DirectoryInfo scratch = root.CreateSubdirectory("scratch");
            const string Registration = "McNeel/RegInfo.json";
            const string License = "McNeel/Rhinoceros/9.0/License Manager/Licenses/.lease";
            (string Path, string Contents)[] expected = registered
                ? [(Registration, "registered"), (License, "lease"), ("McNeel/Rhinoceros/9.0/keypairs/pair.xml", "keypair")]
                : [(License, "lease")];
            LanguageExt.List.iter(expected, entry => Write(source, entry.Path, entry.Contents));
            _ = registered ? null : Write(source, Registration + "/unexpected", "unrelated");
            _ = Write(source, "McNeel/Rhinoceros/8.0/License Manager/Licenses/stale", "previous release");
            _ = Write(source, "McNeel/Rhinoceros/9.0/settings/preferences.xml", "interactive preferences");
            DirectoryInfo outside = root.CreateSubdirectory("outside");
            string privateFile = Write(outside, "private", "outside Rhino");
            _ = File.CreateSymbolicLink(Path.Join(source.FullName, "McNeel/Rhinoceros/9.0/License Manager/linked-file"), privateFile);
            _ = Directory.CreateSymbolicLink(Path.Join(source.FullName, registered
                ? "McNeel/Rhinoceros/9.0/keypairs/linked-directory"
                : "McNeel/Rhinoceros/9.0/keypairs"), outside.FullName);

            RhinoProfile.Seed(scratch, 9, source);
            Assert.Equal(expected, Snapshot(scratch));

            DirectoryInfo occupied = root.CreateSubdirectory("occupied");
            _ = Write(occupied, License, "existing lease");
            _ = Assert.Throws<IOException>(() => RhinoProfile.Seed(occupied, 9, source));
            Assert.Equal([(License, "existing lease")], Snapshot(occupied));
            Assert.Single(occupied.EnumerateFileSystemInfos());

            static string Write(DirectoryInfo directory, string relative, string contents) {
                string path = Path.Join(directory.FullName, relative);
                _ = Directory.CreateDirectory(Path.GetDirectoryName(path)!);
                File.WriteAllText(path, contents);
                return path;
            }

            static IEnumerable<(string Path, string Contents)> Snapshot(DirectoryInfo directory)
                => directory.EnumerateFiles("*", SearchOption.AllDirectories)
                    .Select(file => (Path: Path.GetRelativePath(directory.FullName, file.FullName), Contents: File.ReadAllText(file.FullName)))
                    .OrderBy(static entry => entry.Path, StringComparer.Ordinal);
        } finally {
            root.Delete(recursive: true);
        }
    }

    // --- [QUEUE_AND_REPLAY]

    [Fact]
    public async Task AnimatedQueueExportsReplayableFramePlanAndPreservesLinearBeauty() {
        CancellationToken cancellation = TestContext.Current.CancellationToken;
        using Desktop desktop = new();
        string[] phases = ["0.125", "0.375", "0.625", "0.875", "0.125"];

        output.WriteLine(await desktop.RenderAsync("animated", job: null, cancellation));
        (string job, string copy) = VerifyExport(desktop.Root);
        string before = Desktop.Digest(copy);
        string[] images = await VerifyFramesAsync(desktop.Root, "animated", "animated", phases, cancellation);

        string local = Directory.CreateDirectory(Path.Combine(desktop.Root, "local")).FullName;
        toSeq(images).Iter(path => File.Move(path, Path.Combine(local, Path.GetFileName(path))));

        output.WriteLine(await desktop.RenderAsync("job", job, cancellation));
        Assert.Equal(before, Desktop.Digest(copy));
        string[] replayed = await VerifyFramesAsync(desktop.Root, "animated", "job", phases, cancellation);
        Assert.Equal(images.Order(StringComparer.Ordinal), replayed.Order(StringComparer.Ordinal), StringComparer.Ordinal);
    }

    [Fact]
    public async Task FrozenQueueRetainsPhaseAndPreservesLinearBeauty() {
        using Desktop desktop = new();

        output.WriteLine(await desktop.RenderAsync("frozen", job: null, TestContext.Current.CancellationToken));
        await VerifyFramesAsync(desktop.Root, "frozen", "frozen", [.. Enumerable.Repeat("0.125", Scene.FrameCount)], TestContext.Current.CancellationToken);
    }

    // --- [ORACLES]

    private async Task<string[]> VerifyFramesAsync(string root, string scene, string mode, string[] phases, CancellationToken cancellation) {
        string[] images = [.. Directory.EnumerateFiles(root).Where(static path => Path.GetExtension(path) is ".png" or ".exr")];
        Assert.Equal(phases.Length * 2, images.Length);
        ProcessStartInfo probe = Desktop.StartInfo("uv", [
            "run", "--isolated", "--locked", "--only-group", "media", "python", "-E",
            Path.Combine(AppContext.BaseDirectory, "rendered_frames.py"), "--artifacts", Desktop.FrameArtifacts,
            .. phases.SelectMany((phase, frame) => new[] {
                "--frame", Image(frame, ".png"), Image(frame, ".exr"),
                Path.Combine(root, string.Create(CultureInfo.InvariantCulture, $"{mode}.{frame}.rgba")), phase,
            }),
        ], Desktop.Workspace);
        output.WriteLine(await Desktop.CheckedAsync(probe, cancellation));
        return images;

        string Image(int frame, string extension)
            => Assert.Single(images, path =>
            Path.GetFileName(path).StartsWith(scene + "_", StringComparison.Ordinal) && path.EndsWith(extension, StringComparison.Ordinal)
            && int.TryParse(Path.GetFileNameWithoutExtension(path).Split('.')[^1], NumberStyles.None, CultureInfo.InvariantCulture, out int number) && frame == number);
    }

    private static (string Job, string Copy) VerifyExport(string root) {
        string job = Assert.Single(Directory.GetFiles(Path.Combine(root, "jobs"), "*.json", SearchOption.AllDirectories),
            static path => !Path.GetFileNameWithoutExtension(path).Contains("schema", StringComparison.OrdinalIgnoreCase));
        using JsonDocument document = JsonDocument.Parse(File.ReadAllText(job));
        JsonElement record = document.RootElement;
        string copy = Assert.IsType<string>(record.GetProperty("Model").GetString());
        Assert.True(File.Exists(copy), $"Exported scene absent at {copy}");
        string canonical = Scene.Canonical(job);
        string model = Scene.Canonical(copy);
        Assert.Equal(Path.GetDirectoryName(canonical), Path.GetDirectoryName(model));
        _ = Assert.Single(record.GetProperty("Entries").EnumerateArray());
        return (canonical, model);
    }
}

using Rasm.RhinoCommon.Host;
using Rasm.Testing;
using Xunit;

namespace Darkroom.Installed.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

[Trait("Category", "E2E")]
public sealed class InstalledTests(ITestOutputHelper output) {
    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public void ScratchProfileCopiesOnlyLicenseFilesForTheSelectedRelease(bool registered) {
        using TemporaryFolder profile = new("rhino-profile-");
        DirectoryInfo source = profile.Root.CreateSubdirectory("owner");
        DirectoryInfo scratch = profile.Root.CreateSubdirectory("scratch");
        const string Registration = "McNeel/RegInfo.json";
        const string License = "McNeel/Rhinoceros/9.0/License Manager/Licenses/.lease";
        (string Path, string Contents)[] expected = registered
            ? [(Registration, "registered"), (License, "lease"), ("McNeel/Rhinoceros/9.0/keypairs/pair.xml", "keypair")]
            : [(License, "lease")];
        LanguageExt.List.iter(expected, entry => Write(source, entry.Path, entry.Contents));
        _ = registered ? null : Write(source, Registration + "/unexpected", "unrelated");
        _ = Write(source, "McNeel/Rhinoceros/8.0/License Manager/Licenses/stale", "previous release");
        _ = Write(source, "McNeel/Rhinoceros/9.0/settings/preferences.xml", "interactive preferences");
        DirectoryInfo outside = profile.Root.CreateSubdirectory("outside");
        string privateFile = Write(outside, "private", "outside Rhino");
        _ = File.CreateSymbolicLink(Path.Join(source.FullName, "McNeel/Rhinoceros/9.0/License Manager/linked-file"), privateFile);
        _ = Directory.CreateSymbolicLink(Path.Join(source.FullName, registered
            ? "McNeel/Rhinoceros/9.0/keypairs/linked-directory"
            : "McNeel/Rhinoceros/9.0/keypairs"), outside.FullName);

        RhinoProfile.Seed(scratch, 9, source);
        Assert.Equal(expected, Snapshot(scratch));

        static string Write(DirectoryInfo directory, string relative, string contents) {
            string path = Path.Join(directory.FullName, relative);
            _ = Directory.CreateDirectory(Path.GetDirectoryName(path)!);
            File.WriteAllText(path, contents);
            return path;
        }

        static (string Path, string Contents)[] Snapshot(DirectoryInfo directory)
            => [.. directory.EnumerateFiles("*", SearchOption.AllDirectories)
                .OrderBy(static file => file.FullName, StringComparer.Ordinal)
                .Select(file => (Path.GetRelativePath(directory.FullName, file.FullName), File.ReadAllText(file.FullName)))];
    }

    [Fact]
    public async Task AnAnimatedQueueFolderRendersAgainOnAnotherMacWithoutTheSceneAndPreservesLinearBeauty() {
        using TemporaryFolder scratch = new("darkroom-");
        Desktop desktop = new(scratch.Root, output);
        string[] phases = ["0.125", "0.375", "0.625", "0.875", "0.125"];

        string[] images = await desktop.RenderAsync(RenderPass.Animated, phases);
        System.Array.ForEach(images, File.Delete);
        File.Delete(Path.Combine(scratch.Root.FullName, RenderPass.Animated.Mode + ".3dm"));

        string[] replayed = await desktop.RenderAsync(RenderPass.Job, phases);
        Assert.Equal(images, replayed, StringComparer.Ordinal);
    }

    [Fact]
    public async Task FrozenQueueRetainsPhaseAndPreservesLinearBeauty() {
        using TemporaryFolder scratch = new("darkroom-");
        Desktop desktop = new(scratch.Root, output);
        await desktop.RenderAsync(RenderPass.Frozen, [.. Enumerable.Repeat("0.125", Scene.FrameCount)]);
    }
}

using Microsoft.Extensions.Configuration;
using Rasm.Testing;
using Xunit;

namespace Rasm.Telemetry.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class FoldersTests(Fixtures fixtures) {
    [Fact]
    public void ARelativeOutputRootIsReportedOnceAndCannotRedirectAnyMediaToTheWorkingDirectory() {
        const string Name = "plot-host";
        using ConfigurationManager settings = new() { ["OUTPUT_DIR"] = "../exports" };

        SettingRejection rejection = Assert.Single(LogSettings.Read(settings, Name, []).Rejected);
        Func<UserFolder, string> resolve = UserFolder.Read(settings, Name).Path;

        Assert.Equal(("PLOT_HOST_OUTPUT_DIR", "../exports"), (rejection.Setting, rejection.Value));
        Assert.All(Seq(UserFolder.Image, UserFolder.Audio, UserFolder.Video, UserFolder.Log), folder => {
            string path = resolve(folder);

            Assert.True(Path.IsPathFullyQualified(path), path);
            Assert.Contains(Name, path.Split(Path.DirectorySeparatorChar), StringComparer.Ordinal);
        });
    }

    [Fact]
    public async Task ResolvedExposesTheSettingNameAndReturnsRejectionsOnlyForRelativeOverrides() {
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        string state = OperatingSystem.IsWindows() ? "LOCALAPPDATA" : "XDG_STATE_HOME";
        using ConfigurationManager valid = new() { ["OUTPUT_DIR"] = folder.FullName, [state] = folder.FullName };
        using ConfigurationManager relative = new() { ["CACHE_DIR"] = "relative-cache" };

        Assert.Equal("OUTPUT_DIR", UserFolder.Image.Setting);
        Assert.Equal("CACHE_DIR", UserFolder.Cache.Setting);

        (Func<UserFolder, string> resolve, Seq<SettingRejection> rejected) = UserFolder.Read(valid, "plot");
        valid["OUTPUT_DIR"] = Path.Join(folder.FullName, "next");
        valid[state] = valid["OUTPUT_DIR"];
        (string imagePath, Option<SettingRejection> imageRejection) = UserFolder.Image.Resolved(valid, "plot");
        (string cachePath, Option<SettingRejection> cacheRejection) = UserFolder.Cache.Resolved(relative, "plot");

        Assert.Empty(rejected);
        if (OperatingSystem.IsLinux() || OperatingSystem.IsWindows())
            Assert.Equal(Path.Join(folder.FullName, "plot"), resolve(UserFolder.State));
        Assert.Equal(Path.Join(folder.FullName, "image"), resolve(UserFolder.Image));
        Assert.Equal(Path.Join(folder.FullName, "next", "image"), imagePath);
        Assert.Equal(None, imageRejection);
        Assert.True(Path.IsPathFullyQualified(cachePath), cachePath);
        Assert.Equal(Some(new SettingRejection("CACHE_DIR", "relative-cache", "a fully qualified folder path")), cacheRejection);
    }
}

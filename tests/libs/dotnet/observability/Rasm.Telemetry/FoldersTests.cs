using Microsoft.Extensions.Configuration;
using Xunit;

namespace Rasm.Telemetry.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class FoldersTests {
    [Fact]
    public void ARelativeOutputRootIsReportedOnceAndCannotRedirectAnyMediaToTheWorkingDirectory() {
        using ConfigurationManager settings = new() { ["OUTPUT_DIR"] = "../exports" };

        SettingRejection rejection = Assert.Single(LogSettings.Read(settings, "plot-host", []).Rejected);

        Assert.Equal(("PLOT_HOST_OUTPUT_DIR", "../exports"), (rejection.Setting, rejection.Value));
        Assert.All(Seq(UserFolder.Image, UserFolder.Audio, UserFolder.Video, UserFolder.Log), folder => {
            string path = folder.Of(settings, "plot-host");

            Assert.True(Path.IsPathFullyQualified(path), path);
            Assert.Contains("plot-host", path.Split(Path.DirectorySeparatorChar), StringComparer.Ordinal);
        });
    }

    [Fact]
    public void ResolvedExposesTheSettingNameAndReturnsRejectionsOnlyForRelativeOverrides() {
        string qualified = Path.Join(Path.GetTempPath(), "rasm-folders-test");
        using ConfigurationManager valid = new() { ["OUTPUT_DIR"] = qualified };
        using ConfigurationManager relative = new() { ["CACHE_DIR"] = "relative-cache" };

        Assert.Equal("OUTPUT_DIR", UserFolder.Image.Setting);
        Assert.Equal("CACHE_DIR", UserFolder.Cache.Setting);

        (string imagePath, Option<SettingRejection> imageRejection) = UserFolder.Image.Resolved(valid, "plot");
        Assert.Equal(Path.Join(qualified, "image"), imagePath);
        Assert.Equal(None, imageRejection);

        (string cachePath, Option<SettingRejection> cacheRejection) = UserFolder.Cache.Resolved(relative, "plot");
        Assert.True(Path.IsPathFullyQualified(cachePath), cachePath);
        Assert.Equal(Some(new SettingRejection("CACHE_DIR", "relative-cache", "a fully qualified folder path")), cacheRejection);
    }
}

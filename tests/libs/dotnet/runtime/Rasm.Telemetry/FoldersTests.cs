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
}

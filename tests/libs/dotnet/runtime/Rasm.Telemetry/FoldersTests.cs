using System.Collections.Generic;
using Microsoft.Extensions.Configuration;
using Xunit;

namespace Rasm.Telemetry.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

[Collection(nameof(OpenTelemetryGlobals))]
public sealed class FoldersTests {

    // --- [QUALIFIED_OVERRIDES]

    [Fact]
    public void QualifiedSettingsRouteEachOutputAndDirectFolderDeterministically() {
        string root = Path.Join(Path.GetTempPath(), "rasm-folders-root");
        string cache = Path.Join(Path.GetTempPath(), "rasm-folders-cache");
        string state = Path.Join(Path.GetTempPath(), "rasm-folders-state");
        string runtime = Path.Join(Path.GetTempPath(), "rasm-folders-runtime");
        IConfiguration config = Configuration([
            ("OUTPUT_DIR", root),
            ("CACHE_DIR", cache),
            ("STATE_DIR", state),
            ("RUNTIME_DIR", runtime),
        ]);

        Assert.Equal(Path.Join(root, "log"), UserFolder.Log.Of(config, "app"));
        Assert.Equal(Path.Join(root, "image"), UserFolder.Image.Of(config, "app"));
        Assert.Equal(Path.Join(root, "video"), UserFolder.Video.Of(config, "app"));
        Assert.Equal(Path.Join(root, "audio"), UserFolder.Audio.Of(config, "app"));
        Assert.Equal(cache, UserFolder.Cache.Of(config, "app"));
        Assert.Equal(state, UserFolder.State.Of(config, "app"));
        Assert.Equal(runtime, UserFolder.Runtime.Of(config, "app"));
        Assert.Empty(UserFolder.Rejected(config));
    }

    // --- [FALLBACKS_AND_REJECTIONS]

    [Fact]
    public void RelativeAndEmptySettingsAreRejectedAndFallBackToQualifiedDefaults() {
        IConfiguration empty = Configuration([]);
        Assert.Empty(UserFolder.Rejected(empty));
        Assert.All(UserFolder.Items, folder => {
            string path = folder.Of(empty, "probe-app");
            Assert.True(Path.IsPathFullyQualified(path));
            Assert.Contains("probe-app", path, StringComparison.Ordinal);
        });

        IConfiguration relative = Configuration([
            ("OUTPUT_DIR", "relative/output"),
            ("CACHE_DIR", ""),
            ("STATE_DIR", "   "),
            ("RUNTIME_DIR", Path.Join(Path.GetTempPath(), "valid-runtime")),
        ]);

        Seq<SettingRejection> rejections = UserFolder.Rejected(relative);
        Assert.Equal(3, rejections.Count);
        Assert.Equal(Set(("OUTPUT_DIR", "relative/output"), ("CACHE_DIR", ""), ("STATE_DIR", "   ")), toSet(rejections.Map(static r => (r.Setting, r.Value))));
        Assert.Equal(UserFolder.Log.Of(empty, "probe-app"), UserFolder.Log.Of(relative, "probe-app"));
        Assert.Equal(UserFolder.Cache.Of(empty, "probe-app"), UserFolder.Cache.Of(relative, "probe-app"));
        Assert.Equal(UserFolder.State.Of(empty, "probe-app"), UserFolder.State.Of(relative, "probe-app"));
        Assert.Equal(Path.Join(Path.GetTempPath(), "valid-runtime"), UserFolder.Runtime.Of(relative, "probe-app"));
    }

    // --- [CONFIGURATION]

    internal static IConfiguration Configuration(Seq<(string Key, string? Value)> values) =>
        new ConfigurationBuilder().AddInMemoryCollection(values.Map(static pair => new KeyValuePair<string, string?>(pair.Key, pair.Value))).Build();
}

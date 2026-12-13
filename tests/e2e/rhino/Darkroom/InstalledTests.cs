using System.Collections.Generic;

using System.Diagnostics;
using System.Globalization;
using System.Security.Cryptography;
using System.Text.Json;
using Xunit;

namespace Darkroom.Installed.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

[Trait("Category", "E2E")]
public sealed class InstalledTests(ITestOutputHelper output) {

    // --- [QUEUE_AND_REPLAY]

    [Fact]
    public async Task AnimatedQueueExportsReplayableFramePlanAndPreservesLinearBeauty() {
        using CancellationTokenSource deadline = Deadline();
        CancellationToken cancellation = deadline.Token;
        using Desktop desktop = new();
        string[] phases = ["0.125", "0.375", "0.625", "0.875", "0.125"];

        output.WriteLine(await desktop.RenderAsync("animated", job: null, cancellation));
        (string job, string copy) = VerifyExport(desktop.Root, phases.Length);
        string before = Digest(copy);
        await VerifyFramesAsync(desktop.Root, "animated", "animated", phases, cancellation);

        string local = Directory.CreateDirectory(Path.Combine(desktop.Root, "local")).FullName;
        foreach (string path in RenderedImages(desktop.Root))
            File.Move(path, Path.Combine(local, Path.GetFileName(path)));

        output.WriteLine(await desktop.RenderAsync("job", job, cancellation));
        Assert.Equal(before, Digest(copy));
        await VerifyFramesAsync(desktop.Root, "animated", "job", phases, cancellation);
    }

    [Fact]
    public async Task FrozenQueueRetainsPhaseAndPreservesLinearBeauty() {
        using CancellationTokenSource deadline = Deadline();
        using Desktop desktop = new();

        output.WriteLine(await desktop.RenderAsync("frozen", job: null, deadline.Token));
        await VerifyFramesAsync(desktop.Root, "frozen", "frozen", ["0.125", "0.125", "0.125", "0.125", "0.125"], deadline.Token);
    }

    // --- [ORACLES]

    private async Task VerifyFramesAsync(string root, string scene, string mode, string[] phases, CancellationToken cancellation) {
        Assert.Equal(phases.Length * 2, RenderedImages(root).Count());
        ProcessStartInfo probe = Desktop.StartInfo("uv", [
            "run", "--isolated", "--locked", "--only-group", "media", "python", "-E", Path.Combine(AppContext.BaseDirectory, "rendered_frames.py"), "--artifacts", Desktop.Frames,
            .. phases.SelectMany((phase, frame) => new[] {
                "--frame", Image(root, scene, frame, "png"), Image(root, scene, frame, "exr"),
                Path.Combine(root, string.Create(CultureInfo.InvariantCulture, $"{mode}.{frame}.rgba")), phase,
            }),
        ], Desktop.Workspace);
        output.WriteLine(await Desktop.CheckedAsync(probe, cancellation));
    }

    private static IEnumerable<string> RenderedImages(string directory) =>
        Directory.EnumerateFiles(directory).Where(static path => Path.GetExtension(path) is ".png" or ".exr");

    private static CancellationTokenSource Deadline() {
        CancellationTokenSource deadline = CancellationTokenSource.CreateLinkedTokenSource(TestContext.Current.CancellationToken);
        deadline.CancelAfter(TimeSpan.FromMinutes(8));
        return deadline;
    }

    private static (string Job, string Copy) VerifyExport(string root, int count) {
        string job = Assert.Single(Directory.GetFiles(Path.Combine(root, "jobs"), "*.json", SearchOption.AllDirectories),
            static path => !Path.GetFileNameWithoutExtension(path).Contains("schema", StringComparison.OrdinalIgnoreCase));
        using JsonDocument document = JsonDocument.Parse(File.ReadAllText(job));
        JsonElement record = document.RootElement;
        string copy = Assert.IsType<string>(record.GetProperty("Copy").GetString());
        Assert.True(File.Exists(copy), $"Exported scene absent at {copy}");
        string canonical = Scene.Canonical(job);
        string model = Scene.Canonical(copy);
        Assert.Equal(Path.GetDirectoryName(canonical), Path.GetDirectoryName(model));
        JsonElement entry = Assert.Single(record.GetProperty("Entries").EnumerateArray());
        int[] frames = [.. entry.GetProperty("Outputs").EnumerateArray().Select(static row => row.GetProperty("Frame").GetInt32()).Order()];
        Assert.Equal(Enumerable.Range(0, count).SelectMany(static frame => new[] { frame, frame }), frames);
        return (canonical, model);
    }

    private static string Digest(string path) {
        using FileStream file = File.OpenRead(path);
        return Convert.ToHexString(SHA256.HashData(file));
    }

    private static string Image(string directory, string scene, int frame, string extension) =>
        Assert.Single(Directory.GetFiles(directory, $"{scene}_*.{extension}"),
            path => int.TryParse(Path.GetFileNameWithoutExtension(path).Split('.')[^1], NumberStyles.None, CultureInfo.InvariantCulture, out int number) && frame == number);
}

using System.Diagnostics;
using System.Globalization;
using System.Security.Cryptography;
using System.Text.Json;
using Xunit;

namespace Darkroom.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class InstalledTests(ITestOutputHelper output) {
    private static readonly int[] s_expectedFrames = [0, 0, 1, 1, 2, 2, 3, 3, 4, 4];

    [Fact]
    public async Task InstalledQueueAndExportedJobHonorFrameTimeWithoutChangingSceneLinearBeauty() {
        using CancellationTokenSource deadline = CancellationTokenSource.CreateLinkedTokenSource(TestContext.Current.CancellationToken);
        deadline.CancelAfter(TimeSpan.FromMinutes(8));
        CancellationToken cancellation = deadline.Token;
        using Desktop desktop = new();
        await desktop.PrepareAsync(cancellation);

        output.WriteLine(await desktop.RenderAsync("animated", darkroomFirst: false, job: null, cancellation));
        (string job, string copy) = VerifyExport(desktop.Root);
        string before = Digest(copy);
        string local = Directory.CreateDirectory(Path.Combine(desktop.Root, "local")).FullName;
        foreach (string path in Directory.EnumerateFiles(desktop.Root, "animated_*").Where(static path => Path.GetExtension(path) is ".png" or ".exr"))
            File.Move(path, Path.Combine(local, Path.GetFileName(path)));

        output.WriteLine(await desktop.RenderAsync("frozen", darkroomFirst: true, job: null, cancellation));
        output.WriteLine(await desktop.RenderAsync("job", darkroomFirst: false, job, cancellation));
        Assert.Equal(before, Digest(copy));
        output.WriteLine($"Exported scene SHA-256 before and after replay {before}");

        ProcessStartInfo probe = Desktop.StartInfo("uv", [
            "run", "--isolated", "--locked", "--only-group", "media", "python", "-E", Path.Combine(AppContext.BaseDirectory, "rendered_frames.py"),
        ], Desktop.Workspace);
        string[] animated = ["0.125", "0.375", "0.625", "0.875", "0.125"];
        string[] frozen = ["0.125", "0.125", "0.125", "0.125", "0.125"];
        (string Directory, string Scene, string Mode, string[] Phases)[] outputs = [
            (local, "animated", "animated", animated), (desktop.Root, "frozen", "frozen", frozen), (desktop.Root, "animated", "job", animated),
        ];
        foreach (IGrouping<string, (string Directory, string Scene, string Mode, string[] Phases)> folder in outputs.GroupBy(static run => run.Directory, StringComparer.Ordinal))
            Assert.Equal(folder.Sum(static run => run.Phases.Length * 2), Directory.EnumerateFiles(folder.Key).Count(static path => Path.GetExtension(path) is ".png" or ".exr"));
        foreach (string argument in outputs.SelectMany(run => run.Phases.SelectMany((phase, frame) =>
                     new[] {
                         "--frame", Image(run.Directory, run.Scene, frame, "png"), Image(run.Directory, run.Scene, frame, "exr"),
                         Path.Combine(desktop.Root, string.Create(CultureInfo.InvariantCulture, $"{run.Mode}.{frame}.rgba")), phase,
                     })))
            probe.ArgumentList.Add(argument);
        output.WriteLine(await Desktop.CheckedAsync(probe, cancellation));
    }

    private static (string Job, string Copy) VerifyExport(string root) {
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
        Assert.Equal(s_expectedFrames, frames);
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

using System.Diagnostics;
using System.Globalization;
using Xunit;

namespace Rasm.Imaging.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ImageProbe {
    internal static async Task RunAsync(string operation, string path, CancellationToken cancellation) {
        ProcessStartInfo start = new("uv") {
            WorkingDirectory = Workspace(),
            UseShellExecute = false,
            RedirectStandardError = true,
            ArgumentList = {
                "run", "--isolated", "--locked", "--only-group", "imaging", "python", "-I",
                Path.Combine(AppContext.BaseDirectory, "image_probe.py"), operation, path,
            },
        };
        using Process probe = Process.Start(start) ?? throw new InvalidOperationException($"Could not start image probe {operation} with uv");
        Task<string> errors = probe.StandardError.ReadToEndAsync(CancellationToken.None);
        try {
            await probe.WaitForExitAsync(cancellation);
        } catch (OperationCanceledException) when (cancellation.IsCancellationRequested) {
            if (!probe.HasExited)
                probe.Kill(entireProcessTree: true);
            await probe.WaitForExitAsync(CancellationToken.None);
            throw;
        }
        string diagnostics = await errors;
        Assert.True(probe.ExitCode is 0, string.Create(CultureInfo.InvariantCulture, $"Image probe {operation} exited with code {probe.ExitCode} for {path}{Environment.NewLine}{diagnostics}"));
    }

    private static string Workspace() {
        string artifacts = Environment.GetEnvironmentVariable("ARTIFACTS_DIR") ?? AppContext.BaseDirectory;
        foreach (string start in new[] { AppContext.BaseDirectory, artifacts }) {
            for (DirectoryInfo? directory = new(start); directory is not null; directory = directory.Parent) {
                if (File.Exists(Path.Combine(directory.FullName, "Workspace.slnx")) && File.Exists(Path.Combine(directory.FullName, "uv.lock")))
                    return directory.FullName;
            }
        }
        throw new DirectoryNotFoundException("The Rasm workspace could not be located from the test output or ARTIFACTS_DIR");
    }
}

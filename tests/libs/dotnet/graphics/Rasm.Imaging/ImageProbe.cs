using System.Diagnostics;
using System.Globalization;
using System.Text.Json;
using System.Text.Json.Serialization;
using Xunit;

namespace Rasm.Imaging.Tests;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ExrChannelReport(
    [property: JsonPropertyName("dtype")] string Dtype,
    [property: JsonPropertyName("height")] int Height,
    [property: JsonPropertyName("width")] int Width,
    [property: JsonPropertyName("values")] ImmutableArray<double> Values);

public sealed record ExrPartReport(
    [property: JsonPropertyName("name")] string? Name,
    [property: JsonPropertyName("compression")] int Compression,
    [property: JsonPropertyName("dataWindow")] ImmutableArray<ImmutableArray<int>> DataWindow,
    [property: JsonPropertyName("displayWindow")] ImmutableArray<ImmutableArray<int>> DisplayWindow,
    [property: JsonPropertyName("attributes")] ImmutableDictionary<string, JsonElement> Attributes,
    [property: JsonPropertyName("channels")] ImmutableDictionary<string, ExrChannelReport> Channels);

public sealed record ExrReadReport([property: JsonPropertyName("parts")] ImmutableArray<ExrPartReport> Parts);

public sealed record ImageReport(
    [property: JsonPropertyName("format")] string Format,
    [property: JsonPropertyName("width")] int Width,
    [property: JsonPropertyName("height")] int Height,
    [property: JsonPropertyName("channelNames")] ImmutableArray<string> ChannelNames,
    [property: JsonPropertyName("bitsPerSample")] int BitsPerSample,
    [property: JsonPropertyName("unassociatedAlpha")] int UnassociatedAlpha,
    [property: JsonPropertyName("dtype")] string Dtype,
    [property: JsonPropertyName("pixels")] ImmutableArray<double> Pixels,
    [property: JsonPropertyName("attributes")] ImmutableDictionary<string, JsonElement> Attributes);

public sealed record IccReport(
    [property: JsonPropertyName("description")] string Description,
    [property: JsonPropertyName("copyright")] string Copyright,
    [property: JsonPropertyName("colorSpace")] string ColorSpace,
    [property: JsonPropertyName("connectionSpace")] string ConnectionSpace,
    [property: JsonPropertyName("convertedSamples")] ImmutableArray<ImmutableArray<int>> ConvertedSamples);

public sealed record ExrWriteChannel(
    [property: JsonPropertyName("dtype")] string Dtype,
    [property: JsonPropertyName("height")] int Height,
    [property: JsonPropertyName("width")] int Width,
    [property: JsonPropertyName("values")] ImmutableArray<double> Values);

public sealed record ExrWritePart(
    [property: JsonPropertyName("header")] ImmutableDictionary<string, object> Header,
    [property: JsonPropertyName("channels")] ImmutableDictionary<string, ExrWriteChannel> Channels);

// --- [SERVICES] ------------------------------------------------------------------------

[CollectionDefinition(Name)]
public sealed class ImageProbeGroup : ICollectionFixture<ImageProbeFixture> {
    public const string Name = "ImageProbe";
}

public sealed class ImageProbeFixture : IAsyncLifetime {
    private static readonly JsonSerializerOptions s_json = new(JsonSerializerDefaults.Web) {
        RespectNullableAnnotations = true,
        RespectRequiredConstructorParameters = true,
    };

    private readonly SemaphoreSlim _gate = new(1, 1);
    private Process? _worker;

    public async ValueTask InitializeAsync() {
        string workspace = Workspace();
        string python = await ResolvePythonAsync(workspace).ConfigureAwait(false);
        ProcessStartInfo start = new(python) {
            WorkingDirectory = workspace,
            UseShellExecute = false,
            RedirectStandardInput = true,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            ArgumentList = { "-I", Path.Combine(AppContext.BaseDirectory, "image_probe.py"), "--serve" },
        };
        _worker = Process.Start(start) ?? throw new InvalidOperationException($"Could not start image probe worker with {python}");
    }

    public async ValueTask DisposeAsync() {
        if (_worker is { } worker) {
            try {
                worker.StandardInput.Close();
                using CancellationTokenSource wait = new(TimeSpan.FromSeconds(5));
                await worker.WaitForExitAsync(wait.Token).ConfigureAwait(false);
            } catch (OperationCanceledException) {
                if (!worker.HasExited)
                    worker.Kill(entireProcessTree: true);
            } finally {
                worker.Dispose();
                _worker = null;
            }
        }
        _gate.Dispose();
    }

    // --- [OPERATIONS]

    public Task<ExrReadReport> ReadExrAsync(string path, CancellationToken cancellation) =>
        CallAsync<ExrReadReport>(new { op = "read-exr", path }, cancellation);

    public Task WriteExrAsync(string path, ImmutableDictionary<string, object> header, ImmutableDictionary<string, ExrWriteChannel> channels, CancellationToken cancellation) =>
        CallAsync<JsonElement>(new { op = "write-exr", path, header, channels }, cancellation);

    public Task WriteExrMultipartAsync(string path, ImmutableArray<ExrWritePart> parts, CancellationToken cancellation) =>
        CallAsync<JsonElement>(new { op = "write-exr", path, parts }, cancellation);

    public Task<ImageReport> ReadImageAsync(string path, bool unassociatedAlpha, CancellationToken cancellation) =>
        CallAsync<ImageReport>(new { op = "read-image", path, unassociatedAlpha }, cancellation);

    public Task<IccReport> ReadIccAsync(byte[] profileBytes, CancellationToken cancellation) =>
        CallAsync<IccReport>(new { op = "read-icc", bytes = Convert.ToBase64String(profileBytes) }, cancellation);

    private async Task<TResult> CallAsync<TResult>(object request, CancellationToken cancellation) {
        Process worker = _worker ?? throw new InvalidOperationException("Image probe worker is not running");
        await _gate.WaitAsync(cancellation).ConfigureAwait(false);
        try {
            string line = JsonSerializer.Serialize(request, s_json);
            await worker.StandardInput.WriteLineAsync(line.AsMemory(), cancellation).ConfigureAwait(false);
            await worker.StandardInput.FlushAsync(cancellation).ConfigureAwait(false);
            string? reply = await worker.StandardOutput.ReadLineAsync(cancellation).ConfigureAwait(false);
            if (reply is null) {
                string errors = await worker.StandardError.ReadToEndAsync(cancellation).ConfigureAwait(false);
                throw new InvalidOperationException(string.Create(CultureInfo.InvariantCulture, $"Image probe exited unexpectedly (code {worker.ExitCode}): {errors}"));
            }
            using JsonDocument document = JsonDocument.Parse(reply);
            Assert.True(
                document.RootElement.GetProperty("ok").GetBoolean(),
                document.RootElement.TryGetProperty("error", out JsonElement error) ? error.GetString() : reply);
            return document.RootElement.GetProperty("result").Deserialize<TResult>(s_json)
                ?? throw new InvalidOperationException($"Image probe returned null result: {reply}");
        } finally {
            _gate.Release();
        }
    }

    private static async Task<string> ResolvePythonAsync(string workspace) {
        string venv = Path.Combine(workspace, ".venv", OperatingSystem.IsWindows() ? "Scripts" : "bin", OperatingSystem.IsWindows() ? "python.exe" : "python");
        if (File.Exists(venv))
            return venv;
        ProcessStartInfo start = new("uv") {
            WorkingDirectory = workspace,
            UseShellExecute = false,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            ArgumentList = { "run", "--locked", "--only-group", "imaging", "python", "-I", "-c", "import sys; print(sys.executable)" },
        };
        using Process probe = Process.Start(start) ?? throw new InvalidOperationException("Could not resolve Python interpreter via uv");
        string output = await probe.StandardOutput.ReadToEndAsync(CancellationToken.None).ConfigureAwait(false);
        string errors = await probe.StandardError.ReadToEndAsync(CancellationToken.None).ConfigureAwait(false);
        await probe.WaitForExitAsync(CancellationToken.None).ConfigureAwait(false);
        return probe.ExitCode is 0 && output.Trim() is { Length: > 0 } resolved
            ? resolved
            : throw new InvalidOperationException(string.Create(CultureInfo.InvariantCulture, $"Could not resolve Python interpreter via uv (code {probe.ExitCode}): {errors}"));
    }

    private static string Workspace() =>
        Seq(AppContext.BaseDirectory, Environment.GetEnvironmentVariable("ARTIFACTS_DIR") ?? AppContext.BaseDirectory)
            .Bind(static start => toSeq(LanguageExt.List.unfold<DirectoryInfo?, DirectoryInfo>(
                new DirectoryInfo(start),
                static current => current is null ? None : Some((current, current.Parent)))))
            .Find(static directory => File.Exists(Path.Combine(directory.FullName, "Workspace.slnx")) && File.Exists(Path.Combine(directory.FullName, "uv.lock")))
            .Map(static directory => directory.FullName)
            .IfNone(static () => throw new DirectoryNotFoundException("The Rasm workspace could not be located from the test output or ARTIFACTS_DIR"));
}

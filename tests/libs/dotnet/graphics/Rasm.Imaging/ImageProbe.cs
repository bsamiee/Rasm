using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.Text;
using System.Text.Json;
using Xunit;

namespace Rasm.Imaging.Tests;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record ExrChannelReport(string Dtype, int Height, int Width, ImmutableArray<double> Values);

internal sealed record ExrPartReport(
    string? Name,
    int Compression,
    ImmutableArray<ImmutableArray<int>> DataWindow,
    ImmutableArray<ImmutableArray<int>> DisplayWindow,
    ImmutableDictionary<string, JsonElement> Attributes,
    ImmutableDictionary<string, ExrChannelReport> Channels);

internal sealed record ExrReadReport(ImmutableArray<ExrPartReport> Parts);

internal sealed record ImageReport(
    string Format,
    int Width,
    int Height,
    ImmutableArray<string> ChannelNames,
    int BitsPerSample,
    int UnassociatedAlpha,
    string Dtype,
    ImmutableArray<double> Pixels,
    ImmutableDictionary<string, JsonElement> Attributes);

internal sealed record IccReport(
    string Description,
    string Copyright,
    string ColorSpace,
    string ConnectionSpace,
    ImmutableArray<ImmutableArray<int>> ConvertedSamples);

internal sealed record ExrWriteChannel(string Dtype, int Height, int Width, ImmutableArray<double> Values);

internal sealed record ExrWritePart(ImmutableDictionary<string, object> Header, ImmutableDictionary<string, ExrWriteChannel> Channels);

// --- [SERVICES] ------------------------------------------------------------------------

[CollectionDefinition]
public sealed class ImageProbeGroup : ICollectionFixture<ImageProbeFixture>;

public sealed class ImageProbeFixture : IAsyncLifetime {
    private const int DiagnosticCharacters = 4096;
    private static readonly TimeSpan s_shutdown = TimeSpan.FromSeconds(5);
    private static readonly JsonSerializerOptions s_json = new(JsonSerializerDefaults.Web) {
        RespectNullableAnnotations = true,
        RespectRequiredConstructorParameters = true,
    };

    private readonly SemaphoreSlim _gate = new(1, 1);
    private readonly ProcessStartInfo _start;
    private (Process Process, StringBuilder Errors)? _worker;

    public ImageProbeFixture()
        : this("uv", Workspace(), ["run", "--locked", "--only-group", "imaging", "python", "-I", Path.Combine(AppContext.BaseDirectory, "image_probe.py"), "--serve"]) { }

    internal ImageProbeFixture(string executable, string directory, string[] arguments) {
        _start = new(executable) {
            WorkingDirectory = directory,
            UseShellExecute = false,
            RedirectStandardInput = true,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
        };
        toSeq(arguments).Iter(_start.ArgumentList.Add);
    }

    public ValueTask InitializeAsync() => ValueTask.CompletedTask;

    public async ValueTask DisposeAsync() {
        await _gate.WaitAsync(CancellationToken.None).ConfigureAwait(false);
        try
        {
            _ = _worker is { } worker ? await RetireAsync(worker, terminate: false).ConfigureAwait(false) : null;
        } finally
        {
            _gate.Dispose();
        }
    }

    // --- [OPERATIONS]

    internal Task<ExrReadReport> ReadExrAsync(string path, CancellationToken cancellation)
        => CallAsync<ExrReadReport>(new { op = "read-exr", path }, cancellation);

    internal Task WriteExrAsync(string path, ImmutableDictionary<string, object> header, ImmutableDictionary<string, ExrWriteChannel> channels, CancellationToken cancellation)
        => CallAsync<JsonElement>(new { op = "write-exr", path, header, channels }, cancellation);

    internal Task WriteExrMultipartAsync(string path, ImmutableArray<ExrWritePart> parts, CancellationToken cancellation)
        => CallAsync<JsonElement>(new { op = "write-exr", path, parts }, cancellation);

    internal Task<ImageReport> ReadImageAsync(string path, bool unassociatedAlpha, CancellationToken cancellation)
        => CallAsync<ImageReport>(new { op = "read-image", path, unassociatedAlpha }, cancellation);

    internal Task<IccReport> ReadIccAsync(byte[] profileBytes, CancellationToken cancellation)
        => CallAsync<IccReport>(new { op = "read-icc", bytes = Convert.ToBase64String(profileBytes) }, cancellation);

    private async Task<TResult> CallAsync<TResult>(object request, CancellationToken cancellation) {
        string line = JsonSerializer.Serialize(request, s_json);
        await _gate.WaitAsync(cancellation).ConfigureAwait(false);
        try
        {
            cancellation.ThrowIfCancellationRequested();
            return await ExchangeAsync<TResult>(_worker ??= Start(), line, cancellation).ConfigureAwait(false);
        } finally
        {
            _gate.Release();
        }
    }

    private (Process Process, StringBuilder Errors) Start() {
        StringBuilder errors = new(DiagnosticCharacters);
        Process process = Process.Start(_start) ?? throw new InvalidOperationException("Could not start the image probe worker");
        process.ErrorDataReceived += (_, line) => Optional(line.Data).Filter(static data => data.Length > 0)
            .Iter(data => errors.Clear().Append(data.AsSpan(int.Max(data.Length - DiagnosticCharacters, 0))));
        process.BeginErrorReadLine();
        return (process, errors);
    }

    private async ValueTask<TResult> ExchangeAsync<TResult>((Process Process, StringBuilder Errors) worker, string line, CancellationToken cancellation) {
        using CancellationTokenSource deadline = CancellationTokenSource.CreateLinkedTokenSource(cancellation);
        deadline.CancelAfter(TimeSpan.FromMinutes(1));
        try
        {
            await worker.Process.StandardInput.WriteLineAsync(line.AsMemory(), deadline.Token).ConfigureAwait(false);
            string reply = await worker.Process.StandardOutput.ReadLineAsync(deadline.Token).ConfigureAwait(false)
                ?? throw new EndOfStreamException("Image probe closed stdout before replying");
            using JsonDocument document = JsonDocument.Parse(reply);
            Assert.True(document.RootElement.GetProperty("ok").GetBoolean(),
                document.RootElement.TryGetProperty("error", out JsonElement refusal) ? refusal.GetString() : reply);
            return document.RootElement.GetProperty("result").Deserialize<TResult>(s_json)
                ?? throw new JsonException("Image probe returned a null result");
        } catch (Exception error) when (error is IOException or OperationCanceledException or JsonException or KeyNotFoundException or InvalidOperationException)
        {
            string exit = await RetireAsync(worker, terminate: error is not EndOfStreamException).ConfigureAwait(false);
            cancellation.ThrowIfCancellationRequested();
            throw error is OperationCanceledException ? new TimeoutException(exit, error) : new InvalidOperationException(exit, error);
        }
    }

    private async ValueTask<string> RetireAsync((Process Process, StringBuilder Errors) worker, bool terminate) {
        _worker = null;
        using Process process = worker.Process;
        using StreamReader output = process.StandardOutput;
        try
        {
            if (terminate)
                Kill(process);
            try
            {
                await process.StandardInput.DisposeAsync().ConfigureAwait(false);
            } catch (IOException)
            {
                Kill(process);
            }

            using CancellationTokenSource deadline = new(s_shutdown);
            await process.WaitForExitAsync(deadline.Token).ConfigureAwait(false);
        } catch (OperationCanceledException)
        {
            Kill(process);
            using CancellationTokenSource deadline = new(s_shutdown);
            await process.WaitForExitAsync(deadline.Token).ConfigureAwait(false);
        }

        return string.Create(CultureInfo.InvariantCulture, $"Image probe exited with code {process.ExitCode}. {worker.Errors}");

        static void Kill(Process process)
        {
            try
            {
                if (!process.HasExited)
                    process.Kill(entireProcessTree: true);
            } catch (InvalidOperationException) when (process.HasExited) { }
        }
    }

    private static string Workspace()
        => (Seq(AppContext.BaseDirectory) + Optional(Environment.GetEnvironmentVariable("ARTIFACTS_DIR")).ToSeq())
            .Bind(static start => toSeq(LanguageExt.List.unfold<DirectoryInfo?, DirectoryInfo>(
                new DirectoryInfo(start),
                static current => current is null ? None : Some((current, current.Parent)))))
            .Find(static directory => File.Exists(Path.Combine(directory.FullName, "Workspace.slnx")) && File.Exists(Path.Combine(directory.FullName, "uv.lock")))
            .Map(static directory => directory.FullName)
            .IfNone(static () => throw new DirectoryNotFoundException("The Rasm workspace could not be located from the test output or ARTIFACTS_DIR"));
}

using System.Globalization;
using System.Security.Cryptography;
using System.Text.Json;
using CliWrap;
using CliWrap.Buffered;
using Xunit;
using Xunit.Sdk;

namespace MsbuildAnalyzer.Tests;

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class TempWorkspace : IDisposable {
    private readonly DirectoryInfo _root = Directory.CreateTempSubdirectory("nx-dotnet-");

    // --- [FILES]

    public static string Project(params ReadOnlySpan<string> elements)
        => $"""
        <Project Sdk="Microsoft.NET.Sdk">
          <PropertyGroup>
            <TargetFramework>net10.0</TargetFramework>
          </PropertyGroup>
          {string.Concat(elements)}
        </Project>
        """;

    public TempWorkspace Write(string path, string text) {
        FileInfo file = new(Path.Combine(_root.FullName, path));
        file.Directory?.Create();
        File.WriteAllText(file.FullName, text);
        return this;
    }

    public string Located(string path) => Path.Combine(_root.FullName, path);

    public string Read(string path) => File.ReadAllText(Located(path));

    // --- [ANALYSIS]

    internal async Task<Report> AnalyzeAsync(string[] files, CancellationToken cancellation)
        => Assert.IsType<Report>(JsonSerializer.Deserialize<Report>(await RunAsync(string.Join('\n', files), cancellation, _root.FullName).ConfigureAwait(false), Program.s_json));

    internal static Task<string> RunAsync(string input, CancellationToken cancellation, params string[] arguments)
        => LaunchedAsync(Path.GetTempPath(), input, [Path.Combine(AppContext.BaseDirectory, "MsbuildAnalyzer.dll"), .. arguments], cancellation);

    internal async Task<ImmutableArray<string>> ChangedAsync(CancellationToken cancellation, params string[] arguments) {
        FrozenDictionary<string, string> before = Files();
        _ = await LaunchedAsync(_root.FullName, "", arguments, cancellation).ConfigureAwait(false);
        return [.. Files().Where(file => !before.TryGetValue(file.Key, out string? previous) || !StringComparer.Ordinal.Equals(previous, file.Value)).Select(static file => file.Key)];
    }

    private FrozenDictionary<string, string> Files()
        => _root.EnumerateFiles("*", SearchOption.AllDirectories).ToFrozenDictionary(
            file => Path.GetRelativePath(_root.FullName, file.FullName).Replace('\\', '/'),
            static file => {
                using FileStream stream = file.OpenRead();
                return Convert.ToHexString(SHA256.HashData(stream));
            },
            StringComparer.Ordinal);

    private static async Task<string> LaunchedAsync(string folder, string input, string[] arguments, CancellationToken cancellation) {
        Command command = Cli.Wrap("dotnet").WithWorkingDirectory(folder).WithArguments(arguments)
            .WithStandardInputPipe(PipeSource.FromString(input)).WithValidation(CommandResultValidation.None);
        using CancellationTokenSource deadline = CancellationTokenSource.CreateLinkedTokenSource(cancellation);
        deadline.CancelAfter(TimeSpan.FromMinutes(3));
        try {
            deadline.Token.ThrowIfCancellationRequested();
            BufferedCommandResult result = await command.ExecuteBufferedAsync(deadline.Token).ConfigureAwait(false);
            Assert.True(result.IsSuccess, string.Create(CultureInfo.InvariantCulture, $"dotnet {command.Arguments} exited {result.ExitCode}.\n{result.StandardOutput}\n{result.StandardError}"));
            return result.StandardOutput;
        } catch (OperationCanceledException cause) when (deadline.IsCancellationRequested && !cancellation.IsCancellationRequested) {
            throw new TimeoutException($"dotnet {command.Arguments} timed out", cause);
        }
    }

    // --- [LIFECYCLE]

    public void Dispose() => _root.Delete(recursive: true);
}

public abstract class Analyzed : IAsyncLifetime {
    private readonly string[] _paths;

    protected Analyzed(params (string Path, string Text)[] files)
        => _paths = Array.ConvertAll(files, file => {
            Workspace.Write(file.Path, file.Text);
            return file.Path;
        });

    protected TempWorkspace Workspace { get; } = new();

    internal Report Report {
        get => field ?? throw new InvalidOperationException("The workspace has not been analyzed");
        private set;
    }

    internal Node Node(string file)
        => Report.Nodes.Where(node => node.File.Equals(file, StringComparison.Ordinal)).ToArray() is [var node]
            ? node
            : throw FailException.ForFailure($"{file} is not one node of the report, whose failures are {string.Join('\n', Report.Failures)}");

    public virtual async ValueTask InitializeAsync()
        => Report = await Workspace.AnalyzeAsync(_paths, TestContext.Current.CancellationToken).ConfigureAwait(false);

    public ValueTask DisposeAsync() {
        Workspace.Dispose();
        GC.SuppressFinalize(this);
        return ValueTask.CompletedTask;
    }
}

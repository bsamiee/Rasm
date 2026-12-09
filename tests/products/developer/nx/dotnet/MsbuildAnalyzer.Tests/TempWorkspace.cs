using System.Collections.Concurrent;
using System.Diagnostics;
using System.Globalization;
using System.Text.Json;
using Xunit;
using Xunit.Sdk;

namespace MsbuildAnalyzer.Tests;

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class TempWorkspace : IDisposable {
    private readonly DirectoryInfo _root = Directory.CreateTempSubdirectory("nx-dotnet-");

    // --- [FILES]

    public static string Project(params ReadOnlySpan<string> elements) =>
        $"""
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

    internal Report Analyze(params ReadOnlySpan<string> files) => Assert.IsType<Report>(JsonSerializer.Deserialize<Report>(Run(string.Join('\n', files), _root.FullName), Program.s_json));

    public static string Run(string input, params ReadOnlySpan<string> arguments) =>
        Launched(Path.GetTempPath(), input, [Path.Combine(AppContext.BaseDirectory, "MsbuildAnalyzer.dll"), .. arguments]);

    public ImmutableArray<string> Written(params ReadOnlySpan<string> arguments) {
        FrozenSet<string> before = Files().ToFrozenSet(StringComparer.Ordinal);
        Launched(_root.FullName, "", arguments);
        return [.. Files().Where(file => !before.Contains(file))];
    }

    private string[] Files() =>
        [.. _root.EnumerateFiles("*", SearchOption.AllDirectories).Select(file => Path.GetRelativePath(_root.FullName, file.FullName).Replace('\\', '/'))];

    private static string Launched(string folder, string input, ReadOnlySpan<string> arguments) {
        using Process process = new() { StartInfo = new ProcessStartInfo("dotnet") { WorkingDirectory = folder, UseShellExecute = false, RedirectStandardInput = true, RedirectStandardOutput = true, RedirectStandardError = true } };
        foreach (string argument in arguments) process.StartInfo.ArgumentList.Add(argument);
        string command = string.Join(' ', process.StartInfo.ArgumentList);
        ConcurrentQueue<string?> stderr = [];
        process.ErrorDataReceived += (_, line) => stderr.Enqueue(line.Data);
        process.Start();
        process.BeginErrorReadLine();
        process.StandardInput.Write(input);
        process.StandardInput.Close();
        string stdout = process.StandardOutput.ReadToEnd();
        Assert.True(process.WaitForExit(TimeSpan.FromMinutes(3)), $"dotnet {command} timed out");
        process.WaitForExit();
        Assert.True(process.ExitCode is 0, string.Create(CultureInfo.InvariantCulture, $"dotnet {command} exited {process.ExitCode}.\n{stdout}\n{string.Join('\n', stderr)}"));
        return stdout;
    }

    // --- [LIFECYCLE]

    public void Dispose() => _root.Delete(recursive: true);
}

public abstract class Analyzed : IDisposable {
    private readonly Lazy<Report> _report;

    protected Analyzed(params ReadOnlySpan<(string Path, string Text)> files) {
        foreach ((string path, string text) in files) Workspace.Write(path, text);
        string[] paths = [.. files.ToArray().Select(static file => file.Path)];
        _report = new(() => Workspace.Analyze(paths));
    }

    protected TempWorkspace Workspace { get; } = new();

    internal Report Report => _report.Value;

    internal Node Node(string file) =>
        Report.Nodes.Where(node => node.File.Equals(file, StringComparison.Ordinal)).ToArray() is [var node]
            ? node
            : throw FailException.ForFailure($"{file} is not one node of the report, whose failures are {string.Join('\n', Report.Failures)}");

    public void Dispose() {
        Dispose(disposing: true);
        GC.SuppressFinalize(this);
    }

    protected virtual void Dispose(bool disposing) {
        if (disposing) Workspace.Dispose();
    }
}

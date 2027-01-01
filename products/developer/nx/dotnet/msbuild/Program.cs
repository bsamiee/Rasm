using System.Collections.Concurrent;
using System.Globalization;
using System.Text.Json;
using Microsoft.Build.Framework;
using Microsoft.Build.Locator;

namespace MsbuildAnalyzer;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record Outcome(string? Project, bool Success, string TerminalOutput, long StartTime, long EndTime);

// --- [ENTRY_POINTS] --------------------------------------------------------------------

public sealed class Outcomes : ILogger {
    private readonly ConcurrentDictionary<Option<string>, ConcurrentQueue<(bool Error, string Text)>> _said = new();
    private readonly ConcurrentDictionary<int, Option<DateTime>> _started = new();

    LoggerVerbosity ILogger.Verbosity { get => LoggerVerbosity.Minimal; set { } }
    string? ILogger.Parameters { get => null; set { } }

    public void Initialize(IEventSource eventSource) {
        eventSource.ErrorRaised += (_, error) => _said.GetOrAdd(Optional(error.ProjectFile), static _ => new()).Enqueue((Error: true, string.Create(CultureInfo.InvariantCulture, $"{error.File}({error.LineNumber},{error.ColumnNumber}): error {error.Code}: {error.Message}")));
        eventSource.WarningRaised += (_, warning) => _said.GetOrAdd(Optional(warning.ProjectFile), static _ => new()).Enqueue((Error: false, string.Create(CultureInfo.InvariantCulture, $"{warning.File}({warning.LineNumber},{warning.ColumnNumber}): warning {warning.Code}: {warning.Message}")));
        eventSource.ProjectStarted += (_, started) => Optional(started.BuildEventContext)
            .Bind(at => started switch {
                { TargetNames: not "Restore", ParentProjectBuildEventContext: null or { ProjectContextId: BuildEventContext.InvalidProjectContextId } } => Some((Id: at.ProjectContextId, Began: Option<DateTime>.None)),
                { ParentProjectBuildEventContext: { } parent } when _started.TryGetValue(parent.ProjectContextId, out Option<DateTime> began) && began.IsNone =>
                    Some((Id: at.ProjectContextId, Began: Some(started.Timestamp).Filter(_ => Path.GetExtension(started.ProjectFile) is not ".metaproj"))),
                _ => None,
            })
            .Iter(project => _started.TryAdd(project.Id, project.Began));
        eventSource.ProjectFinished += (_, finished) => Optional(finished.BuildEventContext)
            .Bind(at => _started.TryRemove(at.ProjectContextId, out Option<DateTime> began) ? began : None)
            .Map(began => (Began: began, Said: finished.ProjectFile is { } file && _said.TryRemove(Some(file), out ConcurrentQueue<(bool Error, string Text)>? lines) ? toSeq(lines) : Seq<(bool Error, string Text)>()))
            .Iter(run => Console.Error.WriteLine(JsonSerializer.Serialize(new Outcome(
                finished.ProjectFile,
                finished.Succeeded && !run.Said.Exists(static line => line.Error),
                string.Join('\n', run.Said.Map(static line => line.Text).Distinct()),
                new DateTimeOffset(run.Began).ToUnixTimeMilliseconds(),
                new DateTimeOffset(finished.Timestamp).ToUnixTimeMilliseconds()), Program.s_json)));
    }

    public void Shutdown() => toSeq(_said.Values).Bind(static group => toSeq(group)).Map(static line => line.Text).Distinct().Iter(Console.Error.WriteLine);
}

internal static class Program {
    private const int EvaluationPropertyReads = 4 | 8;

    internal static readonly JsonSerializerOptions s_json = new(JsonSerializerDefaults.Web) { RespectNullableAnnotations = true, RespectRequiredConstructorParameters = true };

    public static int Main(string[] args)
        => (args switch {
            ["upgrade", var solution, .. ([] or ["--dry-run"] or ["--workloads", _] or ["--workloads", _, "--dry-run"]) and var options] =>
                from path in IO.lift(() => Path.GetFullPath(solution))
                from root in IO.lift(Optional(Path.GetDirectoryName(path)).ToFin(Error.New($"{solution} names no folder")))
                from _ in Registered(root)
                from code in Catalog.Upgrade(root, path, options is ["--workloads", var rollback, ..] ? Some(Path.GetFullPath(rollback)) : None, dry: options is [.., "--dry-run"])
                select code,
            [var root] when root is not "upgrade" =>
                from inherited in IO.lift(static () => Environment.GetEnvironmentVariables().Keys.Cast<string>().ToLookup(static name => name, StringComparer.OrdinalIgnoreCase))
                from tracked in IO.lift(static () => Environment.SetEnvironmentVariable("MsBuildLogPropertyTracking", EvaluationPropertyReads.ToString(CultureInfo.InvariantCulture)))
                from _ in Registered(Path.GetFullPath(root))
                from files in IO.lift(static () => toSeq(Console.In.ReadToEnd().Split("\n\n")).Map(static part => toSeq(part.Split('\n', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries))))
                from code in IO.lift(() => Write(Workspace.Analyze(Path.GetFullPath(root), inherited, files.Head.IfNone([]), files.Tail.Bind(static held => held))))
                select code,
            _ => IO.fail<int>(Error.New("Usage: MsbuildAnalyzer <workspace-root>, with workspace-relative files on stdin, one per line, and after an empty line the projects not to evaluate again, or MsbuildAnalyzer upgrade <solution> [--workloads <rollback file>] [--dry-run]")),
        }).Catch(static error => IO.lift(() => Console.Error.WriteLine(error.Message)).Map(static _ => 1)).Run();

    private static IO<Unit> Registered(string root)
        => IO.lift(() => toSeq(MSBuildLocator.QueryVisualStudioInstances(new VisualStudioInstanceQueryOptions { DiscoveryTypes = DiscoveryType.DotNetSdk, WorkingDirectory = root })).Head.ToFin(Error.New($"No .NET SDK resolves from {root}")))
            .Bind(static sdk => IO.lift(() => MSBuildLocator.RegisterInstance(sdk)));

    private static int Write<T>(T report) {
        using Stream output = Console.OpenStandardOutput();
        JsonSerializer.Serialize(output, report, s_json);
        return 0;
    }
}

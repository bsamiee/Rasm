using System.Collections.Generic;
using System.Globalization;
using System.Text.Json;
using Microsoft.Build.Framework;
using Microsoft.Build.Locator;
using Microsoft.Build.Logging;

namespace MsbuildAnalyzer;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record Outcome(bool Success, string TerminalOutput, long StartTime, long EndTime);
internal sealed record BatchOutcome(ImmutableDictionary<string, Outcome> Projects, string BatchErrors);

// --- [ENTRY_POINTS] --------------------------------------------------------------------

internal static class Program {
    private readonly record struct BuildScope(int Project, int Target);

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
            ["results", var root, var log] => Registered(Path.GetFullPath(root)) >> IO.lift(() => Write(Results(Path.GetFullPath(log)))),
            [var root] when root is not ("upgrade" or "results") =>
                from inherited in IO.lift(static () => Environment.GetEnvironmentVariables().Keys.Cast<string>().ToLookup(static name => name, StringComparer.OrdinalIgnoreCase))
                from tracked in IO.lift(static () => Environment.SetEnvironmentVariable("MsBuildLogPropertyTracking", EvaluationPropertyReads.ToString(CultureInfo.InvariantCulture)))
                from _ in Registered(Path.GetFullPath(root))
                from code in IO.lift(() => Write(Workspace.Analyze(Path.GetFullPath(root), inherited, toSeq(Console.In.ReadToEnd().Split('\n', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries)))))
                select code,
            _ => IO.fail<int>(Error.New("Usage: MsbuildAnalyzer <workspace-root>, with workspace-relative files on stdin, one per line, or MsbuildAnalyzer upgrade <solution> [--workloads <rollback file>] [--dry-run], or MsbuildAnalyzer results <workspace-root> <binlog>")),
        }).Catch(static error => IO.lift(() => Console.Error.WriteLine(error.Message)).Map(static _ => 1)).Run();

    private static IO<Unit> Registered(string root)
        => IO.lift(() => toSeq(MSBuildLocator.QueryVisualStudioInstances(new VisualStudioInstanceQueryOptions { DiscoveryTypes = DiscoveryType.DotNetSdk, WorkingDirectory = root })).Head.ToFin(Error.New($"No .NET SDK resolves from {root}")))
            .Bind(static sdk => IO.lift(() => MSBuildLocator.RegisterInstance(sdk)));

    private static int Write<T>(T report) {
        using Stream output = Console.OpenStandardOutput();
        JsonSerializer.Serialize(output, report, s_json);
        return 0;
    }

    private static BatchOutcome Results(string log) {
        using BuildEventArgsReader reader = BinaryLogReplayEventSource.OpenBuildEventsReader(log);
        Seq<BuildEventArgs> raised = toSeq(LanguageExt.List.unfold(reader, static held => Optional(held.Read()).Map(read => (read, held))))
            .Filter(static read => read is ProjectStartedEventArgs or ProjectFinishedEventArgs or TargetStartedEventArgs or TargetSkippedEventArgs or BuildErrorEventArgs or BuildWarningEventArgs)
            .Strict();
        FrozenDictionary<int, ProjectStartedEventArgs> started = raised
            .Choose(static read => read switch { ProjectStartedEventArgs { BuildEventContext: { } at } begun => Some((at.ProjectContextId, Event: begun)), _ => None })
            .AsEnumerable()
            .ToFrozenDictionary(static begun => begun.ProjectContextId, static begun => begun.Event);
        ILookup<(int Project, string? Target), BuildScope> named = raised
            .Choose(static read => read switch { TargetStartedEventArgs { BuildEventContext: { } at } begun => Some((Scope: Scope(at), begun.TargetName)), _ => None })
            .AsEnumerable()
            .ToLookup(static begun => (begun.Scope.Project, begun.TargetName), static begun => begun.Scope, EqualityComparer<(int Project, string? Target)>.Create(
                static (left, right) => left.Project == right.Project && string.Equals(left.Target, right.Target, StringComparison.OrdinalIgnoreCase),
                static key => HashCode.Combine(key.Project, key.Target?.GetHashCode(StringComparison.OrdinalIgnoreCase))));
        FrozenSet<int> requested = started
            .Where(row => row.Value is { ParentProjectBuildEventContext: { } parent, TargetNames: var target }
                && started.GetValueOrDefault(parent.ProjectContextId) is { ParentProjectBuildEventContext.ProjectContextId: BuildEventContext.InvalidProjectContextId }
                && named[(parent.ProjectContextId, target)].Contains(Scope(parent)))
            .Select(static row => row.Key)
            .ToFrozenSet();
        ILookup<BuildScope, BuildScope> links = raised
            .AsEnumerable()
            .SelectMany(read => read switch {
                ProjectStartedEventArgs { BuildEventContext: { } at, ParentProjectBuildEventContext: { ProjectContextId: not BuildEventContext.InvalidProjectContextId } parent } => [(From: ProjectScope(at.ProjectContextId), To: Scope(parent))],
                TargetStartedEventArgs { BuildEventContext: { } at } begun => named[(at.ProjectContextId, begun.ParentTarget)].Select(caller => (From: Scope(at), To: caller)),
                TargetSkippedEventArgs { OriginalBuildEventContext: { } original, BuildEventContext: { } at } cached => named[(at.ProjectContextId, cached.ParentTarget)]
                    .DefaultIfEmpty(ProjectScope(at.ProjectContextId))
                    .Select(caller => (From: Scope(original), To: caller)),
                _ => [],
            })
            .ToLookup(static link => link.From, static link => link.To);
        Func<Option<BuildScope>, Seq<int>> owners = memoUnsafe((Option<BuildScope> said) =>
            toSeq(LanguageExt.List.unfold((toHashSet(said.ToSeq()), said.ToSeq()), (seen, pending) =>
                    from scope in pending.Head
                    let callers = toSeq(links[scope].Append(ProjectScope(scope.Project)).Where(caller => !seen.Contains(caller)).Distinct()).Strict()
                    select (scope.Project, seen.TryAddRange(callers), pending.Tail + callers))
                .Where(requested.Contains)
                .Distinct()).Strict());
        ILookup<Option<int>, (bool Error, string Text)> lines = raised
            .Choose(static read => read switch {
                BuildErrorEventArgs error => Some((error.BuildEventContext, Line: (Error: true, Text: string.Create(CultureInfo.InvariantCulture, $"{error.File}({error.LineNumber},{error.ColumnNumber}): error {error.Code}: {error.Message}")))),
                BuildWarningEventArgs warning => Some((warning.BuildEventContext, Line: (Error: false, Text: string.Create(CultureInfo.InvariantCulture, $"{warning.File}({warning.LineNumber},{warning.ColumnNumber}): warning {warning.Code}: {warning.Message}")))),
                _ => None,
            })
            .AsEnumerable()
            .SelectMany(said => owners(Optional(said.BuildEventContext).Map(Scope)).Select(Some).DefaultIfEmpty(), static (said, owner) => (Owner: owner, said.Line))
            .ToLookup(static said => said.Owner, static said => said.Line);
        return new BatchOutcome(
            (from project in raised
                 .Choose(read => read switch {
                     ProjectFinishedEventArgs { ProjectFile: { } file, BuildEventContext: { } at } finished when requested.Contains(at.ProjectContextId) => Some((File: file, at.ProjectContextId, finished.Succeeded, finished.Timestamp)),
                     _ => None,
                 })
                 .AsEnumerable()
                 .GroupBy(static finished => finished.File, StringComparer.Ordinal)
             let said = project.SelectMany(finished => lines[finished.ProjectContextId]).ToImmutableArray()
             let failed = said.Any(static line => line.Error)
             select (project.Key, Outcome: new Outcome(
                 !failed && project.All(static finished => finished.Succeeded),
                 string.Join('\n', said.Select(static line => line.Text).Distinct(StringComparer.Ordinal)),
                 new DateTimeOffset(project.Min(finished => started.GetValueOrDefault(finished.ProjectContextId)?.Timestamp ?? finished.Timestamp)).ToUnixTimeMilliseconds(),
                 new DateTimeOffset(project.Max(static finished => finished.Timestamp)).ToUnixTimeMilliseconds())))
            .ToImmutableDictionary(static project => project.Key, static project => project.Outcome, StringComparer.Ordinal),
            string.Join('\n', lines[None].Where(static line => line.Error).Select(static line => line.Text).Distinct(StringComparer.Ordinal)));
    }

    private static BuildScope Scope(BuildEventContext at) => new(at.ProjectContextId, at.TargetId);

    private static BuildScope ProjectScope(int project) => new(project, BuildEventContext.InvalidTargetId);
}

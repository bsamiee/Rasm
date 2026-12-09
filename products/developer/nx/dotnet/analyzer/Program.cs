using System.Collections.Generic;
using System.Globalization;
using System.Text.Json;
using Microsoft.Build.Framework;
using Microsoft.Build.Locator;
using Microsoft.Build.Logging;
using BuildScope = (int Project, int Target);

namespace MsbuildAnalyzer;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record Outcome(bool Success, string TerminalOutput, long StartTime, long EndTime);
internal sealed record BatchOutcome(ImmutableDictionary<string, Outcome> Projects, string BatchErrors);

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class Program {
    private const string PropertyTracking = "MsBuildLogPropertyTracking";
    private const int EnvironmentVariableRead = 1 << 2;
    private const int UninitializedPropertyRead = 1 << 3;
    internal static readonly JsonSerializerOptions s_json = new(JsonSerializerDefaults.Web) { RespectNullableAnnotations = true, RespectRequiredConstructorParameters = true };

    public static int Main(string[] args) =>
        (args switch {
            ["upgrade", var solution] => Upgraded(solution, dry: false),
            ["upgrade", var solution, "--dry-run"] => Upgraded(solution, dry: true),
            ["results", var root, var log] => Registered(Path.GetFullPath(root), () => IO.lift(() => Results(Path.GetFullPath(log)))),
            [var root] => from _ in IO.lift(static () => Environment.SetEnvironmentVariable(PropertyTracking, string.Create(CultureInfo.InvariantCulture, $"{EnvironmentVariableRead | UninitializedPropertyRead}")))
                          from code in Registered(Path.GetFullPath(root), () => IO.lift(() => Write(Path.GetFullPath(root))))
                          select code,
            _ => IO.fail<int>(Error.New("Usage: MsbuildAnalyzer <workspace-root>, with workspace-relative files on stdin, one per line, or MsbuildAnalyzer upgrade <solution> [--dry-run], or MsbuildAnalyzer results <workspace-root> <binlog>")),
        }).RunSafe().IfFail(static error => {
            Console.Error.WriteLine(error.Message);
            return 1;
        });

    private static IO<int> Upgraded(string solution, bool dry) =>
        Path.GetFullPath(solution) is var path && Path.GetDirectoryName(path) is { } root
            ? Registered(root, () => Catalog.Upgrade(root, path, dry))
            : IO.fail<int>(Error.New($"{solution} names no folder"));

    private static IO<int> Registered(string root, Func<IO<int>> run) =>
        from sdk in IO.lift(() => toSeq(MSBuildLocator.QueryVisualStudioInstances(new VisualStudioInstanceQueryOptions { DiscoveryTypes = DiscoveryType.DotNetSdk, WorkingDirectory = root })).Head.ToFin(Error.New($"No .NET SDK resolves from {root}")))
        from _ in IO.lift(() => MSBuildLocator.RegisterInstance(sdk))
        from code in run()
        select code;

    private static int Write(string root) {
        Console.Out.Write(JsonSerializer.Serialize(Workspace.Analyze(root, toSeq(Console.In.ReadToEnd().Split('\n', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries))), s_json));
        return 0;
    }

    private static int Results(string log) {
        using BuildEventArgsReader reader = BinaryLogReplayEventSource.OpenBuildEventsReader(log);
        Seq<BuildEventArgs> raised = toSeq(LanguageExt.List.unfold(reader, static held => Optional(held.Read()).Map(read => (read, held)))).Strict();
        FrozenDictionary<int, ProjectStartedEventArgs> started = raised
            .Choose(static read => read is ProjectStartedEventArgs { BuildEventContext: { } at } begun ? Some((at.ProjectContextId, Event: begun)) : None)
            .AsEnumerable()
            .ToFrozenDictionary(static begun => begun.ProjectContextId, static begun => begun.Event);
        FrozenDictionary<BuildScope, TargetStartedEventArgs> targets = raised
            .Choose(static read => read is TargetStartedEventArgs { BuildEventContext: { } at } begun ? Some((Key: Scope(at), Event: begun)) : None)
            .AsEnumerable()
            .ToFrozenDictionary(static begun => begun.Key, static begun => begun.Event);
        FrozenSet<int> requested = started
            .Where(row => row.Value.ParentProjectBuildEventContext is { } parent
                && started.TryGetValue(parent.ProjectContextId, out ProjectStartedEventArgs? root)
                && root.ParentProjectBuildEventContext?.ProjectContextId == BuildEventContext.InvalidProjectContextId
                && targets.TryGetValue(Scope(parent), out TargetStartedEventArgs? target)
                && target.TargetName.Equals(row.Value.TargetNames, StringComparison.OrdinalIgnoreCase))
            .Select(static row => row.Key)
            .ToFrozenSet();
        ILookup<(int Project, string Name), BuildScope> named = targets.ToLookup(static row => (row.Key.Project, row.Value.TargetName.ToUpperInvariant()), static row => row.Key);
        IEnumerable<BuildScope> CallingTargets(BuildScope scope, string? target) =>
            target is null ? [] : named[(scope.Project, target.ToUpperInvariant())];
        ILookup<BuildScope, BuildScope> links = raised
            .Choose(static read => read is ProjectStartedEventArgs { BuildEventContext: { } at, ParentProjectBuildEventContext: { ProjectContextId: not BuildEventContext.InvalidProjectContextId } parent }
                ? Some((From: ProjectScope(at.ProjectContextId), To: Scope(parent)))
                : None)
            .AsEnumerable()
            .Concat(from target in targets
                    from parent in CallingTargets(target.Key, target.Value.ParentTarget)
                    select (From: target.Key, To: parent))
            .Concat(from skipped in raised.Choose(static read => read is TargetSkippedEventArgs { OriginalBuildEventContext: { } original, BuildEventContext: { } at } cached
                        ? Some((Original: Scope(original), Here: Scope(at), cached.ParentTarget))
                        : None)
                    from caller in CallingTargets(skipped.Here, skipped.ParentTarget).DefaultIfEmpty(ProjectScope(skipped.Here.Project))
                    select (From: skipped.Original, To: caller))
            .ToLookup(static link => link.From, static link => link.To);
        ILookup<Option<int>, (bool Error, string Text)> lines = raised
            .Choose(static read => read switch {
                BuildErrorEventArgs error => Some((error.BuildEventContext, Line: (Error: true, Text: string.Create(CultureInfo.InvariantCulture, $"{error.File}({error.LineNumber},{error.ColumnNumber}): error {error.Code}: {error.Message}")))),
                BuildWarningEventArgs warning => Some((warning.BuildEventContext, Line: (Error: false, Text: string.Create(CultureInfo.InvariantCulture, $"{warning.File}({warning.LineNumber},{warning.ColumnNumber}): warning {warning.Code}: {warning.Message}")))),
                _ => None,
            })
            .AsEnumerable()
            .SelectMany(said => Owners(said.BuildEventContext, links, requested).Select(Some).DefaultIfEmpty(), static (said, owner) => (Owner: owner, said.Line))
            .ToLookup(static said => said.Owner, static said => said.Line);
        ImmutableDictionary<string, Outcome> projects = raised
            .Choose(read => read is ProjectFinishedEventArgs { ProjectFile: { } project, BuildEventContext: { } at } finished && requested.Contains(at.ProjectContextId) ? Some((Project: project, at.ProjectContextId, finished.Succeeded, finished.Timestamp)) : None)
            .AsEnumerable()
            .GroupBy(static finished => finished.Project, StringComparer.Ordinal)
            .Select(group => (group.Key, Finished: group, Lines: group.SelectMany(finished => lines[Some(finished.ProjectContextId)]).ToImmutableArray(), Succeeded: group.All(static finished => finished.Succeeded)))
            .Where(static group => group.Succeeded || group.Lines.Any(static line => line.Error))
            .ToImmutableDictionary(
                static group => group.Key,
                group => new Outcome(
                    group.Succeeded && !group.Lines.Any(static line => line.Error),
                    string.Join('\n', group.Lines.Select(static line => line.Text).Distinct(StringComparer.Ordinal)),
                    new DateTimeOffset(group.Finished.Min(finished => started[finished.ProjectContextId].Timestamp)).ToUnixTimeMilliseconds(),
                    new DateTimeOffset(group.Finished.Max(static finished => finished.Timestamp)).ToUnixTimeMilliseconds()),
                StringComparer.Ordinal);
        string batchErrors = string.Join('\n', lines[None].Where(static line => line.Error).Select(static line => line.Text).Distinct(StringComparer.Ordinal));
        Console.Out.Write(JsonSerializer.Serialize(new BatchOutcome(projects, batchErrors), s_json));
        return 0;
    }

    private static IEnumerable<int> Owners(BuildEventContext? context, ILookup<BuildScope, BuildScope> links, FrozenSet<int> requested) {
        if (context is null) yield break;
        System.Collections.Generic.HashSet<BuildScope> visited = [];
        Stack<BuildScope> pending = new([Scope(context)]);
        while (pending.TryPop(out BuildScope scope)) {
            if (!visited.Add(scope)) continue;
            if (scope.Target != BuildEventContext.InvalidTargetId) pending.Push(ProjectScope(scope.Project));
            else if (requested.Contains(scope.Project)) yield return scope.Project;
            foreach (BuildScope next in links[scope]) pending.Push(next);
        }
    }

    private static BuildScope Scope(BuildEventContext at) => (at.ProjectContextId, at.TargetId);

    private static BuildScope ProjectScope(int project) => (project, BuildEventContext.InvalidTargetId);
}

using System.Globalization;
using System.Text.Json;
using Microsoft.Build.Framework;
using Microsoft.Build.Locator;
using Microsoft.Build.Logging;

namespace MsbuildAnalyzer;

// --- [MODELS] ---------------------------------------------------------------------------

internal sealed record Outcome(bool Success, string TerminalOutput, long StartTime, long EndTime);

// --- [COMPOSITION] ----------------------------------------------------------------------

internal static class Program {
    private const string PropertyTracking = "MsBuildLogPropertyTracking";
    private const int EnvironmentVariableRead = 1 << 2;
    private const int UninitializedPropertyRead = 1 << 3;
    internal static readonly JsonSerializerOptions Json = new(JsonSerializerDefaults.Web) { RespectNullableAnnotations = true, RespectRequiredConstructorParameters = true };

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
        Console.Out.Write(JsonSerializer.Serialize(Workspace.Analyze(root, toSeq(Console.In.ReadToEnd().Split('\n', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries))), Json));
        return 0;
    }

    private static int Results(string log) {
        using BuildEventArgsReader reader = BinaryLogReplayEventSource.OpenBuildEventsReader(log);
        Seq<BuildEventArgs> raised = toSeq(LanguageExt.List.unfold(reader, static held => Optional(held.Read()).Map(read => (read, held)))).Strict();
        ILookup<string, (bool Error, string Text)> lines = raised
            .Choose(static read => read switch {
                BuildErrorEventArgs { ProjectFile: { } project } error => Some((Project: project, Line: (Error: true, Text: string.Create(CultureInfo.InvariantCulture, $"{error.File}({error.LineNumber},{error.ColumnNumber}): error {error.Code}: {error.Message}")))),
                BuildWarningEventArgs { ProjectFile: { } project } warning => Some((Project: project, Line: (Error: false, Text: string.Create(CultureInfo.InvariantCulture, $"{warning.File}({warning.LineNumber},{warning.ColumnNumber}): warning {warning.Code}: {warning.Message}")))),
                _ => None,
            })
            .AsEnumerable()
            .ToLookup(static said => said.Project, static said => said.Line, StringComparer.Ordinal);
        ILookup<string, DateTime> started = raised
            .Choose(static read => read is ProjectStartedEventArgs { ProjectFile: { } project } begun ? Some((Project: project, begun.Timestamp)) : None)
            .AsEnumerable()
            .ToLookup(static begun => begun.Project, static begun => begun.Timestamp, StringComparer.Ordinal);
        FrozenDictionary<(int Project, int Target), string> targets = raised
            .Choose(static read => read is TargetStartedEventArgs { BuildEventContext: { } at } begun ? Some((Key: (at.ProjectContextId, at.TargetId), begun.TargetName)) : None)
            .AsEnumerable()
            .ToFrozenDictionary(static begun => begun.Key, static begun => begun.TargetName);
        FrozenSet<int> roots = raised
            .Choose(static read => read is ProjectStartedEventArgs { ParentProjectBuildEventContext.ProjectContextId: BuildEventContext.InvalidProjectContextId, BuildEventContext: { } at } ? Some(at.ProjectContextId) : None)
            .AsEnumerable()
            .ToFrozenSet();
        FrozenSet<int> requested = raised
            .Choose(read => read is ProjectStartedEventArgs { ParentProjectBuildEventContext: { } parent, BuildEventContext: { } at } begun
                && roots.Contains(parent.ProjectContextId)
                && targets.TryGetValue((parent.ProjectContextId, parent.TargetId), out string? named)
                && named.Equals(begun.TargetNames, StringComparison.OrdinalIgnoreCase)
                    ? Some(at.ProjectContextId)
                    : None)
            .AsEnumerable()
            .ToFrozenSet();
        Console.Out.Write(JsonSerializer.Serialize(
            raised
                .Choose(read => read is ProjectFinishedEventArgs { ProjectFile: { } project, BuildEventContext: { } at } finished && requested.Contains(at.ProjectContextId) ? Some((Project: project, finished.Succeeded, finished.Timestamp)) : None)
                .AsEnumerable()
                .GroupBy(static finished => finished.Project, StringComparer.Ordinal)
                .Where(finished => finished.All(static each => each.Succeeded) || lines[finished.Key].Any(static line => line.Error))
                .ToDictionary(
                    static finished => finished.Key,
                    finished => new Outcome(finished.All(static each => each.Succeeded), string.Join('\n', lines[finished.Key].Select(static line => line.Text).Distinct(StringComparer.Ordinal)), new DateTimeOffset(started[finished.Key].Min()).ToUnixTimeMilliseconds(), new DateTimeOffset(finished.Max(static each => each.Timestamp)).ToUnixTimeMilliseconds()),
                    StringComparer.Ordinal),
            Json));
        return 0;
    }
}

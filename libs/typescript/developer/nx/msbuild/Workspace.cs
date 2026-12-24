using Microsoft.Build.Construction;
using Microsoft.Build.Definition;
using Microsoft.Build.Evaluation;
using Microsoft.Build.Evaluation.Context;
using Microsoft.Build.Execution;
using Microsoft.Build.FileSystem;
using Microsoft.Build.Framework;
using Microsoft.Build.Graph;
using NuGet.Configuration;
using NuGet.Packaging.Core;
using NuGet.ProjectModel;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Text.RegularExpressions;

namespace MsbuildAnalyzer;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record Reference(string Root, string Declared, bool Linked, bool Copied, bool NamedOutput);

internal sealed record Implicit(string Name, bool Linked, bool Copied);

internal sealed record Package(string Id, string Version, string Hash, bool Direct, ImmutableArray<string> Dependencies);

internal sealed record Tracking(string Shipped, string Unshipped);

internal sealed record Mode(string Configuration, ImmutableArray<string> Outputs, ImmutableArray<string> Published, ImmutableArray<string> Documents, string Packed);

internal sealed record Benchmark(string Configuration, string Framework, string Platform, ImmutableArray<string> Arguments, string Suite);

internal sealed record Node(
    string File,
    string Name,
    string ProjectType,
    string Language,
    string Platform,
    string TargetExt,
    bool Test,
    string? TestHost,
    string? BenchHost,
    ImmutableArray<Benchmark> Benchmarks,
    bool Packable,
    bool Publishable,
    bool Portable,
    string? Version,
    Mode Evaluated,
    ImmutableArray<Mode> Declared,
    ImmutableArray<Reference> References,
    ImmutableArray<string> Inputs,
    ImmutableArray<string> Imports,
    ImmutableArray<string> TestInputs,
    ImmutableArray<string> Supplied,
    ImmutableArray<string> Assemblies,
    ImmutableArray<string> Bases,
    ImmutableArray<Package> Packages,
    ImmutableArray<string> Locks,
    ImmutableArray<string> Restored,
    string TestResults,
    ImmutableArray<string> Platforms,
    ImmutableArray<Implicit> Implicit,
    ImmutableArray<string> NativeAssets,
    ImmutableArray<string> NativeRuntimes,
    ImmutableArray<string> TestPackages,
    ImmutableArray<string> Environment,
    ImmutableArray<string> Runtime,
    ImmutableArray<string> ExternalPaths,
    ImmutableArray<string> Checks,
    string Artifacts,
    string ArtifactsName,
    Tracking? Releases);

internal sealed record Failure(string File, string Message);

internal sealed record Location(Seq<string> Build, Seq<string> NuGet) {
    public Seq<string> Loaded => Build + NuGet;
}

internal sealed record Solution(ImmutableArray<string> Members, ImmutableArray<string> Inputs, ImmutableArray<string> Upgrade, ImmutableArray<string> Configurations);

internal sealed record Report(ImmutableArray<Node> Nodes, ImmutableDictionary<string, Solution> Solutions, ImmutableArray<Failure> Failures, ImmutableArray<string> Probed, ImmutableArray<string> Variables);

internal sealed class Probing : MSBuildFileSystemBase {
    private readonly ConcurrentDictionary<string, Unit> _probed = new(StringComparer.Ordinal);

    public Seq<string> Probed => toSeq(_probed.Keys).Strict();

    public override bool FileExists(string path) => Probe(path, base.FileExists(path));

    public override bool DirectoryExists(string path) => Probe(path, base.DirectoryExists(path));

    public override bool FileOrDirectoryExists(string path) => Probe(path, base.FileOrDirectoryExists(path));

    private bool Probe(string path, bool exists) {
        _probed.TryAdd(Path.GetFullPath(path), unit);
        return exists;
    }
}

internal sealed class Reads : ILogger {
    private readonly ConcurrentDictionary<int, string> _evaluated = new();
    private readonly ConcurrentDictionary<int, ConcurrentDictionary<string, bool>> _read = new();

    LoggerVerbosity ILogger.Verbosity { get => LoggerVerbosity.Diagnostic; set { } }

    string? ILogger.Parameters { get => null; set { } }

    public IEnumerable<string> Read => _read.Values.SelectMany(static variables => variables.Keys).Distinct(StringComparer.OrdinalIgnoreCase);

    public ILookup<string, string> Inherited => _evaluated
        .SelectMany(project => Variables(project.Key).Where(static variable => variable.Value).Select(variable => (File: project.Value, Name: variable.Key)))
        .ToLookup(static variable => variable.File, static variable => variable.Name, StringComparer.OrdinalIgnoreCase);

    private ConcurrentDictionary<string, bool> Variables(int evaluation)
        => _read.GetOrAdd(evaluation, static _ => new(StringComparer.OrdinalIgnoreCase));

    public void Initialize(IEventSource eventSource) => eventSource.AnyEventRaised += (_, raised) => Track(raised);

    public void Shutdown() { }

    private void Track(BuildEventArgs raised)
        => _ = raised switch {
            ProjectEvaluationStartedEventArgs { ProjectFile: { } evaluated } started => _evaluated.TryAdd(Evaluation(started), Path.GetFullPath(evaluated)),
            EnvironmentVariableReadEventArgs environment => Variables(Evaluation(environment)).AddOrUpdate(environment.EnvironmentVariableName, addValue: true, static (_, _) => true),
            UninitializedPropertyReadEventArgs property => Variables(Evaluation(property)).TryAdd(property.PropertyName, value: false),
            _ => false,
        };

    private static int Evaluation(BuildEventArgs raised) => raised.BuildEventContext?.EvaluationId ?? BuildEventContext.InvalidEvaluationId;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static partial class Workspace {
    public static readonly ImmutableDictionary<string, string> Defaults = Seq("EnableDefaultEmbeddedResourceItems", "EnableDefaultNoneItems", "EnableDefaultContentItems")
        .Fold(ImmutableDictionary.Create<string, string>(StringComparer.OrdinalIgnoreCase), static (held, name) => held.SetItem(name, "false"));

    private static readonly FrozenSet<string> s_projects = FrozenSet.Create(StringComparer.OrdinalIgnoreCase, ".csproj", ".fsproj", ".vbproj");
    private static readonly FrozenSet<string> s_solutions = FrozenSet.Create(StringComparer.OrdinalIgnoreCase, ".sln", ".slnx");

    [GeneratedRegex("""--file-name[=:\s]\s*"?(?<name>[^\s"]+)"?""", RegexOptions.None, matchTimeoutMilliseconds: 1000)]
    private static partial Regex FileName { get; }

    [GeneratedRegex("""\bIsOS\w+\(|\$\(OS\)|\$\(NETCoreSdk\w*RuntimeIdentifier\)|\bRuntimeInformation\b""", RegexOptions.IgnoreCase | RegexOptions.CultureInvariant, matchTimeoutMilliseconds: 1000)]
    private static partial Regex HostTest { get; }

    [GeneratedRegex("""\$\(\s*MSBuildThisFile\w*\s*\)""", RegexOptions.IgnoreCase | RegexOptions.CultureInvariant, matchTimeoutMilliseconds: 1000)]
    private static partial Regex ThisFile { get; }

    // --- [ANALYSIS]

    public static Report Analyze(string root, ILookup<string, string> inherited, Seq<string> files) {
        Probing probing = new();
        Reads reads = new();
        EvaluationContext context = EvaluationContext.Create(EvaluationContext.SharingPolicy.Shared, probing);
        using ProjectCollection collection = new(globalProperties: null, loggers: [reads], ToolsetDefinitionLocations.Default);
        using ProjectCollection definitions = new(globalProperties: null, loggers: null, ToolsetDefinitionLocations.Default);
        Func<string, ProjectInstance> definition = memoUnsafe((string file) => ProjectInstance.FromProjectRootElement(ProjectRootElement.Create(file, definitions), new ProjectOptions { ProjectCollection = definitions }));
        Seq<string> projects = files.Filter(static file => s_projects.Contains(Path.GetExtension(file)));
        Seq<string> solutions = files.Filter(static file => s_solutions.Contains(Path.GetExtension(file)));
        using SettingsLoadingContext loading = new();
        Func<string, Seq<string>> enumerate = memoUnsafe((string at) => Directory.Exists(at) ? toSeq(Directory.EnumerateFiles(at)).Strict() : Seq<string>());
        Func<string, Fin<Location>> locate = memoUnsafe((string folder) => Try.lift(() => Walk(root, folder, enumerate, Settings.LoadDefaultSettings(folder, configFileName: null, new XPlatMachineWideSetting(), loading))).Run());
        Seq<(string File, Fin<(Node Node, Seq<string> Owned, Seq<string> References)> Result)> read =
            toSeq(LanguageExt.List.unfold(
                (Seen: projects.ToFrozenSet(StringComparer.OrdinalIgnoreCase), Frontier: projects),
                step => {
                    if (step.Frontier.IsEmpty)
                        return None;
                    Seq<(string File, Fin<(Node Node, Seq<string> Owned, Seq<string> References)> Result)> batch =
                        EvaluateWave(root, step.Frontier, locate, probing, context, collection, definition);
                    Seq<string> next = toSeq(batch
                        .Bind(static held => held.Result.Match(Succ: static evaluated => evaluated.References, Fail: static _ => Seq<string>()))
                        .Filter(file => !step.Seen.Contains(file) && probing.FileExists(Path.GetFullPath(Path.Combine(root, file))))
                        .AsEnumerable()
                        .Distinct(StringComparer.OrdinalIgnoreCase))
                        .Strict();
                    return Some((batch, (Seen: step.Seen.Union(next, StringComparer.OrdinalIgnoreCase).ToFrozenSet(StringComparer.OrdinalIgnoreCase), Frontier: next)));
                }))
                .Bind(identity)
                .Strict();
        Seq<string> owned = read.Bind(static held => held.Result.Match(Succ: static evaluated => evaluated.Owned, Fail: static _ => Seq<string>()));
        Seq<(string File, Fin<Solution> Result)> listedSolutions = solutions
            .Map(file => (File: file, Result: ReadSolution(root, file, locate, probing, context, collection))).Strict();
        collection.UnregisterAllLoggers();
        ILookup<string, string> consumed = reads.Inherited;
        IEnumerable<string> registered = Environment.GetEnvironmentVariables().Keys.Cast<string>().Where(name => !inherited.Contains(name));
        return new Report(
            [.. read.Choose(static held => held.Result.ToOption().Map(static evaluated => evaluated.Node)).Map(node => node with {
                Environment = [.. node.Environment.Concat(consumed[Path.GetFullPath(Path.Combine(root, node.File))].SelectMany(name => inherited[name])).Distinct(StringComparer.Ordinal).Order(StringComparer.Ordinal)],
            })],
            listedSolutions.Choose(static held => held.Result.ToOption().Map(solution => (held.File, Solution: solution))).AsEnumerable().ToImmutableDictionary(static held => held.File, static held => held.Solution, StringComparer.Ordinal),
            [.. read.Choose(static held => held.Result.Match(Succ: static _ => None, Fail: error => Some(new Failure(held.File, error.Message))))
                + listedSolutions.Choose(static held => held.Result.Match(Succ: static _ => None, Fail: error => Some(new Failure(held.File, error.Message))))],
            [.. probing.Probed.Filter(probe => !owned.Exists(at => probe.Equals(Path.TrimEndingDirectorySeparator(at), StringComparison.OrdinalIgnoreCase) || Under(probe, at))).Order(StringComparer.Ordinal)],
            [.. reads.Read.Except(registered, StringComparer.OrdinalIgnoreCase).Order(StringComparer.OrdinalIgnoreCase)]);
    }

    private static Seq<(string File, Fin<(Node Node, Seq<string> Owned, Seq<string> References)> Result)> EvaluateWave(
        string root,
        Seq<string> frontier,
        Func<string, Fin<Location>> locate,
        Probing probing,
        EvaluationContext context,
        ProjectCollection collection,
        Func<string, ProjectInstance> definition) {
        FrozenDictionary<string, Fin<Location>> located = frontier
            .Choose(file => Optional(Path.GetDirectoryName(Path.GetFullPath(Path.Combine(root, file)))))
            .Distinct(StringComparer.OrdinalIgnoreCase)
            .AsEnumerable()
            .ToFrozenDictionary(static folder => folder, locate, StringComparer.OrdinalIgnoreCase);
        return toSeq(frontier.AsParallel().AsOrdered().Select(file => (file, Try.lift(() => Evaluate(root, file, located, probing, context, collection, definition)).Run()))).Strict();
    }

    private static Fin<(Node Node, Seq<string> Owned, Seq<string> References)> Evaluate(
        string root,
        string file,
        FrozenDictionary<string, Fin<Location>> located,
        Probing probing,
        EvaluationContext context,
        ProjectCollection collection,
        Func<string, ProjectInstance> definition) {
        string path = Path.GetFullPath(Path.Combine(root, file));
        string folder = Path.GetDirectoryName(path.AsSpan()).ToString();
        ProjectInstance outer = Load(path, Defaults, context, collection);
        string defaultConfiguration = outer.GetPropertyValue("Configuration");
        Seq<ProjectInstance> Inner(ProjectInstance parent, ImmutableDictionary<string, string> properties)
            => Listed(parent, "TargetFrameworks") is { IsEmpty: false } listed && parent.GetPropertyValue("TargetFramework").Length is 0
                ? listed.Map(framework => Load(path, properties.SetItem("TargetFramework", framework), context, collection))
                : Seq(parent);
        Seq<ProjectInstance> evaluated = Inner(outer, Defaults);
        Seq<(string Configuration, Seq<ProjectInstance> Instances)> declared = Listed(outer, "Configurations")
            .Filter(mode => !mode.Equals(defaultConfiguration, StringComparison.OrdinalIgnoreCase))
            .Map(mode => {
                ImmutableDictionary<string, string> properties = Defaults.SetItem("Configuration", mode);
                return (mode, Inner(Load(path, properties, context, collection), properties));
            });
        Seq<ProjectInstance> instances = (Seq(outer) + evaluated + declared.Bind(static mode => mode.Instances)).Distinct();
        static bool IsTest(ProjectInstance instance)
            => Flag(instance, "IsTestProject") || Flag(instance, "IsTestingPlatformApplication") || (instance.GetPropertyValue("IsTestProject").Length is 0
                && toSeq(instance.GetItems("PackageReference")).Exists(static item => item.EvaluatedInclude.Equals("Microsoft.NET.Test.Sdk", StringComparison.OrdinalIgnoreCase)
                    || item.EvaluatedInclude.Equals("Microsoft.Testing.Platform", StringComparison.OrdinalIgnoreCase)
                    || item.EvaluatedInclude.Equals("Microsoft.Testing.Platform.MSBuild", StringComparison.OrdinalIgnoreCase)));
        string Placed(string output) => Relative(root, Path.GetFullPath(Path.Combine(folder, output)));
        static string Assembly(ProjectInstance instance)
            => Flag(instance, "ProduceReferenceAssembly") switch {
                true when Flag(instance, "SkipCopyBuildProduct") || instance.GetPropertyValue("CopyBuildOutputToOutputDirectory").Equals("false", StringComparison.OrdinalIgnoreCase)
                    => toSeq(instance.GetItems("IntermediateRefAssembly")).Head.Map(static item => item.GetMetadataValue("FullPath")).IfNone(() => ProjectPath(instance, "TargetPath")),
                true when instance.GetPropertyValue("TargetRefPath").Length > 0 => ProjectPath(instance, "TargetRefPath"),
                _ => ProjectPath(instance, "TargetPath"),
            };
        static Seq<string> Written(ProjectInstance instance) {
            string output = ProjectPath(instance, "OutputPath");
            string intermediate = ProjectPath(instance, "IntermediateOutputPath");
            Seq<string> copied =
                from type in Seq("Compile", "Content", "EmbeddedResource", "None")
                from item in toSeq(instance.GetItems(type))
                where item.GetMetadataValue("CopyToOutputDirectory") is not ("" or "Never")
                select item.GetMetadataValue("FullPath");
            Seq<string> host = Flag(instance, "UseAppHost") ? Seq(Path.Combine(intermediate, $"apphost{instance.GetPropertyValue("_NativeExecutableExtension")}")) : Seq<string>();
            return Seq(output).Filter(folder => !Under(ProjectPath(instance, "ProjectAssetsFile"), folder) && !Under(Extensions(instance), folder))
                + (Seq(Assembly(instance)) + host + copied.Filter(file => Under(file, intermediate)) + toSeq(instance.GetItems("NxOutput")).Map(static item => item.GetMetadataValue("FullPath")))
                    .Filter(file => !Under(file, output));
        }

        Mode Described(string configuration, Seq<ProjectInstance> held)
            => new(
            configuration,
            [.. held.Bind(Written).Map(Placed).Distinct().Order(StringComparer.Ordinal)],
            [.. held.Filter(static instance => Flag(instance, "IsPublishable")).Map(static instance => instance.GetPropertyValue("PublishDir")).Map(Placed).Distinct().Order(StringComparer.Ordinal)],
            [.. held
                .Filter(static instance => instance.GetPropertyValue("OpenApiDocumentsDirectory").Length > 0 && !instance.GetPropertyValue("OpenApiGenerateDocumentsOnBuild").Equals("false", StringComparison.OrdinalIgnoreCase))
                .Map(static instance => (
                    Instance: instance,
                    Directory: ProjectPath(instance, "OpenApiDocumentsDirectory"),
                    Stem: FileName.Match(instance.GetPropertyValue("OpenApiGenerateDocumentsOptions")).Groups.GetValueOrDefault("name") is { Success: true } stem ? stem.Value : instance.GetPropertyValue("MSBuildProjectName")))
                .Filter(documents => !Under(documents.Directory, ProjectPath(documents.Instance, "OutputPath")) && !instances.Exists(instance => Under(documents.Directory, Extensions(instance))))
                .Bind(static documents => Seq(Path.Combine(documents.Directory, $"{documents.Stem}.json"), Path.Combine(documents.Directory, $"{documents.Stem}_*.json")))
                .Filter(documents => Under(documents, root))
                .Map(Placed)
                .Distinct()
                .Order(StringComparer.Ordinal)],
            Placed(held.Head.IfNone(outer).GetPropertyValue("PackageOutputPath")));
        Seq<string> imports =
            from instance in instances
            from import in toSeq(instance.ImportPaths)
            where !Under(import, Extensions(instance))
            select import;
        Seq<string> bases = Seq("BaseOutputPath", "BaseIntermediateOutputPath").Map(name => ProjectPath(outer, name));
        Seq<string> inside = imports.Filter(import => Under(import, root)).Map(import => Relative(root, import));
        Seq<string> catalogs = instances
            .Map(static instance => instance.GetPropertyValue("DirectoryPackagesPropsPath"))
            .Filter(static at => at.Length > 0)
            .Map(Path.GetFullPath)
            .Distinct()
            .Filter(at => imports.Exists(import => import.Equals(at, StringComparison.OrdinalIgnoreCase)));
        Seq<string> Held(Seq<string> files)
            => files
                .Filter(input => Under(input, root) && !Under(input, folder) && !bases.Exists(at => Under(input, at)) && !catalogs.Exists(at => at.Equals(input, StringComparison.OrdinalIgnoreCase)) && probing.FileExists(input))
                .Map(input => Relative(root, input));
        Seq<string> Items(Seq<string> types)
            => from instance in instances
               from type in types
               from item in toSeq(instance.GetItems(type))
               select item.GetMetadataValue("FullPath");
        Seq<(string Runtime, bool Loaded, string Path)> natives =
            (from instance in instances
             from asset in toSeq(instance.GetItems("NativeAsset"))
             let runtime = asset.GetMetadataValue("RuntimeIdentifier")
             select (runtime, runtime.Equals(instance.GetPropertyValue("_NativeRuntimeIdentifier"), StringComparison.OrdinalIgnoreCase), asset.GetMetadataValue("FullPath"))).Strict();
        Seq<string> content = Items(Seq("EmbeddedResource", "Content", "None"));
        static bool Kept(ProjectItemInstance item, string metadata) => !item.GetMetadataValue(metadata).Equals("false", StringComparison.OrdinalIgnoreCase);
        ImmutableArray<string> Stated(string type)
            => [.. instances.Bind(instance => toSeq(instance.GetItems(type))).Map(static item => item.EvaluatedInclude).Distinct().Order(StringComparer.Ordinal)];
        Seq<string> locks = instances.Map(LockFile).Distinct().Filter(probing.FileExists);
        Seq<string> hosted = instances.Bind(static instance => Seq(instance.GetPropertyValue("NuGetPackageRoot"), instance.GetPropertyValue("NetCoreRoot"))).Filter(static at => at.Length > 0).Distinct();
        ProjectInstance primary = evaluated.Head.IfNone(outer);
        ProjectRootElement stated = ProjectRootElement.Open(path, collection);
        string outputType = primary.GetPropertyValue("OutputType");
        string projectType = outputType.Equals("Exe", StringComparison.OrdinalIgnoreCase) || outputType.Equals("WinExe", StringComparison.OrdinalIgnoreCase) ? "application" : "library";
        string? testHost = instances.Map(static instance => instance.GetPropertyValue("TestHost").Trim()).Find(static value => value.Length > 0).ValueUnsafe();
        string? benchHost = instances.Map(static instance => instance.GetPropertyValue("BenchHost").Trim()).Find(static value => value.Length > 0).ValueUnsafe();
        Seq<ProjectItemInstance> projectReferences = instances.Bind(static instance => toSeq(instance.GetItems("ProjectReference"))).Strict();
        Seq<string> referencedFiles = toSeq(projectReferences
            .Map(static reference => reference.GetMetadataValue("FullPath"))
            .Filter(fullPath => fullPath.Length > 0 && Under(fullPath, root) && s_projects.Contains(Path.GetExtension(fullPath)))
            .Map(fullPath => Relative(root, fullPath))
            .AsEnumerable()
            .Distinct(StringComparer.OrdinalIgnoreCase))
            .Strict();
        return (located.GetValueOrDefault(folder) ?? Error.New($"{folder} holds no located settings")).Map(held => (
            new Node(
                file.Replace('\\', '/'),
                outer.GetPropertyValue(Flag(outer, "IsPackable") ? "PackageId" : "MSBuildProjectName"),
                projectType,
                primary.GetPropertyValue("Language"),
                outer.GetPropertyValue("Platform"),
                primary.GetPropertyValue("TargetExt"),
                instances.Exists(IsTest),
                testHost,
                benchHost,
                [.. instances
                    .Filter(static instance => Flag(instance, "Optimize")
                        && instance.GetPropertyValue("OutputType").Equals("Exe", StringComparison.OrdinalIgnoreCase)
                        && instance.GetPropertyValue("TargetFramework").Length > 0
                        && !instance.GetPropertyValue("_IsHostTargetFramework").Equals("false", StringComparison.OrdinalIgnoreCase)
                        && toSeq(instance.GetItems("PackageReference")).Exists(static item => item.EvaluatedInclude.Equals("BenchmarkDotNet", StringComparison.OrdinalIgnoreCase)))
                    .Map(static instance => new Benchmark(
                        instance.GetPropertyValue("Configuration"),
                        instance.GetPropertyValue("TargetFramework"),
                        instance.ExpandString("$([MSBuild]::GetTargetPlatformIdentifier('$(TargetFramework)'))"),
                        [.. instance.GetPropertyValue("NxBenchArguments").Split([';', ' ', '\t', '\r', '\n'], StringSplitOptions.RemoveEmptyEntries)],
                        instance.GetPropertyValue("NxBenchSuite").Trim()))
                    .AsEnumerable()
                    .DistinctBy(static benchmark => (benchmark.Configuration, benchmark.Framework))],
                Flag(outer, "IsPackable"),
                Flag(outer, "IsPublishable"),
                evaluated.ForAll(static instance => Flag(instance, "IsRidAgnostic")) && !HostTest.IsMatch(stated.RawXml),
                stated.Properties.Any(static property => property.Name.Equals("Version", StringComparison.Ordinal)) ? outer.GetPropertyValue("Version") : null,
                Described(defaultConfiguration, evaluated),
                [.. declared.Map(mode => Described(mode.Configuration, mode.Instances))],
                [.. projectReferences
                    .Choose(reference => Optional(Path.GetDirectoryName(reference.GetMetadataValue("FullPath"))).Map(referenced => new Reference(
                        Relative(root, referenced),
                        Relative(root, reference.GetMetadataValue("DefiningProjectFullPath")),
                        Kept(reference, "ReferenceOutputAssembly"),
                        Kept(reference, "Private"),
                        !string.IsNullOrEmpty(reference.GetMetadataValue("OutputItemType")))))
                    .Distinct()],
                [.. Held(imports
                        .Append(content)
                        .Append(Items(Seq("Compile", "AdditionalFiles", "PotentialEditorConfigFiles", "GlobalAnalyzerConfigFiles", "UpToDateCheckInput")))
                        .Append(from instance in instances
                                from target in toSeq(instance.Targets.Values)
                                let escaped = target.Inputs.Replace("%", ProjectCollection.Escape("%"), StringComparison.Ordinal)
                                let inputs = instance.ExpandString(ThisFile.Replace(escaped, reference => ProjectCollection.Escape(ProjectCollection.Escape(definition(target.FullPath).ExpandString(reference.Value)))))
                                from input in toSeq(inputs.Split(';', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries))
                                select Path.GetFullPath(ProjectCollection.Unescape(input), instance.Directory)))
                    .Append(held.Loaded)
                    .Distinct()
                    .Order(StringComparer.Ordinal)],
                [.. (inside + held.Loaded).Distinct().Order(StringComparer.Ordinal)],
                [.. Held(imports + content).Append(held.Loaded).Distinct().Order(StringComparer.Ordinal)],
                [.. (from instance in instances
                     from item in toSeq(instance.GetItems("None"))
                     where item.GetMetadataValue("Pack").Equals("true", StringComparison.OrdinalIgnoreCase) && item.GetMetadataValue("PackagePath").Replace('\\', '/').StartsWith("buildTransitive/", StringComparison.OrdinalIgnoreCase)
                     let supplied = item.GetMetadataValue("FullPath")
                     where Under(supplied, root)
                     select Relative(root, supplied)).Distinct().Order(StringComparer.Ordinal)],
                [.. (evaluated + declared.Bind(static mode => mode.Instances)).Map(Assembly).Map(Placed).Distinct().Order(StringComparer.Ordinal)],
                [.. bases.Map(at => Relative(root, at)).Distinct()],
                [.. locks
                    .Bind(static locked => toSeq(PackagesLockFileFormat.Read(locked).Targets))
                    .Bind(static target => toSeq(target.Dependencies))
                    .Filter(static dependency => dependency.Type is not PackageDependencyType.Project)
                    .AsEnumerable()
                    .GroupBy(static dependency => new PackageIdentity(dependency.Id, dependency.ResolvedVersion), PackageIdentityComparer.Default)
                    .Select(static dependencies => new Package(
                        dependencies.Key.Id,
                        dependencies.Key.Version.ToNormalizedString(),
                        dependencies.First().ContentHash,
                        dependencies.Any(static dependency => dependency.Type is PackageDependencyType.Direct),
                        [.. dependencies.SelectMany(static dependency => dependency.Dependencies).Select(static held => held.Id).Distinct(StringComparer.OrdinalIgnoreCase)]))],
                [.. locks.Map(locked => Relative(root, locked))],
                [.. instances
                    .Bind(static instance => toSeq(instance.ImportPaths).Filter(import => Under(import, Extensions(instance))))
                    .Map(restored => Relative(root, restored))
                    .Distinct()
                    .Order(StringComparer.Ordinal)],
                Relative(root, Flag(outer, "UseArtifactsOutput")
                    ? Path.Combine(outer.GetPropertyValue("ArtifactsPath"), "test", Relative(root, path))
                    : Path.Combine(folder, "TestResults", Path.GetFileName(path))),
                [.. evaluated
                    .Bind(static instance => instance.ExpandString("$([MSBuild]::GetTargetPlatformIdentifier('$(TargetFramework)'))") is { Length: > 0 } targeted ? Seq(targeted) : toSeq(instance.GetItems("SupportedPlatform")).Map(static item => item.EvaluatedInclude))
                    .Distinct(StringComparer.OrdinalIgnoreCase)
                    .Order(StringComparer.Ordinal)],
                [.. instances
                    .Bind(static instance => toSeq(instance.GetItems("NxImplicitDependency")))
                    .Map(static item => new Implicit(item.EvaluatedInclude, Kept(item, "ReferenceOutputAssembly"), Kept(item, "Private")))
                    .Distinct()
                    .OrderBy(static named => named.Name, StringComparer.Ordinal)],
                [.. natives.Filter(asset => asset.Loaded && Under(asset.Path, root)).Map(asset => Relative(root, asset.Path)).Distinct().Order(StringComparer.Ordinal)],
                [.. natives.Map(static asset => asset.Runtime).Distinct().Order(StringComparer.Ordinal)],
                Stated("NxTestPackage"),
                Stated("NxEnvironmentInput"),
                Stated("NxRuntimeInput"),
                [.. Items(Seq("NxExternalPath")).Distinct().Order(StringComparer.Ordinal)],
                Stated("NxCheckTarget"),
                Relative(root, outer.ExpandString("$([MSBuild]::NormalizeDirectory($(MSBuildProjectDirectory), $([MSBuild]::ValueOrDefault('$(ArtifactsPath)', '$(BaseOutputPath)'))))")),
                Flag(outer, "IncludeProjectNameInArtifactsPaths") ? outer.GetPropertyValue("ArtifactsProjectName") : "",
                Seq("Shipped", "Unshipped").Map(kept => Path.Combine(folder, $"AnalyzerReleases.{kept}.md")).Filter(probing.FileExists).Map(at => Relative(root, at)) is [var shipped, var unshipped] ? new Tracking(shipped, unshipped) : null),
            bases + hosted + instances.Bind(static instance => Seq("ArtifactsPath", "PublishDir", "PackageOutputPath").Map(instance.GetPropertyValue)).Filter(static at => at.Length > 0).Map(at => Path.GetFullPath(Path.Combine(folder, at))),
            referencedFiles));
    }

    // --- [SOLUTIONS]

    public static Seq<string> SolutionProjects(SolutionFile solution)
        => toSeq(solution.ProjectsInOrder).Filter(static project => project.ProjectType is SolutionProjectType.KnownToBeMSBuildFormat).Map(static project => project.AbsolutePath);

    private static Fin<Solution> ReadSolution(string root, string file, Func<string, Fin<Location>> locate, Probing probing, EvaluationContext context, ProjectCollection collection) {
        string path = Path.GetFullPath(Path.Combine(root, file));
        ImmutableDictionary<string, string> properties = Defaults.Add("RestoreLockedMode", "true");
        ProjectInstance Resolve(string project, Dictionary<string, string> properties, ProjectCollection projects)
            => probing.FileExists(project)
            ? Load(project, properties, context, projects, ProjectEvaluationStage.Items)
            : new ProjectInstance(ProjectRootElement.Create(project, projects), properties, toolsVersion: null, projects);
        return from folder in Optional(Path.GetDirectoryName(path)).ToFin(Error.New($"{path} names no folder"))
               from state in locate(folder)
               from solution in Try.lift(() => SolutionFile.Parse(path)).Run()
               from wrapper in Try.lift(() => SolutionImports(solution, path, folder, properties, context, collection)).Run()
               let members = SolutionProjects(solution).Map(project => Relative(root, project)).Strict()
               from evaluated in Try.lift(() => members.IsEmpty ? Seq<ProjectInstance>() : toSeq(new ProjectGraph([new ProjectGraphEntryPoint(path, properties)], collection, Resolve).ProjectNodes).Map(static node => node.ProjectInstance).Strict()).Run()
               let memberSettings = toSeq(evaluated.Map(static instance => instance.Directory).AsEnumerable().Distinct(StringComparer.OrdinalIgnoreCase)).Choose(at => locate(at).ToOption()).Bind(static location => location.Loaded)
               let loaded = evaluated.Bind(static instance => toSeq(instance.ImportPaths).Filter(import => !Under(import, Extensions(instance))).Add(LockFile(instance))).Filter(probing.FileExists)
               let inputs = (wrapper + loaded).Where(at => Under(at, root)).Map(at => Relative(root, at))
               let projects = members + evaluated.Map(instance => Relative(root, instance.FullPath))
               select new Solution(
                   [.. projects.Distinct().Order(StringComparer.Ordinal)],
                   [.. (state.Build + memberSettings + inputs).Distinct().Order(StringComparer.Ordinal)],
                   [.. state.NuGet.Order(StringComparer.Ordinal)],
                   [.. solution.SolutionConfigurations.Select(static mode => mode.ConfigurationName).Distinct(StringComparer.OrdinalIgnoreCase).Order(StringComparer.Ordinal)]);
    }

    private static Seq<string> SolutionImports(SolutionFile solution, string path, string folder, IDictionary<string, string> properties, EvaluationContext context, ProjectCollection collection) {
        ProjectRootElement wrapper = ProjectRootElement.Create(path + ".metaproj", collection);
        string solutionName = Path.GetFileName(path);
        string hookName = Path.ChangeExtension(solutionName, ".sln");
        ProjectPropertyGroupElement Properties() {
            ProjectPropertyGroupElement group = wrapper.CreatePropertyGroupElement();
            wrapper.AppendChild(group);
            return group;
        }

        void Hook(string position) {
            string directory = $"$(MSBuildExtensionsPath)/$(MSBuildToolsVersion)/SolutionFile/Import{position}";
            wrapper.AddImport(directory + "/*").Condition = $"'$(ImportByWildcardBeforeSolution)' != 'false' and Exists('{directory}')";
        }

        void DirectoryImport(string kind, string extension) {
            string enabled = $"ImportDirectorySolution{kind}";
            string location = $"DirectorySolution{kind}Path";
            string name = $"_DirectorySolution{kind}File";
            string directory = $"_DirectorySolution{kind}BasePath";
            ProjectPropertyGroupElement defaults = Properties();
            defaults.Condition = $"'$({enabled})' != 'false' and '$({location})' == ''";
            defaults.AddProperty(name, $"Directory.Solution.{extension}").Condition = $"'$({name})' == ''";
            defaults.AddProperty(directory, $"$([MSBuild]::GetDirectoryNameOfFileAbove($(MSBuildProjectDirectory), '$({name})'))").Condition = $"'$({directory})' == ''";
            defaults.AddProperty(location, $"$([System.IO.Path]::Combine('$({directory})', '$({name})'))").Condition = $"'$({directory})' != '' and '$({name})' != ''";
            wrapper.AddImport($"$({location})").Condition = $"'$({enabled})' != 'false' and Exists('$({location})')";
        }

        void LocalImport(string position) {
            string local = ProjectCollection.Escape(Path.Combine(folder, $"{position}.{hookName}.targets"));
            wrapper.AddImport(local).Condition = $"Exists('{local}')";
        }

        Hook("Before");
        DirectoryImport("Props", "props");
        LocalImport("before");
        ProjectPropertyGroupElement configuration = Properties();
        configuration.AddProperty("Configuration", ProjectCollection.Escape(solution.GetDefaultConfigurationName())).Condition = "'$(Configuration)' == ''";
        configuration.AddProperty("Platform", ProjectCollection.Escape(solution.GetDefaultPlatformName())).Condition = "'$(Platform)' == ''";
        configuration.AddProperty("AspNetConfiguration", "$(Configuration)").Condition = "'$(AspNetConfiguration)' == ''";
        configuration.AddProperty("SolutionDir", ProjectCollection.Escape(Path.TrimEndingDirectorySeparator(folder) + Path.DirectorySeparatorChar));
        configuration.AddProperty("SolutionExt", ProjectCollection.Escape(Path.GetExtension(path)));
        configuration.AddProperty("SolutionFileName", ProjectCollection.Escape(solutionName));
        configuration.AddProperty("SolutionName", ProjectCollection.Escape(Path.GetFileNameWithoutExtension(path)));
        configuration.AddProperty("SolutionPath", ProjectCollection.Escape(path));
        configuration.AddProperty("TargetFrameworkVersion", "v4.0").Condition = "'$(TargetFrameworkVersion)' == ''";
        Hook("After");
        DirectoryImport("Targets", "targets");
        LocalImport("after");
        return toSeq(ProjectInstance.FromProjectRootElement(wrapper, new ProjectOptions { GlobalProperties = properties, ProjectCollection = collection, EvaluationContext = context, LoadSettings = ProjectLoadSettings.DoNotEvaluateElementsWithFalseCondition }).ImportPaths).Strict();
    }

    // --- [INSTANCES]

    private static ProjectInstance Load(string path, IDictionary<string, string> properties, EvaluationContext context, ProjectCollection collection, ProjectEvaluationStage stage = ProjectEvaluationStage.Full)
        => ProjectInstance.FromFile(path, new ProjectOptions { GlobalProperties = properties, ProjectCollection = collection, EvaluationContext = context, EvaluationStage = stage, LoadSettings = ProjectLoadSettings.DoNotEvaluateElementsWithFalseCondition });

    private static Seq<string> Listed(ProjectInstance instance, string property)
        => toSeq(instance.GetPropertyValue(property).Split(';', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries));

    private static bool Flag(ProjectInstance instance, string property) => bool.TryParse(instance.GetPropertyValue(property), out bool value) && value;

    private static string ProjectPath(ProjectInstance instance, string property)
        => instance.ExpandString($"$([MSBuild]::NormalizePath($(MSBuildProjectDirectory), $({property})))");

    private static string Extensions(ProjectInstance instance) => ProjectPath(instance, "MSBuildProjectExtensionsPath");

    private static string LockFile(ProjectInstance instance)
        => Path.GetFullPath(Path.Combine(instance.Directory, instance.GetPropertyValue("NuGetLockFilePath") is { Length: > 0 } named ? named : PackagesLockFileFormat.LockFileName));

    // --- [PATHS]

    private static Location Walk(string root, string folder, Func<string, Seq<string>> enumerate, ISettings settings) {
        Seq<string> entries = Ancestors(root, folder).Bind(enumerate);
        return new Location(
            entries.Find(static entry => Path.GetFileName(entry).Equals("global.json", StringComparison.OrdinalIgnoreCase)).Map(found => Relative(root, found)).ToSeq(),
            toSeq(settings.GetConfigFilePaths()).Choose(config => entries.Find(entry => entry.Equals(config, StringComparison.OrdinalIgnoreCase))).Map(found => Relative(root, found)));
    }

    private static Seq<string> Ancestors(string root, string folder)
        => Path.GetRelativePath(root, folder) is "." ? Seq(folder) : Seq(folder) + Optional(Path.GetDirectoryName(folder)).ToSeq().Bind(parent => Ancestors(root, parent));

    private static bool Under(string path, string folder)
        => Path.GetFullPath(path).StartsWith(Path.TrimEndingDirectorySeparator(folder) + Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase);

    private static string Relative(string root, string path) => Path.GetRelativePath(root, path).Replace('\\', '/').TrimEnd('/');
}

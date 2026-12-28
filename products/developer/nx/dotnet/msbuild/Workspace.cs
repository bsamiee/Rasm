using Microsoft.Build.Construction;
using Microsoft.Build.Definition;
using Microsoft.Build.Evaluation;
using Microsoft.Build.Evaluation.Context;
using Microsoft.Build.Execution;
using Microsoft.Build.FileSystem;
using Microsoft.Build.Framework;
using Microsoft.Build.Globbing;
using Microsoft.Build.Graph;
using NuGet.Configuration;
using NuGet.ProjectModel;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Text.RegularExpressions;

namespace MsbuildAnalyzer;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record Reference(string Root, string Declared, bool Linked, bool Copied, bool NamedOutput);

internal sealed record Implicit(string Name, string Configuration, bool Linked, bool Copied);

internal sealed record NativeAsset(string Project, string File);

internal sealed record Tracking(string Shipped, string Unshipped);

internal sealed record Lookups(ImmutableArray<string> Missing, ImmutableArray<string> Present, ImmutableArray<string> Variables);

internal sealed record Mode(string Configuration, ImmutableArray<string> Outputs, ImmutableArray<string> Documents, string Packed, ImmutableArray<string> Platforms);
internal sealed record Check(string Target, ImmutableArray<string> Platforms);
internal sealed record Workload(string Id, ImmutableArray<string> Sources);

internal sealed record Benchmark(string Configuration, string Framework, string Platform, bool Host, ImmutableArray<string> Arguments, string Suite);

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
    ImmutableArray<string> Packages,
    ImmutableArray<string> Locks,
    string Assets,
    ImmutableArray<string> Restored,
    string TestResults,
    ImmutableArray<string> Platforms,
    ImmutableArray<Implicit> Implicit,
    ImmutableArray<NativeAsset> NativeAssets,
    ImmutableArray<string> NativeContent,
    ImmutableArray<string> NativeRuntimes,
    ImmutableArray<string> BoundLibraries,
    ImmutableArray<string> TestPackages,
    ImmutableArray<string> Environment,
    ImmutableArray<string> Runtime,
    ImmutableArray<string> ExternalPaths,
    ImmutableArray<Check> Checks,
    ImmutableArray<Workload> Workloads,
    string Artifacts,
    string ArtifactsName,
    Tracking? Releases,
    Lookups Lookups);

internal sealed record Evaluation(Node Node, Seq<string> References);

internal sealed record Failure(string File, string Message);

internal sealed record Location(Seq<string> Build, Seq<string> NuGet) {
    public Seq<string> Loaded => Build + NuGet;
}

internal sealed record Solution(ImmutableArray<string> Members, ImmutableArray<string> Inputs, ImmutableArray<string> Upgrade, ImmutableArray<string> Configurations, Lookups Lookups);

internal sealed record Report(ImmutableArray<Node> Nodes, ImmutableDictionary<string, Solution> Solutions, ImmutableArray<Failure> Failures);

internal sealed class Reads(FrozenSet<string> registered) : MSBuildFileSystemBase, ILogger {
    private readonly AsyncLocal<(ConcurrentDictionary<string, bool> Paths, ConcurrentDictionary<string, bool> Variables)> _evaluated = new();

    LoggerVerbosity ILogger.Verbosity { get => LoggerVerbosity.Diagnostic; set { } }

    string? ILogger.Parameters { get => null; set { } }

    public Seq<string> Variables => toSeq(_evaluated.Value.Variables).Map(static variable => variable.Key).Filter(name => !registered.Contains(name));

    public Seq<string> Set => toSeq(_evaluated.Value.Variables).Filter(static variable => variable.Value).Map(static variable => variable.Key);

    public Fin<T> Within<T>(Func<Fin<T>> evaluate) {
        _evaluated.Value = (new(StringComparer.Ordinal), new(StringComparer.OrdinalIgnoreCase));
        return Try.lift(evaluate).Run();
    }

    public Seq<string> Probed(bool exists) => toSeq(_evaluated.Value.Paths).Filter(probe => probe.Value == exists).Map(static probe => probe.Key);

    public override bool FileExists(string path) => Probe(path, base.FileExists(path));

    public override bool FileOrDirectoryExists(string path) => Probe(path, base.FileOrDirectoryExists(path));

    public void Initialize(IEventSource eventSource) => eventSource.AnyEventRaised += (_, raised) => _ = raised switch {
        EnvironmentVariableReadEventArgs environment => _evaluated.Value.Variables?.AddOrUpdate(environment.EnvironmentVariableName, addValue: true, static (_, _) => true),
        UninitializedPropertyReadEventArgs property => _evaluated.Value.Variables?.TryAdd(property.PropertyName, value: false),
        _ => null,
    };

    public void Shutdown() { }

    private bool Probe(string path, bool exists) => _evaluated.Value.Paths?.GetOrAdd(Path.GetFullPath(path), exists) ?? exists;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal sealed partial class Workspace(string root, ILookup<string, string> inherited, Reads reads, ProjectCollection collection, ProjectCollection definitions, SettingsLoadingContext loading) {
    public static readonly ImmutableDictionary<string, string> Defaults = Seq("EnableDefaultEmbeddedResourceItems", "EnableDefaultNoneItems", "EnableDefaultContentItems")
        .Fold(ImmutableDictionary.Create<string, string>(StringComparer.OrdinalIgnoreCase), static (held, name) => held.SetItem(name, "false"));

    private static readonly FrozenSet<string> s_projects = FrozenSet.Create(StringComparer.OrdinalIgnoreCase, ".csproj", ".fsproj", ".vbproj");
    private static readonly FrozenSet<string> s_solutions = FrozenSet.Create(StringComparer.OrdinalIgnoreCase, ".sln", ".slnx");

    private readonly Func<string, ProjectInstance> _definition = memoUnsafe((string file) => ProjectInstance.FromProjectRootElement(ProjectRootElement.Create(file, definitions), new ProjectOptions { ProjectCollection = definitions }));
    private readonly Func<string, Fin<Location>> _locate = memoUnsafe((string folder) => Try.lift(() => Walk(root, folder, Settings.LoadDefaultSettings(folder, configFileName: null, new XPlatMachineWideSetting(), loading))).Run());

    private EvaluationContext Context => field ??= EvaluationContext.Create(EvaluationContext.SharingPolicy.Shared, reads);

    [GeneratedRegex("""--file-name[=:\s]\s*"?(?<name>[^\s"]+)"?""", RegexOptions.None, matchTimeoutMilliseconds: 1000)]
    private static partial Regex FileName { get; }

    [GeneratedRegex("""\bIsOS\w+\(|\$\(OS\)|\$\(NETCoreSdk\w*RuntimeIdentifier\)|\bRuntimeInformation\b""", RegexOptions.IgnoreCase | RegexOptions.CultureInvariant, matchTimeoutMilliseconds: 1000)]
    private static partial Regex HostTest { get; }

    [GeneratedRegex("""\$\(\s*MSBuildThisFile\w*\s*\)""", RegexOptions.IgnoreCase | RegexOptions.CultureInvariant, matchTimeoutMilliseconds: 1000)]
    private static partial Regex ThisFile { get; }

    [GeneratedRegex(@"[*?[\]{}()!]", RegexOptions.None, matchTimeoutMilliseconds: 1000)]
    private static partial Regex GlobCharacter { get; }

    // --- [ANALYSIS]

    public static Report Analyze(string root, ILookup<string, string> inherited, Seq<string> files, Seq<string> held) {
        Reads reads = new(Environment.GetEnvironmentVariables().Keys.Cast<string>().Where(name => !inherited.Contains(name)).ToFrozenSet(StringComparer.OrdinalIgnoreCase));
        using ProjectCollection collection = new(globalProperties: null, loggers: [reads], ToolsetDefinitionLocations.Default);
        using ProjectCollection definitions = new(globalProperties: null, loggers: null, ToolsetDefinitionLocations.Default);
        using SettingsLoadingContext loading = new();
        Workspace workspace = new(root, inherited, reads, collection, definitions, loading);
        Seq<(string File, Fin<Evaluation> Result)> evaluated = workspace.Reached(files.Filter(static file => s_projects.Contains(Path.GetExtension(file))), held.ToFrozenSet(StringComparer.OrdinalIgnoreCase));
        Seq<(string File, Fin<Solution> Result)> solutions = files.Filter(static file => s_solutions.Contains(Path.GetExtension(file))).Map(file => (file, reads.Within(() => workspace.ReadSolution(file)))).Strict();
        collection.UnregisterAllLoggers();
        return new Report(
            [.. evaluated.Choose(static each => each.Result.ToOption()).Map(static held => held.Node)],
            solutions.Choose(static each => each.Result.ToOption().Map(solution => (each.File, Solution: solution))).AsEnumerable().ToImmutableDictionary(static each => each.File, static each => each.Solution, StringComparer.Ordinal),
            [.. Failures(evaluated) + Failures(solutions)]);
    }

    private static Seq<Failure> Failures<T>(Seq<(string File, Fin<T> Result)> held)
        => held.Choose(static each => each.Result.Match(Succ: static _ => None, Fail: error => Some(new Failure(each.File, error.Message))));

    private static ImmutableArray<string> Sorted(Seq<string> held) => [.. held.Distinct().Order(StringComparer.Ordinal)];

    private Seq<(string File, Fin<Evaluation> Result)> Reached(Seq<string> frontier, FrozenSet<string> seen) {
        FrozenSet<string> held = seen.Union(frontier, StringComparer.OrdinalIgnoreCase).ToFrozenSet(StringComparer.OrdinalIgnoreCase);
        Seq<(string File, Fin<Evaluation> Result)> read = toSeq(frontier.AsParallel().AsOrdered().Select(file => (file, reads.Within(() => Evaluate(file))))).Strict();
        Seq<string> next = toSeq(read
            .Bind(static each => each.Result.ToOption().ToSeq())
            .Bind(static evaluated => evaluated.References)
            .Filter(file => !held.Contains(file))
            .AsEnumerable()
            .Distinct(StringComparer.OrdinalIgnoreCase)).Strict();
        return next.IsEmpty ? read : read + Reached(next, held);
    }

    private Fin<Evaluation> Evaluate(string file) {
        string path = Path.GetFullPath(Path.Combine(root, file));
        string folder = Path.GetDirectoryName(path.AsSpan()).ToString();
        ProjectInstance outer = Load(path, Defaults);
        string defaultConfiguration = outer.GetPropertyValue("Configuration");
        Seq<ProjectInstance> Inner(ProjectInstance parent, ImmutableDictionary<string, string> properties)
            => Listed(parent, "TargetFrameworks") is { IsEmpty: false } listed && parent.GetPropertyValue("TargetFramework").Length is 0
                ? listed.Map(framework => Load(path, properties.SetItem("TargetFramework", framework)))
                : Seq(parent);
        Seq<ProjectInstance> evaluated = Inner(outer, Defaults);
        Seq<(string Configuration, Seq<ProjectInstance> Instances)> declared = Listed(outer, "Configurations")
            .Filter(mode => !mode.Equals(defaultConfiguration, StringComparison.OrdinalIgnoreCase))
            .Map(mode => {
                ImmutableDictionary<string, string> properties = Defaults.SetItem("Configuration", mode);
                return (mode, Inner(Load(path, properties), properties));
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
            string name = instance.GetPropertyValue("_AppBundleName");
            Seq<string> signed = name.Length > 0 ? Seq(Path.Combine(intermediate, "codesign")) : Seq<string>();
            string built = !signed.IsEmpty && (IsTest(instance) || instance.GetPropertyValue("BenchHost").Length > 0) ? Path.Combine(output, name + instance.GetPropertyValue("AppBundleExtension")) : output;
            return Seq(built).Filter(folder => !Under(ProjectPath(instance, "ProjectAssetsFile"), folder) && !Under(Extensions(instance), folder))
                + (Seq(Assembly(instance)) + host + signed + copied.Filter(file => Under(file, intermediate)) + toSeq(instance.GetItems("NxOutput")).Map(static item => item.GetMetadataValue("FullPath")))
                    .Filter(file => !Under(file, output));
        }

        Mode Described(string configuration, Seq<ProjectInstance> held)
            => new(
            configuration,
            Sorted((held.Bind(Written) + held.Filter(static instance => Flag(instance, "IsPublishable")).Map(static instance => instance.GetPropertyValue("PublishDir"))).Map(Placed)),
            Sorted(held
                .Filter(static instance => instance.GetPropertyValue("OpenApiDocumentsDirectory").Length > 0 && !instance.GetPropertyValue("OpenApiGenerateDocumentsOnBuild").Equals("false", StringComparison.OrdinalIgnoreCase))
                .Map(static instance => (
                    Instance: instance,
                    Directory: ProjectPath(instance, "OpenApiDocumentsDirectory"),
                    Stem: FileName.Match(instance.GetPropertyValue("OpenApiGenerateDocumentsOptions")).Groups.GetValueOrDefault("name") is { Success: true } stem ? stem.Value : instance.GetPropertyValue("MSBuildProjectName")))
                .Filter(documents => !Under(documents.Directory, ProjectPath(documents.Instance, "OutputPath")) && !instances.Exists(instance => Under(documents.Directory, Extensions(instance))))
                .Bind(static documents => Seq(Path.Combine(documents.Directory, $"{documents.Stem}.json"), Path.Combine(documents.Directory, $"{documents.Stem}_*.json")))
                .Filter(documents => Under(documents, root))
                .Map(Placed)),
            Placed(held.Head.IfNone(outer).GetPropertyValue("PackageOutputPath")),
            Sorted(held.Bind(static instance => Listed(instance, "NxPlatforms"))));
        Seq<string> imports = instances.Bind(Authored);
        Seq<string> bases = Seq("BaseOutputPath", "BaseIntermediateOutputPath").Map(name => ProjectPath(outer, name));
        Seq<string> inside = imports.Filter(import => Under(import, root)).Map(import => Relative(root, import));
        Seq<string> catalogs = instances
            .Map(static instance => instance.GetPropertyValue("DirectoryPackagesPropsPath"))
            .Filter(static at => at.Length > 0)
            .Map(Path.GetFullPath)
            .Distinct()
            .Filter(at => imports.Exists(import => import.Equals(at, StringComparison.OrdinalIgnoreCase)));
        bool Outside(string input)
            => Under(input, root) && !Under(input, folder) && !bases.Exists(at => Under(input, at)) && !catalogs.Exists(at => at.Equals(input, StringComparison.OrdinalIgnoreCase));
        Seq<string> Items(Seq<string> types)
            => from instance in instances
               from type in types
               from item in toSeq(instance.GetItems(type))
               select item.GetMetadataValue("FullPath");
        Seq<(string Runtime, bool Loaded, string Project, string Path)> natives =
            (from instance in instances
             from asset in toSeq(instance.GetItems("NativeAsset"))
             let runtime = asset.GetMetadataValue("RuntimeIdentifier")
             select (runtime, runtime.Equals(instance.GetPropertyValue("_NativeRuntimeIdentifier"), StringComparison.OrdinalIgnoreCase), asset.GetMetadataValue("NxImplicitDependency"), asset.GetMetadataValue("FullPath"))).Strict();
        Seq<string> Expanded(ProjectInstance instance, string text, string file)
            => toSeq(instance.ExpandString(ThisFile.Replace(text.Replace("%", ProjectCollection.Escape("%"), StringComparison.Ordinal), reference => ProjectCollection.Escape(ProjectCollection.Escape(_definition(file).ExpandString(reference.Value)))))
                .Split(';', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries)).Map(ProjectCollection.Unescape);
        Seq<(string Type, MSBuildGlob Glob, Seq<string> Files)> globs =
            (from instance in instances
             from element in toSeq(instance.EvaluatedItemElements)
             where element.Include.AsSpan().ContainsAny('*', '?', '$')
             from include in Expanded(instance, element.Include, element.ContainingProject.FullPath)
             where include.AsSpan().ContainsAny('*', '?')
             let glob = MSBuildGlob.Parse(instance.Directory, include)
             where glob.IsLegal && Under(glob.FixedDirectoryPart, root) && !folder.Equals(Path.TrimEndingDirectorySeparator(glob.FixedDirectoryPart), StringComparison.OrdinalIgnoreCase)
             select (element.ItemType, glob, toSeq(instance.GetItems(element.ItemType)).Map(static item => item.GetMetadataValue("FullPath")).Filter(glob.IsMatch).Strict())).Strict();
        ImmutableArray<string> Patterns(Seq<string> read, Func<string, bool> kept, Func<string, MSBuildGlob, bool> unmatched) {
            FrozenSet<string> held = read.ToFrozenSet(StringComparer.Ordinal);
            Seq<MSBuildGlob> whole = globs.Filter(row => kept(row.Glob.FixedDirectoryPart) && (row.Files.IsEmpty ? unmatched(row.Type, row.Glob) : row.Files.ForAll(held.Contains))).Map(static row => row.Glob).Strict();
            return Sorted(whole.Map(glob => $"{Escaped(Relative(root, glob.FixedDirectoryPart))}/{glob.WildcardDirectoryPart}{(glob.FilenamePart is "*.*" ? "*" : glob.FilenamePart)}")
                + toSeq(held).Filter(file => kept(file) && !whole.Exists(glob => glob.IsMatch(file))).Map(file => Escaped(Relative(root, file))));
        }

        Seq<string> contents = Seq("EmbeddedResource", "Content", "None");
        Seq<string> content = Items(contents);
        Seq<string> read = (imports + content
            + Items(Seq("Compile", "AdditionalFiles", "PotentialEditorConfigFiles", "GlobalAnalyzerConfigFiles", "EditorConfigFiles", "UpToDateCheckInput"))
            + (from instance in instances
               from target in toSeq(instance.Targets.Values)
               from input in Expanded(instance, target.Inputs, target.FullPath)
               select Path.GetFullPath(input, instance.Directory))).Strict();
        static bool Kept(ProjectItemInstance item, string metadata) => !item.GetMetadataValue(metadata).Equals("false", StringComparison.OrdinalIgnoreCase);
        ImmutableArray<string> Stated(string type)
            => Sorted(instances.Bind(instance => toSeq(instance.GetItems(type))).Map(static item => item.EvaluatedInclude));
        Seq<string> locks = instances.Map(LockFile).Distinct().Filter(reads.FileExists);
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
            .Filter(fullPath => fullPath.Length > 0 && Under(fullPath, root) && s_projects.Contains(Path.GetExtension(fullPath)) && reads.FileExists(fullPath))
            .Map(fullPath => Relative(root, fullPath))
            .AsEnumerable()
            .Distinct(StringComparer.OrdinalIgnoreCase))
            .Strict();
        return _locate(folder).Map(held => new Evaluation(
            new Node(
                file.Replace('\\', '/'),
                outer.GetPropertyValue(Flag(outer, "IsPackable") ? "PackageId" : "MSBuildProjectName"),
                projectType,
                primary.GetPropertyValue("Language"),
                outer.GetPropertyValue("Platform"),
                primary.GetPropertyValue("TargetExt"),
                instances.Exists(IsTest) || testHost is not null,
                testHost,
                benchHost,
                [.. instances
                    .Filter(static instance => Flag(instance, "Optimize")
                        && (instance.GetPropertyValue("OutputType").Equals("Exe", StringComparison.OrdinalIgnoreCase) || instance.GetPropertyValue("BenchHost").Trim().Length > 0)
                        && instance.GetPropertyValue("TargetFramework").Length > 0
                        && toSeq(instance.GetItems("PackageReference")).Exists(static item => item.EvaluatedInclude.Equals("BenchmarkDotNet", StringComparison.OrdinalIgnoreCase)))
                    .Map(static instance => new Benchmark(
                        instance.GetPropertyValue("Configuration"),
                        instance.GetPropertyValue("TargetFramework"),
                        instance.ExpandString("$([MSBuild]::GetTargetPlatformIdentifier('$(TargetFramework)'))"),
                        !instance.GetPropertyValue("_IsHostTargetFramework").Equals("false", StringComparison.OrdinalIgnoreCase),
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
                Patterns(read + locks + held.Loaded.Map(at => Path.Combine(root, at)), Outside, static (_, _) => true),
                Sorted(inside + held.Loaded),
                Patterns(imports + content + locks + held.Loaded.Map(at => Path.Combine(root, at)), Outside, (type, _) => contents.Exists(type.Equals)),
                Patterns(
                    from instance in instances
                    from item in toSeq(instance.GetItems("None"))
                    where item.GetMetadataValue("Pack").Equals("true", StringComparison.OrdinalIgnoreCase) && item.GetMetadataValue("PackagePath").Replace('\\', '/').StartsWith("buildTransitive/", StringComparison.OrdinalIgnoreCase)
                    select item.GetMetadataValue("FullPath"),
                    supplied => Under(supplied, root),
                    (type, glob) => type is "None" && Under(glob.FixedDirectoryPart + '.', Path.Combine(folder, "buildTransitive"))),
                Sorted((evaluated + declared.Bind(static mode => mode.Instances)).Map(Assembly).Map(Placed)),
                [.. bases.Map(at => Relative(root, at)).Distinct()],
                Sorted(from locked in locks
                       from target in toSeq(PackagesLockFileFormat.Read(locked).Targets)
                       from dependency in toSeq(target.Dependencies)
                       where dependency.Type is not PackageDependencyType.Project
                       select dependency.Id),
                [.. locks.Map(locked => Relative(root, locked))],
                Relative(root, ProjectPath(outer, "ProjectAssetsFile")),
                Sorted(instances.Bind(static instance => toSeq(instance.ImportPaths).Filter(import => Under(import, Extensions(instance)))).Map(restored => Relative(root, restored))),
                Relative(root, Flag(outer, "UseArtifactsOutput")
                    ? Path.Combine(outer.GetPropertyValue("ArtifactsPath"), "test", Relative(root, path))
                    : Path.Combine(folder, "TestResults", Path.GetFileName(path))),
                [.. evaluated
                    .Bind(static instance => instance.ExpandString("$([MSBuild]::GetTargetPlatformIdentifier('$(TargetFramework)'))") is { Length: > 0 } targeted ? Seq(targeted) : toSeq(instance.GetItems("SupportedPlatform")).Map(static item => item.EvaluatedInclude))
                    .Distinct(StringComparer.OrdinalIgnoreCase)
                    .Order(StringComparer.Ordinal)],
                [.. instances
                    .Bind(static instance => toSeq(instance.GetItems("NxImplicitDependency")))
                    .Map(static item => new Implicit(item.EvaluatedInclude, item.GetMetadataValue("Configuration"), Kept(item, "ReferenceOutputAssembly"), Kept(item, "Private")))
                    .Distinct()
                    .OrderBy(static named => named.Name, StringComparer.Ordinal)],
                [.. natives.Filter(asset => asset.Loaded && Under(asset.Path, root))
                    .Map(asset => new NativeAsset(asset.Project, Relative(root, asset.Path)))
                    .Distinct()
                    .OrderBy(static asset => asset.File, StringComparer.Ordinal)],
                Sorted(from instance in evaluated
                       where instance.GetPropertyValue("NativeOutputRoot").Length > 0 && instance.GetPropertyValue("NativePreset").Length > 0
                       let output = Path.Combine(ProjectPath(instance, "NativeOutputRoot"), instance.GetPropertyValue("NativePreset"))
                       from type in Seq("None", "Content")
                       from item in toSeq(instance.GetItems(type))
                       where item.GetMetadataValue("Pack").Equals("true", StringComparison.OrdinalIgnoreCase)
                       let source = item.GetMetadataValue("FullPath")
                       where Under(source, output)
                       let parts = Relative(output, source).Split('/', 2)
                       where parts.Length is 2
                       select Relative(root, Path.Combine(output, parts[0]))),
                Sorted(natives.Map(static asset => asset.Runtime)),
                Sorted(instances
                    .Bind(static instance => toSeq(instance.GetItems("BindingHeader")))
                    .Filter(static item => !item.GetMetadataValue("LibraryScope").Equals("System", StringComparison.OrdinalIgnoreCase))
                    .Map(static item => item.GetMetadataValue("LibraryPath"))
                    .Filter(static library => library.Length > 0)),
                Stated("NxTestPackage"),
                Sorted(instances.Bind(static instance => toSeq(instance.GetItems("NxEnvironmentInput"))).Map(static item => item.EvaluatedInclude) + reads.Set.Bind(name => toSeq(inherited[name]))),
                Stated("NxRuntimeInput"),
                Sorted(Items(Seq("NxExternalPath"))),
                [.. instances
                    .Bind(static instance => toSeq(instance.GetItems("NxCheckTarget")))
                    .Map(static item => new Check(item.EvaluatedInclude, [.. item.GetMetadataValue("Platforms").Split(';', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries)]))
                    .AsEnumerable()
                    .DistinctBy(static check => check.Target, StringComparer.Ordinal)
                    .OrderBy(static check => check.Target, StringComparer.Ordinal)],
                [.. instances
                    .Bind(static instance => toSeq(instance.GetItems("NxWorkload")))
                    .Map(static item => new Workload(item.EvaluatedInclude, [.. item.GetMetadataValue("Sources").Split(';', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries)]))
                    .AsEnumerable()
                    .DistinctBy(static workload => workload.Id, StringComparer.Ordinal)
                    .OrderBy(static workload => workload.Id, StringComparer.Ordinal)],
                Relative(root, outer.ExpandString("$([MSBuild]::NormalizeDirectory($(MSBuildProjectDirectory), $([MSBuild]::ValueOrDefault('$(ArtifactsPath)', '$(BaseOutputPath)'))))")),
                Flag(outer, "IncludeProjectNameInArtifactsPaths") ? outer.GetPropertyValue("ArtifactsProjectName") : "",
                Seq("Shipped", "Unshipped").Map(kept => Path.Combine(folder, $"AnalyzerReleases.{kept}.md")).Filter(reads.FileExists).Map(at => Relative(root, at)) is [var shipped, var unshipped] ? new Tracking(shipped, unshipped) : null,
                Looked(folder, read + locks, bases + hosted + instances.Bind(static instance => Seq("ArtifactsPath", "PublishDir", "PackageOutputPath").Map(instance.GetPropertyValue)).Filter(static at => at.Length > 0).Map(at => Path.GetFullPath(Path.Combine(folder, at))))),
            referencedFiles));
    }

    private Lookups Looked(string folder, Seq<string> read, Seq<string> owned) {
        FrozenSet<string> stated = read.ToFrozenSet(StringComparer.Ordinal);
        ImmutableArray<string> Unread(bool exists)
            => Sorted(reads.Probed(exists)
                .Filter(probe => Under(probe, root) && (Under(probe, folder) || Under(folder, Path.GetDirectoryName(probe) ?? root)) && !stated.Contains(probe) && !owned.Exists(at => probe.Equals(Path.TrimEndingDirectorySeparator(at), StringComparison.OrdinalIgnoreCase) || Under(probe, at)))
                .Map(probe => Relative(root, probe)));
        return new Lookups(Unread(exists: false), Unread(exists: true), Sorted(reads.Variables));
    }

    // --- [SOLUTIONS]

    public static Seq<string> SolutionProjects(SolutionFile solution)
        => toSeq(solution.ProjectsInOrder).Filter(static project => project.ProjectType is SolutionProjectType.KnownToBeMSBuildFormat).Map(static project => project.AbsolutePath);

    private Fin<Solution> ReadSolution(string file) {
        string path = Path.GetFullPath(Path.Combine(root, file));
        ImmutableDictionary<string, string> properties = Defaults.Add("RestoreLockedMode", "true").Add("DiscoverEditorConfigFiles", "false").Add("DiscoverGlobalAnalyzerConfigFiles", "false");
        ProjectInstance Resolve(string project, Dictionary<string, string> properties, ProjectCollection projects)
            => reads.FileExists(project)
            ? Load(project, properties, ProjectEvaluationStage.Items)
            : new ProjectInstance(ProjectRootElement.Create(project, projects), properties, toolsVersion: null, projects);
        return from folder in Optional(Path.GetDirectoryName(path)).ToFin(Error.New($"{path} names no folder"))
               from state in _locate(folder)
               from solution in Try.lift(() => SolutionFile.Parse(path)).Run()
               from wrapper in Try.lift(() => SolutionImports(solution, path, folder, properties)).Run()
               let members = SolutionProjects(solution).Map(project => Relative(root, project)).Strict()
               from evaluated in Try.lift(() => members.IsEmpty ? Seq<ProjectInstance>() : toSeq(new ProjectGraph([new ProjectGraphEntryPoint(path, properties)], collection, Resolve).ProjectNodes).Map(static node => node.ProjectInstance).Strict()).Run()
               let memberSettings = toSeq(evaluated.Map(static instance => instance.Directory).AsEnumerable().Distinct(StringComparer.OrdinalIgnoreCase)).Choose(at => _locate(at).ToOption()).Bind(static location => location.Loaded)
               let loaded = evaluated.Bind(static instance => Authored(instance).Add(LockFile(instance))).Filter(reads.FileExists)
               let inputs = (wrapper + loaded).Where(at => Under(at, root)).Map(at => Relative(root, at))
               let projects = members + evaluated.Map(instance => Relative(root, instance.FullPath))
               select new Solution(
                   Sorted(projects),
                   Sorted(state.Build + memberSettings + inputs),
                   [.. state.NuGet.Order(StringComparer.Ordinal)],
                   [.. solution.SolutionConfigurations.Select(static mode => mode.ConfigurationName).Distinct(StringComparer.OrdinalIgnoreCase).Order(StringComparer.Ordinal)],
                   Looked(folder, wrapper + loaded, []));
    }

    private Seq<string> SolutionImports(SolutionFile solution, string path, string folder, IDictionary<string, string> properties) {
        ProjectRootElement wrapper = ProjectRootElement.Create(path + ".metaproj", collection);
        void State(Seq<(string Name, string Value)> rows) {
            ProjectPropertyGroupElement group = wrapper.CreatePropertyGroupElement();
            wrapper.AppendChild(group);
            rows.Iter(row => group.AddProperty(row.Name, row.Value).Condition = $"'$({row.Name})' == ''");
        }

        void Import(string kind, string extension, string position) {
            string shared = $"$(DirectorySolution{kind}Path)";
            string local = ProjectCollection.Escape(Path.Combine(folder, $"{position}.{Path.ChangeExtension(Path.GetFileName(path), ".sln.targets")}"));
            State([($"DirectorySolution{kind}Path", $"$([MSBuild]::GetPathOfFileAbove('Directory.Solution.{extension}', '$(MSBuildProjectDirectory)'))")]);
            wrapper.AddImport(shared).Condition = $"'$(ImportDirectorySolution{kind})' != 'false' and Exists('{shared}')";
            wrapper.AddImport(local).Condition = $"Exists('{local}')";
        }

        Import("Props", "props", "before");
        State(Seq(
            ("Configuration", solution.GetDefaultConfigurationName()),
            ("Platform", solution.GetDefaultPlatformName()),
            ("SolutionDir", folder + Path.DirectorySeparatorChar),
            ("SolutionExt", Path.GetExtension(path)),
            ("SolutionFileName", Path.GetFileName(path)),
            ("SolutionName", Path.GetFileNameWithoutExtension(path)),
            ("SolutionPath", path)).Map(static row => (row.Item1, ProjectCollection.Escape(row.Item2))));
        Import("Targets", "targets", "after");
        return toSeq(ProjectInstance.FromProjectRootElement(wrapper, new ProjectOptions { GlobalProperties = properties, ProjectCollection = collection, EvaluationContext = Context, LoadSettings = ProjectLoadSettings.DoNotEvaluateElementsWithFalseCondition }).ImportPaths).Strict();
    }

    // --- [INSTANCES]

    private ProjectInstance Load(string path, IDictionary<string, string> properties, ProjectEvaluationStage stage = ProjectEvaluationStage.Full)
        => ProjectInstance.FromFile(path, new ProjectOptions { GlobalProperties = properties, ProjectCollection = collection, EvaluationContext = Context, EvaluationStage = stage, LoadSettings = ProjectLoadSettings.DoNotEvaluateElementsWithFalseCondition | ProjectLoadSettings.RecordEvaluatedItemElements });

    private static Seq<string> Listed(ProjectInstance instance, string property)
        => toSeq(instance.GetPropertyValue(property).Split(';', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries));

    private static bool Flag(ProjectInstance instance, string property) => bool.TryParse(instance.GetPropertyValue(property), out bool value) && value;

    private static string ProjectPath(ProjectInstance instance, string property)
        => instance.ExpandString($"$([MSBuild]::NormalizePath($(MSBuildProjectDirectory), $({property})))");

    private static string Extensions(ProjectInstance instance) => ProjectPath(instance, "MSBuildProjectExtensionsPath");

    private static Seq<string> Authored(ProjectInstance instance)
        => Listed(instance, "NuGetPackageFolders").Add(Extensions(instance)) switch { var restored => toSeq(instance.ImportPaths).Filter(import => !restored.Exists(folder => Under(import, folder))) };

    private static string LockFile(ProjectInstance instance)
        => Path.GetFullPath(Path.Combine(instance.Directory, instance.GetPropertyValue("NuGetLockFilePath") is { Length: > 0 } named ? named : PackagesLockFileFormat.LockFileName));

    // --- [PATHS]

    private static Location Walk(string root, string folder, ISettings settings) {
        Seq<string> entries = Ancestors(root, folder).Filter(Directory.Exists).Bind(static at => toSeq(Directory.EnumerateFiles(at))).Strict();
        return new Location(
            entries.Find(static entry => Path.GetFileName(entry).Equals("global.json", StringComparison.OrdinalIgnoreCase)).Map(found => Relative(root, found)).ToSeq(),
            toSeq(settings.GetConfigFilePaths()).Choose(config => entries.Find(entry => entry.Equals(config, StringComparison.OrdinalIgnoreCase))).Map(found => Relative(root, found)));
    }

    private static Seq<string> Ancestors(string root, string folder)
        => Path.GetRelativePath(root, folder) is "." ? Seq(folder) : Seq(folder) + Optional(Path.GetDirectoryName(folder)).ToSeq().Bind(parent => Ancestors(root, parent));

    private static bool Under(string path, string folder)
        => Path.GetFullPath(path).StartsWith(Path.TrimEndingDirectorySeparator(folder) + Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase);

    private static string Escaped(string path) => GlobCharacter.Replace(path, static character => $@"\{character.Value}");

    private static string Relative(string root, string path) => Path.GetRelativePath(root, path).Replace('\\', '/').TrimEnd('/');
}

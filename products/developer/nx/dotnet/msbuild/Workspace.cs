using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Text.RegularExpressions;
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

namespace MsbuildAnalyzer;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record Benchmark(string Configuration, string Framework, string Platform, bool Host, ImmutableArray<string> Arguments, string Suite);
internal sealed record Check(string Target, ImmutableArray<string> Platforms);
internal sealed record Implicit(string Name, string Configuration, bool Linked, bool Copied, bool Native);
internal sealed record Lookups(ImmutableArray<string> Missing, ImmutableArray<string> Present, ImmutableArray<string> Variables);
internal sealed record Mode(string Configuration, ImmutableArray<string> Outputs, ImmutableArray<string> Documents, string Packed, ImmutableArray<string> Platforms);
internal sealed record NativeAsset(string Project, string File, string Archive, string Runtime, bool Local, bool Bound);
internal sealed record NativeContent(string Name, string Configuration, string Path, bool Embedded);
internal sealed record Reference(string Root, string Declared, bool Linked, bool Copied, bool NamedOutput);
internal sealed record Tracking(string Shipped, string Unshipped);
internal sealed record Workload(string Id, ImmutableArray<string> Sources);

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
    ImmutableArray<NativeContent> NativeContent,
    ImmutableArray<string> NativeRuntimes,
    ImmutableArray<string> PublishRuntimes,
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
internal sealed record Solution(ImmutableArray<string> Members, ImmutableArray<string> Inputs, ImmutableArray<string> Upgrade, ImmutableArray<string> Configurations, Lookups Lookups);
internal sealed record Report(ImmutableArray<Node> Nodes, ImmutableDictionary<string, Solution> Solutions, ImmutableArray<Failure> Failures);

internal sealed record Location(Seq<string> Build, Seq<string> NuGet, ISettings Settings) {
    public Seq<string> Loaded => Build + NuGet;

    public Workload Workload(string id, Seq<string> sources) {
        PackageSourceProvider feeds = new(Settings);
        return new(id, [.. sources.Map(source => feeds.GetPackageSourceByName(source)?.Source ?? source)]);
    }
}

internal sealed class Reads(FrozenSet<string> registered) : MSBuildFileSystemBase, ILogger {
    private readonly AsyncLocal<(ConcurrentDictionary<string, bool> Paths, ConcurrentDictionary<string, bool> Variables)> _evaluated = new();

    LoggerVerbosity ILogger.Verbosity { get => LoggerVerbosity.Diagnostic; set { } }
    string? ILogger.Parameters { get => null; set { } }

    public Seq<string> Set => toSeq(_evaluated.Value.Variables).Filter(static variable => variable.Value).Map(static variable => variable.Key);
    public Seq<string> Variables => toSeq(_evaluated.Value.Variables).Map(static variable => variable.Key).Filter(name => !registered.Contains(name));

    public override bool FileExists(string path) => Probe(path, base.FileExists(path));
    public override bool FileOrDirectoryExists(string path) => Probe(path, base.FileOrDirectoryExists(path));

    public Seq<KeyValuePair<string, bool>> Probed => toSeq(_evaluated.Value.Paths);

    public Fin<T> Within<T>(Func<Fin<T>> evaluate) {
        _evaluated.Value = (new(StringComparer.Ordinal), new(StringComparer.OrdinalIgnoreCase));
        return Try.lift(evaluate).Run();
    }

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
        .AsEnumerable().ToImmutableDictionary(static name => name, static _ => "false", StringComparer.OrdinalIgnoreCase);

    private static readonly FrozenSet<string> s_projects = FrozenSet.Create(StringComparer.OrdinalIgnoreCase, ".csproj", ".fsproj", ".vbproj");
    private static readonly FrozenSet<string> s_solutions = FrozenSet.Create(StringComparer.OrdinalIgnoreCase, ".sln", ".slnx");

    private readonly Func<string, ProjectInstance> _definition = memoUnsafe((string file) => ProjectInstance.FromProjectRootElement(ProjectRootElement.Create(file, definitions), new ProjectOptions { ProjectCollection = definitions }));
    private readonly Func<string, Fin<Location>> _locate = Locations(root, loading);

    private EvaluationContext Context { get; } = EvaluationContext.Create(EvaluationContext.SharingPolicy.Shared, reads);

    [GeneratedRegex("""--file-name[=:\s]\s*"?(?<name>[^\s"]+)"?""", RegexOptions.None, matchTimeoutMilliseconds: 1000)]
    private static partial Regex FileName { get; }

    [GeneratedRegex(@"[*?[\]{}()!]", RegexOptions.None, matchTimeoutMilliseconds: 1000)]
    private static partial Regex GlobCharacter { get; }

    [GeneratedRegex("""\bIsOS\w+\(|\$\(OS\)|\$\(NETCoreSdk\w*RuntimeIdentifier\)|\bRuntimeInformation\b""", RegexOptions.IgnoreCase | RegexOptions.CultureInvariant, matchTimeoutMilliseconds: 1000)]
    private static partial Regex HostTest { get; }

    [GeneratedRegex("""\$\(\s*MSBuildThisFile\w*\s*\)""", RegexOptions.IgnoreCase | RegexOptions.CultureInvariant, matchTimeoutMilliseconds: 1000)]
    private static partial Regex ThisFile { get; }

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
        FrozenSet<string> held = seen.Concat(frontier).ToFrozenSet(StringComparer.OrdinalIgnoreCase);
        Seq<(string File, Fin<Evaluation> Result)> read = toSeq(frontier.AsParallel().AsOrdered().Select(file => (file, reads.Within(() => Evaluate(file))))).Strict();
        Seq<string> next = toSeq(read
            .Choose(static each => each.Result.ToOption())
            .Bind(static evaluated => evaluated.References)
            .Filter(file => !held.Contains(file))
            .AsEnumerable()
            .Distinct(StringComparer.OrdinalIgnoreCase)).Strict();
        return next.IsEmpty ? read : read + Reached(next, held);
    }

    private Fin<Evaluation> Evaluate(string file) {
        string path = Path.GetFullPath(file, root);
        string folder = Path.GetDirectoryName(path.AsSpan()).ToString();
        ProjectInstance outer = Load(path, Defaults);
        string defaultConfiguration = outer.GetPropertyValue("Configuration");
        Seq<ProjectInstance> Inner(ProjectInstance parent, ImmutableDictionary<string, string> properties)
            => Listed(parent.GetPropertyValue("TargetFrameworks")) is { IsEmpty: false } listed && parent.GetPropertyValue("TargetFramework").Length is 0
                ? listed.Map(framework => Load(path, properties.SetItem("TargetFramework", framework)))
                : Seq(parent);
        Seq<ProjectInstance> evaluated = Inner(outer, Defaults);
        Seq<(string Configuration, Seq<ProjectInstance> Instances)> declared = Listed(outer.GetPropertyValue("Configurations"))
            .Filter(mode => !mode.Equals(defaultConfiguration, StringComparison.OrdinalIgnoreCase))
            .Map(mode => {
                ImmutableDictionary<string, string> properties = Defaults.SetItem("Configuration", mode);
                return (mode, Inner(Load(path, properties), properties));
            });
        Seq<ProjectInstance> builds = evaluated + declared.Bind(static mode => mode.Instances);
        Seq<ProjectInstance> instances = (Seq(outer) + builds).Distinct();
        static bool IsTest(ProjectInstance instance)
            => Flag(instance, "IsTestProject") || Flag(instance, "IsTestingPlatformApplication") || (instance.GetPropertyValue("IsTestProject").Length is 0
                && toSeq(instance.GetItems("PackageReference")).Exists(static item => item.EvaluatedInclude.Equals("Microsoft.NET.Test.Sdk", StringComparison.OrdinalIgnoreCase)
                    || item.EvaluatedInclude.Equals("Microsoft.Testing.Platform", StringComparison.OrdinalIgnoreCase)
                    || item.EvaluatedInclude.Equals("Microsoft.Testing.Platform.MSBuild", StringComparison.OrdinalIgnoreCase)));
        string Placed(string output) => Relative(root, Path.GetFullPath(output, folder));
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
            Sorted(held.Bind(static instance => Listed(instance.GetPropertyValue("NxPlatforms")))));
        Seq<(Seq<string> Authored, Seq<string> Restored)> loaded = instances.Map(Imports).Strict();
        Seq<string> imports = loaded.Bind(static row => row.Authored);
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
        Seq<ProjectItemInstance> Items(string type) => instances.Bind(instance => toSeq(instance.GetItems(type)));
        Seq<string> Paths(Seq<string> types) => types.Bind(Items).Map(static item => item.GetMetadataValue("FullPath"));
        Seq<string> Stated(string type) => Items(type).Map(static item => item.EvaluatedInclude);
        ImmutableArray<T> Named<T>(string type, string metadata, Func<string, Seq<string>, T> create)
            => [.. Items(type).AsEnumerable()
                .DistinctBy(static item => item.EvaluatedInclude, StringComparer.Ordinal)
                .OrderBy(static item => item.EvaluatedInclude, StringComparer.Ordinal)
                .Select(item => create(item.EvaluatedInclude, Listed(item.GetMetadataValue(metadata))))];
        Seq<ProjectItemInstance> natives = Items("NativeAsset").Strict();
        FrozenSet<string> producers = natives.Map(static item => item.GetMetadataValue("NxImplicitDependency")).ToFrozenSet(StringComparer.Ordinal);
        Seq<Implicit> dependencies = Items("NxImplicitDependency")
            .Map(item => new Implicit(item.EvaluatedInclude, item.GetMetadataValue("Configuration"), Kept(item, "ReferenceOutputAssembly"), Kept(item, "Private"), producers.Contains(item.EvaluatedInclude)))
            .Distinct().Strict();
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
        ImmutableArray<string> Patterns(Seq<string> read, Func<string, bool> unmatched) {
            FrozenSet<string> held = read.ToFrozenSet(StringComparer.Ordinal);
            Seq<MSBuildGlob> whole = globs.Filter(row => Outside(row.Glob.FixedDirectoryPart) && (row.Files.IsEmpty ? unmatched(row.Type) : row.Files.ForAll(held.Contains))).Map(static row => row.Glob).Strict();
            return Sorted(whole.Map(glob => $"{Escaped(Relative(root, glob.FixedDirectoryPart))}/{glob.WildcardDirectoryPart}{(glob.FilenamePart is "*.*" ? "*" : glob.FilenamePart)}")
                + toSeq(held).Filter(file => Outside(file) && !whole.Exists(glob => glob.IsMatch(file))).Map(file => Escaped(Relative(root, file))));
        }

        Seq<string> contents = Seq("EmbeddedResource", "Content", "None");
        Seq<string> content = Paths(contents);
        Seq<string> read = (imports + content
            + Paths(Seq("Compile", "AdditionalFiles", "PotentialEditorConfigFiles", "GlobalAnalyzerConfigFiles", "EditorConfigFiles", "UpToDateCheckInput"))
            + (from instance in instances
               from target in toSeq(instance.Targets.Values)
               where target.Inputs.Length > 0
               from input in Expanded(instance, target.Inputs, target.FullPath)
               select Path.GetFullPath(input, instance.Directory))).Strict();
        static bool Kept(ProjectItemInstance item, string metadata) => !item.GetMetadataValue(metadata).Equals("false", StringComparison.OrdinalIgnoreCase);
        static string Platform(ProjectInstance instance) => instance.ExpandString("$([MSBuild]::GetTargetPlatformIdentifier('$(TargetFramework)'))");
        string? Host(string property) => instances.Map(instance => instance.GetPropertyValue(property).Trim()).Find(static value => value.Length > 0).ValueUnsafe();
        Seq<string> locks = instances.Map(LockFile).Distinct().Filter(reads.FileExists);
        Seq<string> hosted = instances.Bind(static instance => Seq(instance.GetPropertyValue("NuGetPackageRoot"), instance.GetPropertyValue("NetCoreRoot"))).Filter(static at => at.Length > 0).Distinct();
        ProjectInstance primary = evaluated.Head.IfNone(outer);
        ProjectRootElement stated = ProjectRootElement.Open(path, collection);
        string outputType = primary.GetPropertyValue("OutputType");
        string projectType = outputType.Equals("Exe", StringComparison.OrdinalIgnoreCase) || outputType.Equals("WinExe", StringComparison.OrdinalIgnoreCase) ? "application" : "library";
        string? testHost = Host("TestHost");
        Seq<ProjectItemInstance> projectReferences = Items("ProjectReference").Strict();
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
                primary.GetPropertyValue("PublishExtension") is { Length: > 0 } published ? published : primary.GetPropertyValue("TargetExt"),
                instances.Exists(IsTest) || testHost is not null,
                testHost,
                Host("BenchHost"),
                [.. instances
                    .Filter(static instance => Flag(instance, "Optimize")
                        && (instance.GetPropertyValue("OutputType").Equals("Exe", StringComparison.OrdinalIgnoreCase) || instance.GetPropertyValue("BenchHost").Trim().Length > 0)
                        && instance.GetPropertyValue("TargetFramework").Length > 0
                        && toSeq(instance.GetItems("PackageReference")).Exists(static item => item.EvaluatedInclude.Equals("BenchmarkDotNet", StringComparison.OrdinalIgnoreCase)))
                    .Map(static instance => new Benchmark(
                        instance.GetPropertyValue("Configuration"),
                        instance.GetPropertyValue("TargetFramework"),
                        Platform(instance),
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
                Patterns(read + locks + held.Loaded.Map(at => Path.Combine(root, at)), static _ => true),
                Sorted(inside + held.Loaded),
                Patterns(imports + content + locks + held.Loaded.Map(at => Path.Combine(root, at)), type => contents.Exists(type.Equals)),
                Sorted(builds.Map(Assembly).Map(Placed)),
                [.. bases.Map(at => Relative(root, at)).Distinct()],
                Sorted(from locked in locks
                       from target in toSeq(PackagesLockFileFormat.Read(locked).Targets)
                       from dependency in toSeq(target.Dependencies)
                       where dependency.Type is not PackageDependencyType.Project
                       select dependency.Id),
                [.. locks.Map(locked => Relative(root, locked))],
                Relative(root, ProjectPath(outer, "ProjectAssetsFile")),
                Sorted(loaded.Bind(static row => row.Restored).Map(import => Relative(root, import))),
                Relative(root, Flag(outer, "UseArtifactsOutput")
                    ? Path.Combine(outer.GetPropertyValue("ArtifactsPath"), "test", Relative(root, path))
                    : Path.Combine(folder, "TestResults", Path.GetFileName(path))),
                [.. evaluated
                    .Bind(static instance => Platform(instance) is { Length: > 0 } targeted ? Seq(targeted) : toSeq(instance.GetItems("SupportedPlatform")).Map(static item => item.EvaluatedInclude))
                    .Distinct(StringComparer.OrdinalIgnoreCase)
                    .Order(StringComparer.Ordinal)],
                [.. dependencies.OrderBy(static named => named.Name, StringComparer.Ordinal)],
                [.. (from asset in natives
                     let source = asset.GetMetadataValue("FullPath")
                     where Under(source, root)
                     let runtime = asset.GetMetadataValue("RuntimeIdentifier")
                     select new NativeAsset(asset.GetMetadataValue("NxImplicitDependency"), Relative(root, source), asset.GetMetadataValue("PipelineArchive"), runtime,
                         runtime.Equals(asset.Project.GetPropertyValue("_NativeRuntimeIdentifier"), StringComparison.OrdinalIgnoreCase), asset.GetMetadataValue("BindingDigest").Length > 0))
                    .Distinct()
                    .OrderBy(static asset => asset.File, StringComparer.Ordinal)],
                [.. (from instance in builds
                     let preset = instance.GetPropertyValue("NativePreset")
                     where preset.Length > 0 && instance.GetPropertyValue("NativeOutputRoot").Length > 0
                     let output = Path.Combine(ProjectPath(instance, "NativeOutputRoot"), preset)
                     from type in contents
                     let embedded = type is "EmbeddedResource"
                     where embedded || evaluated.Exists(current => current == instance)
                     from item in toSeq(instance.GetItems(type))
                     where embedded || item.GetMetadataValue("Pack").Equals("true", StringComparison.OrdinalIgnoreCase)
                     let source = item.GetMetadataValue("FullPath")
                     where Under(source, output)
                     let parts = Relative(output, source).Split('/', 2)
                     where parts.Length is 2
                     let configuration = embedded ? dependencies.Find(dependency => dependency.Name.Equals(parts[0], StringComparison.Ordinal)).Map(static dependency => dependency.Configuration).IfNone(preset) : preset
                     select new NativeContent(parts[0], configuration, Relative(root, embedded ? source : Path.Combine(output, parts[0])), embedded))
                    .Distinct().OrderBy(static item => item.Path, StringComparer.Ordinal)],
                Sorted(natives.Map(static item => item.GetMetadataValue("RuntimeIdentifier"))),
                Flag(outer, "IsPublishable") ? Sorted(builds.Bind(static instance => Listed(instance.GetPropertyValue("NativeRuntimeIdentifiers")))) : [],
                Sorted(Items("BindingHeader")
                    .Filter(static item => !item.GetMetadataValue("LibraryScope").Equals("System", StringComparison.OrdinalIgnoreCase))
                    .Map(static item => item.GetMetadataValue("LibraryPath"))
                    .Filter(static library => library.Length > 0)),
                Sorted(Stated("NxTestPackage")),
                Sorted(Stated("NxEnvironmentInput") + reads.Set.Bind(name => toSeq(inherited[name]))),
                Sorted(Stated("NxRuntimeInput")),
                Sorted(Paths(Seq("NxExternalPath"))),
                Named("NxCheckTarget", "Platforms", static (target, platforms) => new Check(target, [.. platforms])),
                Named("NxWorkload", "Sources", held.Workload),
                Relative(root, outer.ExpandString("$([MSBuild]::NormalizeDirectory($(MSBuildProjectDirectory), $([MSBuild]::ValueOrDefault('$(ArtifactsPath)', '$(BaseOutputPath)'))))")),
                Flag(outer, "IncludeProjectNameInArtifactsPaths") ? outer.GetPropertyValue("ArtifactsProjectName") : "",
                Seq("Shipped", "Unshipped").Map(kept => Path.Combine(folder, $"AnalyzerReleases.{kept}.md")).Filter(reads.FileExists).Map(at => Relative(root, at)) is [var shipped, var unshipped] ? new Tracking(shipped, unshipped) : null,
                Looked(read + locks, bases + hosted + instances.Bind(static instance => Seq("ArtifactsPath", "PublishDir", "PackageOutputPath").Map(instance.GetPropertyValue)).Filter(static at => at.Length > 0).Map(at => Path.GetFullPath(at, folder)))),
            referencedFiles));
    }

    private Lookups Looked(Seq<string> read, Seq<string> owned) {
        FrozenSet<string> stated = read.ToFrozenSet(StringComparer.Ordinal);
        Seq<string> excluded = owned.Map(Path.TrimEndingDirectorySeparator).Distinct().Strict();
        (Seq<KeyValuePair<string, bool>> present, Seq<KeyValuePair<string, bool>> missing) = reads.Probed
            .Filter(probe => Under(probe.Key, root) && !stated.Contains(probe.Key) && !excluded.Exists(at => probe.Key.Equals(at, StringComparison.OrdinalIgnoreCase) || Under(probe.Key, at)))
            .Partition(static probe => probe.Value);
        return new Lookups(Sorted(missing.Map(probe => Relative(root, probe.Key))), Sorted(present.Map(probe => Relative(root, probe.Key))), Sorted(reads.Variables));
    }

    // --- [SOLUTIONS]

    public static Seq<string> SolutionProjects(SolutionFile solution)
        => toSeq(solution.ProjectsInOrder).Filter(static project => project.ProjectType is SolutionProjectType.KnownToBeMSBuildFormat).Map(static project => project.AbsolutePath);

    private Fin<Solution> ReadSolution(string file) {
        string path = Path.GetFullPath(file, root);
        ImmutableDictionary<string, string> properties = Defaults.Add("RestoreLockedMode", "true").Add("DiscoverEditorConfigFiles", "false").Add("DiscoverGlobalAnalyzerConfigFiles", "false");
        ProjectInstance Resolve(string project, Dictionary<string, string> properties, ProjectCollection projects)
            => reads.FileExists(project)
            ? Load(project, properties, ProjectEvaluationStage.Items)
            : new ProjectInstance(ProjectRootElement.Create(project, projects), properties, toolsVersion: null, projects);
        return from folder in Optional(Path.GetDirectoryName(path)).ToFin(Error.New($"{path} names no folder"))
               from state in _locate(folder)
               let solution = SolutionFile.Parse(path)
               let wrapper = SolutionImports(solution, path, folder, properties)
               let members = SolutionProjects(solution).Map(project => Relative(root, project)).Strict()
               let evaluated = members.IsEmpty ? Seq<ProjectInstance>() : toSeq(new ProjectGraph([new ProjectGraphEntryPoint(path, properties)], collection, Resolve).ProjectNodes).Map(static node => node.ProjectInstance).Strict()
               let memberSettings = toSeq(evaluated.Map(static instance => instance.Directory).AsEnumerable().Distinct(StringComparer.OrdinalIgnoreCase)).Choose(at => _locate(at).ToOption()).Bind(static location => location.Loaded)
               let loaded = evaluated.Bind(static instance => Imports(instance).Authored.Add(LockFile(instance))).Filter(reads.FileExists)
               let inputs = (wrapper + loaded).Where(at => Under(at, root)).Map(at => Relative(root, at))
               let projects = members + evaluated.Map(instance => Relative(root, instance.FullPath))
               select new Solution(
                   Sorted(projects),
                   Sorted(state.Build + memberSettings + inputs),
                   [.. state.NuGet.Order(StringComparer.Ordinal)],
                   [.. solution.SolutionConfigurations.Select(static mode => mode.ConfigurationName).Distinct(StringComparer.OrdinalIgnoreCase).Order(StringComparer.Ordinal)],
                   Looked(wrapper + loaded, []));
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

    public static Seq<string> Listed(string text) => toSeq(text.Split(';', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries));

    private static bool Flag(ProjectInstance instance, string property) => bool.TryParse(instance.GetPropertyValue(property), out bool value) && value;

    private static string ProjectPath(ProjectInstance instance, string property)
        => instance.ExpandString($"$([MSBuild]::NormalizePath($(MSBuildProjectDirectory), $({property})))");

    private static string Extensions(ProjectInstance instance) => ProjectPath(instance, "MSBuildProjectExtensionsPath");

    private static (Seq<string> Authored, Seq<string> Restored) Imports(ProjectInstance instance) {
        string extensions = Extensions(instance);
        Seq<string> packages = Listed(instance.GetPropertyValue("NuGetPackageFolders"));
        (Seq<string> restored, Seq<string> other) = toSeq(instance.ImportPaths).Partition(import => Under(import, extensions));
        string generated = Path.Combine(extensions, $"{Path.GetFileName(instance.FullPath)}.nuget.g");
        return (other.Filter(import => !packages.Exists(folder => Under(import, folder))), restored + Seq($"{generated}.props", $"{generated}.targets"));
    }

    private static string LockFile(ProjectInstance instance) => LockFile(instance.Directory, instance.GetPropertyValue("NuGetLockFilePath"));

    public static string LockFile(string directory, string named) => Path.GetFullPath(named.Length > 0 ? named : PackagesLockFileFormat.LockFileName, directory);

    // --- [PATHS]

    private static Func<string, Fin<Location>> Locations(string root, SettingsLoadingContext loading) {
        Func<string, Seq<string>> files = memoUnsafe((string at) => Directory.Exists(at) ? toSeq(Directory.EnumerateFiles(at)).Strict() : Seq<string>());
        return memoUnsafe((string folder) => Try.lift(() => {
            ISettings settings = Settings.LoadDefaultSettings(folder, configFileName: null, new XPlatMachineWideSetting(), loading);
            Seq<string> entries = Ancestors(root, folder).Bind(files).Strict();
            return new Location(
                entries.Find(static entry => Path.GetFileName(entry).Equals("global.json", StringComparison.OrdinalIgnoreCase)).Map(found => Relative(root, found)).ToSeq(),
                toSeq(settings.GetConfigFilePaths()).Choose(config => entries.Find(entry => entry.Equals(config, StringComparison.OrdinalIgnoreCase))).Map(found => Relative(root, found)),
                settings);
        }).Run());
    }

    private static Seq<string> Ancestors(string root, string folder)
        => Path.GetRelativePath(root, folder) is "." ? Seq(folder) : Seq(folder) + Optional(Path.GetDirectoryName(folder)).ToSeq().Bind(parent => Ancestors(root, parent));

    internal static bool Under(string path, string folder)
        => Path.GetFullPath(path).StartsWith(Path.TrimEndingDirectorySeparator(folder) + Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase);

    private static string Escaped(string path) => GlobCharacter.Replace(path, static character => $@"\{character.Value}");
    private static string Relative(string root, string path) => Path.GetRelativePath(root, path).Replace('\\', '/').TrimEnd('/');
}

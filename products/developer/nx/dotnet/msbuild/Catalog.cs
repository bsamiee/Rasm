using System.Collections.Generic;
using System.Text.Json;
using System.Text.RegularExpressions;
using LanguageExt.ClassInstances;
using Microsoft.Build.Construction;
using Microsoft.Build.Definition;
using Microsoft.Build.Evaluation;
using Microsoft.Build.Evaluation.Context;
using Microsoft.Extensions.DependencyModel;
using NuGet.Common;
using NuGet.Configuration;
using NuGet.Frameworks;
using NuGet.Packaging.Core;
using NuGet.ProjectModel;
using NuGet.Protocol;
using NuGet.Protocol.Core.Types;
using NuGet.Versioning;

namespace MsbuildAnalyzer;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record Consumer(NuGetFramework Framework, HashMap<EqStringOrdinalIgnoreCase, string, ProjectElement> Pinned, HashMap<EqStringOrdinalIgnoreCase, string, NuGetVersion> Supplied);

internal sealed record Manifest(string Id, string Written, NuGetVersion Version, string Band) {
    public string Package => $"{Id}.Manifest-{Band}";

    public string Spelled(NuGetVersion version) => $"{version.ToNormalizedString()}/{Band}";
}

internal sealed record Pin(ProjectElement Element, string Written, VersionRange Range, Seq<(string Id, Seq<Consumer> Consumers)> Packages) {
    public Seq<string> Ids => Packages.Map(static package => package.Id);

    public bool Admits(NuGetVersion version)
        => Range.MaxVersion is not { } bound || (Range.IsMaxInclusive ? version <= bound : version < bound && (bound.IsPrerelease || version.Version != bound.Version));

    public string Spelled(NuGetVersion version)
        => Optional(Range.MinVersion?.OriginalVersion)
            .Map(stated => (Start: Written.IndexOf(stated, StringComparison.Ordinal), stated.Length))
            .Match(Some: stated => $"{Written.AsSpan(0, stated.Start)}{version.ToNormalizedString()}{Written.AsSpan(stated.Start + stated.Length)}", None: () => Written);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static partial class Catalog {
    private static readonly Seq<string> s_pinning = Seq("PackageVersion", "GlobalPackageReference");

    [GeneratedRegex("""(?<=^|[\r\n])(?<row>[ \t]*<(?:PackageVersion|GlobalPackageReference)\s[^\r\n]*?>)[ \t]*(?=<!--)""", RegexOptions.None, matchTimeoutMilliseconds: 1000)]
    private static partial Regex Commented { get; }

    [GeneratedRegex("^(?![0-9]+$)g?[0-9a-f]{7,40}$", RegexOptions.None, matchTimeoutMilliseconds: 1000)]
    private static partial Regex Commit { get; }

    [GeneratedRegex("""\$\((?<name>\w+)""", RegexOptions.None, matchTimeoutMilliseconds: 1000)]
    private static partial Regex Reference { get; }

    public static IO<int> Upgrade(string root, string solution, Option<string> workloads, bool dry)
        => from pins in IO.lift(() => Pinned(solution))
           from rollback in IO.lift(() => workloads.Map(static file => (File: file, Content: JsonSerializer.Deserialize<JsonElement>(File.ReadAllText(file)))))
           let manifests = rollback.ToSeq().Bind(static doc => toSeq(doc.Content.EnumerateObject()))
               .Choose(static entry => entry.Value.GetString() is { } written && written.Split('/') is [var version, var band] && NuGetVersion.TryParse(version, out NuGetVersion? parsed)
                   ? Some(new Manifest(entry.Name, written, parsed, band))
                   : None)
           from released in Released(root, (pins.Bind(static pin => pin.Ids) + manifests.Map(static manifest => manifest.Package)).Distinct())
           let ranked = pins.Map(pin => (Pin: pin, Candidates: Ranked(pin, released))).Strict()
           from settled in IO.lift(() => Settled(ranked, released))
           from moved in IO.lift(() => Written(pins.Choose(pin => settled.Find(pin.Element).Filter(version => version != pin.Range.MinVersion).Map(version => (pin, pin.Spelled(version)))), dry))
           let changes = manifests.Choose(manifest => Newest(manifest, released).Map(version => (Manifest: manifest, Spelled: manifest.Spelled(version))))
           from rolled in IO.lift(() => {
               changes.Iter(static move => Console.Out.WriteLine($"{move.Manifest.Id}: {move.Manifest.Written} -> {move.Spelled}"));
               rollback.Filter(_ => !dry && !changes.IsEmpty).Iter(doc => {
                   Dictionary<string, string> versions = changes.AsEnumerable().ToDictionary(static move => move.Manifest.Id, static move => move.Spelled, StringComparer.Ordinal);
                   File.WriteAllText(doc.File, JsonSerializer.Serialize(doc.Content.EnumerateObject().ToDictionary(static entry => entry.Name, entry => versions.TryGetValue(entry.Name, out string? version) ? version : entry.Value.GetString(), StringComparer.Ordinal)));
               });
           })
           select 0;

    // --- [PROJECTS]

    private static Seq<Pin> Pinned(string solution) {
        EvaluationContext context = EvaluationContext.Create(EvaluationContext.SharingPolicy.Shared);
        using ProjectCollection collection = new();
        Project Load(string path, ImmutableDictionary<string, string> properties)
            => Project.FromFile(path, new ProjectOptions { GlobalProperties = properties, ProjectCollection = collection, EvaluationContext = context, LoadSettings = ProjectLoadSettings.DoNotEvaluateElementsWithFalseCondition });
        Seq<(ProjectElement Element, string Written, string Id, Option<Consumer> Consumer)> read =
            from project in Workspace.SolutionProjects(SolutionFile.Parse(solution))
            let outer = Load(project, Workspace.Defaults)
            let locked = Locked(outer)
            from evaluated in toSeq(outer.GetPropertyValue("TargetFrameworks").Split(';', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries)) switch {
                { IsEmpty: true } => Seq(outer),
                var frameworks => frameworks.Map(framework => Load(project, Workspace.Defaults.SetItem("TargetFramework", framework))),
            }
            let framework = NuGetFramework.Parse(evaluated.GetPropertyValue("TargetFramework"))
            let consumed = locked.Find(framework).IfNone([])
            let transitive = string.Equals(evaluated.GetPropertyValue("CentralPackageTransitivePinningEnabled"), bool.TrueString, StringComparison.OrdinalIgnoreCase)
            let direct = evaluated.GetItems("PackageReference").Select(static item => item.EvaluatedInclude).ToFrozenSet(StringComparer.OrdinalIgnoreCase)
            let rows = s_pinning.Bind(type => toSeq(evaluated.GetItems(type))).Choose(item => Optional(item.GetMetadata("Version")).Map(version =>
                version.UnevaluatedValue is ['$', '(', .. var name, ')'] && evaluated.GetProperty(name) is { Xml: { } property } && Source(evaluated, property) is var source
                    ? (Id: item.EvaluatedInclude, Element: (ProjectElement)source, Written: source.Value)
                    : (Id: item.EvaluatedInclude, Element: version.Xml, Written: version.Xml.Value))).Strict()
            let consumer = new Consumer(framework, rows.Filter(row => transitive || direct.Contains(row.Id)).Fold(HashMap<EqStringOrdinalIgnoreCase, string, ProjectElement>(), static (pinned, row) => pinned.AddOrUpdate(row.Id, row.Element)), string.Equals(evaluated.GetPropertyValue("IsRoslynComponent"), bool.TrueString, StringComparison.OrdinalIgnoreCase) ? Compiler(evaluated.GetPropertyValue("RoslynTargetsPath")) : [])
            from row in rows
            select (row.Element, row.Written, row.Id, Some(consumer).Filter(_ => consumed.Contains(row.Id)));
        return toSeq(read.AsEnumerable().GroupBy(static held => held.Element))
            .Choose(static group => VersionRange.TryParse(group.First().Written, out VersionRange? range)
                ? Some(new Pin(group.Key, group.First().Written, range, toSeq(group.GroupBy(static held => held.Id, StringComparer.OrdinalIgnoreCase)
                    .Select(static package => (package.Key, toSeq(package).Map(static held => held.Consumer).Somes().Distinct().Strict()))).Strict()))
                : None)
            .Strict();
    }

    private static ProjectPropertyElement Source(Project project, ProjectPropertyElement property)
        => toSeq(Reference.Matches(property.Value).Select(reference => project.GetProperty(reference.Groups["name"].Value)))
            .Choose(static referenced => Optional(referenced?.Xml))
            .Find(source => VersionRange.TryParse(source.Value, out VersionRange? range)
                && NuGetVersion.TryParse(project.GetPropertyValue(property.Name), out NuGetVersion? stated) && range.MinVersion == stated)
            .IfNone(property);

    private static HashMap<EqStringOrdinalIgnoreCase, string, NuGetVersion> Compiler(string roslyn) {
        using DependencyContextJsonReader reader = new();
        return toSeq(Directory.EnumerateFiles(Path.Combine(roslyn, "bincore"), "*.deps.json"))
            .Bind(file => {
                using FileStream stream = File.OpenRead(file);
                return toSeq(reader.Read(stream).RuntimeLibraries).Strict();
            })
            .Choose(static library => NuGetVersion.TryParse(library.Version, out NuGetVersion? version) ? Some((library.Name, Version: version)) : None)
            .Fold(HashMap<EqStringOrdinalIgnoreCase, string, NuGetVersion>(), static (supplied, library) => supplied.AddOrUpdate(library.Name, library.Version));
    }

    private static HashMap<NuGetFramework, FrozenSet<string>> Locked(Project project)
        => Path.Combine(project.DirectoryPath, project.GetPropertyValue("NuGetLockFilePath") is { Length: > 0 } named ? named : PackagesLockFileFormat.LockFileName) switch {
            var locked when File.Exists(locked) => toHashMap(PackagesLockFileFormat.Read(locked).Targets
                .Where(static target => string.IsNullOrEmpty(target.RuntimeIdentifier))
                .Select(static target => (target.TargetFramework, target.Dependencies.Select(static dependency => dependency.Id).ToFrozenSet(StringComparer.OrdinalIgnoreCase)))),
            _ => HashMap<NuGetFramework, FrozenSet<string>>(),
        };

    // --- [PACKAGES]

    private static IO<HashMap<string, HashMap<NuGetVersion, IPackageSearchMetadata>>> Released(string root, Seq<string> ids)
        => IO.liftAsync(async env => {
            ISettings settings = Settings.LoadDefaultSettings(root);
            PackageSourceMapping mapping = PackageSourceMapping.GetPackageSourceMapping(settings);
            using SourceCacheContext cache = new() { NoCache = true };
            Seq<(string Name, PackageMetadataResource Resource)> feeds = toSeq(await Task.WhenAll(new PackageSourceProvider(settings).LoadPackageSources()
                .Where(static source => source.IsEnabled)
                .Select(async source => (source.Name, Resource: Optional(await Repository.Factory.GetCoreV3(source).GetResourceAsync<PackageMetadataResource>(env.Token).ConfigureAwait(false))))).ConfigureAwait(false))
                .Choose(static feed => feed.Resource.Map(resource => (feed.Name, resource)));
            (string Id, Seq<IPackageSearchMetadata> Found)[] found = await Task.WhenAll(ids.Map(async id => (id, toSeq((await Task.WhenAll(feeds
                .Filter(feed => !mapping.IsEnabled || mapping.GetConfiguredPackageSources(id).Contains(feed.Name, StringComparer.OrdinalIgnoreCase))
                .Map(feed => feed.Resource.GetMetadataAsync(id, includePrerelease: true, includeUnlisted: true, cache, NullLogger.Instance, env.Token))).ConfigureAwait(false)).SelectMany(static releases => releases)).Strict()))).ConfigureAwait(false);
            return toHashMap(found.Select(static held => (held.Id, toHashMap(held.Found.AsEnumerable().DistinctBy(static release => release.Identity.Version).Select(static release => (release.Identity.Version, release))))));
        });

    private static Option<IPackageSearchMetadata> Release(HashMap<string, HashMap<NuGetVersion, IPackageSearchMetadata>> released, string id, NuGetVersion version)
        => released.Find(id).Bind(versions => versions.Find(version));

    private static bool Admitted(IPackageSearchMetadata found, Option<DateTimeOffset> prior)
        => found.IsListed && (!found.Identity.Version.IsPrerelease || (!found.Identity.Version.ReleaseLabels.Any(Commit.IsMatch) && prior.ForAll(published => found.Published >= published)));

    private static Option<Seq<PackageDependency>> Dependencies(IPackageSearchMetadata release, NuGetFramework framework)
        => release.DependencySets.ToArray() switch {
            [] => Some(Seq<PackageDependency>()),
            var groups => Optional(NuGetFrameworkUtility.GetNearest(
                    System.Array.FindAll(groups, group => StringComparer.OrdinalIgnoreCase.Equals(group.TargetFramework.Framework, framework.Framework)) is { Length: > 0 } kin ? kin : groups,
                    framework,
                    static group => group.TargetFramework))
                .Map(static group => toSeq(group.Packages)),
        };

    private static Option<NuGetVersion> Newest(Manifest manifest, HashMap<string, HashMap<NuGetVersion, IPackageSearchMetadata>> released) {
        Option<DateTimeOffset> prior = Release(released, manifest.Package, manifest.Version).Bind(static found => Optional(found.Published));
        return Optional(released.Find(manifest.Package).ToSeq()
                .Bind(static versions => versions.Values.ToSeq())
                .Filter(found => found.Identity.Version > manifest.Version && Admitted(found, prior))
                .AsEnumerable()
                .Max(static found => found.Identity.Version));
    }

    // --- [VERSIONS]

    private static Seq<NuGetVersion> Ranked(Pin pin, HashMap<string, HashMap<NuGetVersion, IPackageSearchMetadata>> released) {
        bool Usable(NuGetVersion current, NuGetVersion version)
            => (from package in pin.Packages
                let prior = Release(released, package.Id, current).Bind(static found => Optional(found.Published))
                select Release(released, package.Id, version).Exists(found =>
                    Admitted(found, prior) && package.Consumers.ForAll(consumer => Dependencies(found, consumer.Framework).IsSome && consumer.Supplied.Find(package.Id).ForAll(supplied => (version.Major, version.Minor).CompareTo((supplied.Major, supplied.Minor)) <= 0))))
            .ForAll(identity);
        return Optional(pin.Range.MinVersion).ToSeq().Bind(current => toSeq(pin.Ids.Bind(id => released.Find(id).ToSeq()).Bind(static versions => versions.Keys.ToSeq()).Distinct().OrderDescending())
            .Filter(version => (version > current || !pin.Ids.ForAll(id => Release(released, id, current).IsSome)) && version != current && pin.Admits(version) && Usable(current, version))
            .Add(current));
    }

    private static HashMap<ProjectElement, NuGetVersion> Settled(Seq<(Pin Pin, Seq<NuGetVersion> Candidates)> ranked, HashMap<string, HashMap<NuGetVersion, IPackageSearchMetadata>> released) {
        Seq<(Pin Pin, Seq<NuGetVersion> Candidates)> movable = ranked.Filter(static row => !row.Candidates.IsEmpty);
        ImmutableDictionary<ProjectElement, Seq<NuGetVersion>> candidates = movable.AsEnumerable().ToImmutableDictionary(static row => row.Pin.Element, static row => row.Candidates);
        ImmutableDictionary<ProjectElement, Seq<NuGetVersion>> solved = LanguageExt.List.unfold(
            Seq((Remaining: movable.Map(static row => row.Pin), Choices: candidates)),
            pending => pending.Head.Map(plan => (plan, plan.Remaining.Head.ToSeq().Bind(pin =>
                from version in plan.Choices[pin.Element]
                let held = plan.Choices.SetItem(pin.Element, Seq(version))
                let required = (from package in pin.Packages
                                from found in Release(released, package.Id, version).ToSeq()
                                from consumer in package.Consumers
                                from dependencies in Dependencies(found, consumer.Framework).ToSeq()
                                from dependency in dependencies
                                from target in consumer.Pinned.Find(dependency.Id).ToSeq()
                                where held.ContainsKey(target)
                                select (Target: target, Range: dependency.VersionRange))
                    .AsEnumerable().ToLookup(static link => link.Target, static link => link.Range)
                let narrowed = required.Select(ranges => KeyValuePair.Create(ranges.Key, held[ranges.Key].Filter(candidate => ranges.All(range => range.Satisfies(candidate))))).ToArray()
                where narrowed.All(static row => !row.Value.IsEmpty)
                select (Remaining: plan.Remaining.Tail, Choices: held.SetItems(narrowed))) + pending.Tail)))
            .FirstOrDefault(static plan => plan.Remaining.IsEmpty).Choices ?? throw new InvalidOperationException("No catalog versions satisfy the dependencies of every pinned package.");
        return toHashMap(toSeq(solved).Choose(static row => row.Value.Head.Map(version => (row.Key, version))));
    }

    // --- [FILES]

    private static void Written(Seq<(Pin Pin, string Spelled)> moves, bool dry) {
        toSeq(moves.AsEnumerable().GroupBy(static move => move.Pin.Element.ContainingProject, static move => (move.Pin.Element.Location, move.Pin.Written, move.Spelled)))
            .Filter(_ => !dry)
            .Iter(static file => File.WriteAllText(file.Key.FullPath, Aligned(Edited(File.ReadAllText(file.Key.FullPath, file.Key.Encoding), file)), file.Key.Encoding));
        moves.Iter(static move => Console.Out.WriteLine($"{string.Join(", ", move.Pin.Ids)}: {move.Pin.Written} -> {move.Spelled}"));
    }

    private static string Aligned(string text) {
        int column = Commented.Matches(text).Select(static match => match.Groups["row"].Length).DefaultIfEmpty().Max() + 1;
        return Commented.Replace(text, match => match.Groups["row"].Value.PadRight(column));
    }

    private static string Edited(string text, IEnumerable<(ElementLocation Location, string Written, string Spelled)> moves) {
        int[] lines = [0, .. text.Index().Where(static at => at.Item is '\n').Select(static at => at.Index + 1)];
        return moves
            .Select(move => (Start: text.IndexOf(move.Written, lines[move.Location.Line - 1] + move.Location.Column - 1, StringComparison.Ordinal), move.Written, move.Spelled))
            .OrderByDescending(static move => move.Start)
            .Aggregate(text, static (held, move) => held.Remove(move.Start, move.Written.Length).Insert(move.Start, move.Spelled));
    }
}

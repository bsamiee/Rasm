using System.Collections.Generic;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using System.Xml;
using System.Xml.Linq;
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

internal sealed record Pin(ProjectElement Element, string Written, VersionRange Range, Seq<(string Id, Seq<Consumer> Consumers)> Packages) {
    public Seq<string> Ids => Packages.Map(static package => package.Id);

    public bool Admits(NuGetVersion version)
        => new VersionRange(version, includeMinVersion: true, Range.MaxVersion, Range.IsMaxInclusive).Satisfies(version)
            && !(version.IsPrerelease && Range is { IsMaxInclusive: false, MaxVersion: { IsPrerelease: false } bound } && version.Version == bound.Version);

    public string Spelled(NuGetVersion version) => new VersionRange(version, Range.IsMinInclusive, Range.MaxVersion, Range.IsMaxInclusive).ToShortString();
}

internal sealed record Manifest(string Id, string Written, NuGetVersion Version, string Band) {
    public string Package => $"{Id}.Manifest-{Band}";

    public string Spelled(NuGetVersion version) => $"{version.ToNormalizedString()}/{Band}";
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static partial class Catalog {
    private static readonly Seq<string> s_pinning = Seq("PackageVersion", "GlobalPackageReference");

    [GeneratedRegex("^(?![0-9]+$)g?[0-9a-f]{7,40}$", RegexOptions.None, matchTimeoutMilliseconds: 1000)]
    private static partial Regex Commit { get; }

    [GeneratedRegex("""\$\((?<name>\w+)""", RegexOptions.None, matchTimeoutMilliseconds: 1000)]
    private static partial Regex Reference { get; }

    [GeneratedRegex("""(?<=^|[\r\n])(?<row>[ \t]*<(?:PackageVersion|GlobalPackageReference)\s[^\r\n]*?>)[ \t]*(?=<!--)""", RegexOptions.None, matchTimeoutMilliseconds: 1000)]
    private static partial Regex Commented { get; }

    public static IO<int> Upgrade(string root, string solution, Option<string> workloads, bool dry)
        => from pins in IO.lift(() => Pinned(solution))
           from manifests in IO.lift(() => workloads.Map(Manifests).IfNone(Seq<Manifest>()))
           from released in Released(root, (pins.Bind(static pin => pin.Ids) + manifests.Map(static manifest => manifest.Package)).Distinct())
           let ranked = pins.Map(pin => (Pin: pin, Candidates: Ranked(pin, released))).Strict()
           from settled in IO.lift(() => Settled(ranked, released))
           from moved in IO.lift(() => Written(ranked.Choose(held => settled.Find(held.Pin.Element).Filter(version => held.Candidates.Last.Exists(current => version != current)).Map(version => (held.Pin, Spelled: held.Pin.Spelled(version)))), dry))
           from rolled in IO.lift(() => workloads.Map(file => Rolled(file, manifests.Choose(manifest => Newest(manifest, released).Map(version => (Manifest: manifest, Spelled: manifest.Spelled(version)))), dry)).IfNone(0))
           select moved | rolled;

    private static Seq<Manifest> Manifests(string file) {
        using JsonDocument document = JsonDocument.Parse(File.ReadAllText(file));
        return toSeq(document.RootElement.EnumerateObject())
            .Choose(static entry => entry.Value.GetString() is { } written && written.Split('/') is [var version, var band] && NuGetVersion.TryParse(version, out NuGetVersion? parsed)
                ? Some(new Manifest(entry.Name, written, parsed, band))
                : None)
            .Strict();
    }

    private static Option<NuGetVersion> Newest(Manifest manifest, HashMap<string, HashMap<NuGetVersion, IPackageSearchMetadata>> released) {
        Option<DateTimeOffset> prior = Release(released, manifest.Package, manifest.Version).Bind(static found => Optional(found.Published));
        return toSeq(released.Find(manifest.Package).ToSeq()
                .Bind(static versions => versions.Values.ToSeq())
                .Filter(found => found.Identity.Version > manifest.Version && Admitted(found, prior))
                .Map(static found => found.Identity.Version)
                .AsEnumerable()
                .OrderDescending())
            .Head;
    }

    private static int Rolled(string file, Seq<(Manifest Manifest, string Spelled)> moves, bool dry) {
        Optional(moves.Fold(File.ReadAllText(file), static (held, move) => held.Replace($"\"{move.Manifest.Written}\"", $"\"{move.Spelled}\"", StringComparison.Ordinal)))
            .Filter(_ => !dry && !moves.IsEmpty)
            .Iter(rolled => File.WriteAllText(file, rolled));
        moves.Iter(static move => Console.Out.WriteLine($"{move.Manifest.Id}: {move.Manifest.Written} -> {move.Spelled}"));
        return 0;
    }

    private static bool Admitted(IPackageSearchMetadata found, Option<DateTimeOffset> prior)
        => found.IsListed && (!found.Identity.Version.IsPrerelease || (!found.Identity.Version.ReleaseLabels.Any(Commit.IsMatch) && prior.ForAll(published => found.Published >= published)));

    private static Seq<Pin> Pinned(string solution) {
        EvaluationContext context = EvaluationContext.Create(EvaluationContext.SharingPolicy.Shared);
        using ProjectCollection collection = new();
        Project Load(string path, ImmutableDictionary<string, string> properties)
            => Project.FromFile(path, new ProjectOptions { GlobalProperties = properties, ProjectCollection = collection, EvaluationContext = context });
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

    private static Option<Seq<PackageDependency>> Dependencies(IPackageSearchMetadata release, NuGetFramework framework)
        => release.DependencySets.ToArray() switch {
            [] => Some(Seq<PackageDependency>()),
            var groups => Optional(NuGetFrameworkUtility.GetNearest(
                    System.Array.FindAll(groups, group => StringComparer.OrdinalIgnoreCase.Equals(group.TargetFramework.Framework, framework.Framework)) is { Length: > 0 } kin ? kin : groups,
                    framework,
                    static group => group.TargetFramework))
                .Map(static group => toSeq(group.Packages)),
        };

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

    private static int Written(Seq<(Pin Pin, string Spelled)> moves, bool dry) {
        (string Path, Encoding Encoding, string Text)[] edits =
            [.. from file in moves.AsEnumerable().GroupBy(static move => move.Pin.Element.ContainingProject.FullPath, StringComparer.Ordinal)
                let encoding = file.First().Pin.Element.ContainingProject.Encoding
                let pins = file.ToFrozenDictionary(static move => (move.Pin.Element.Location.Line, move.Pin.Element.Location.Column), static move => (move.Pin.Range, move.Spelled))
                select (file.Key, encoding, Aligned(string.Concat(Edited(file.Key, File.ReadAllText(file.Key, encoding), pins))))];
        toSeq(edits).Filter(_ => !dry).Iter(static file => {
            string staging = Path.Combine(Path.GetDirectoryName(file.Path.AsSpan()).ToString(), Path.GetRandomFileName());
            FileStream stream = new(staging, FileMode.CreateNew, FileAccess.Write, FileShare.None);
            try {
                using (stream) {
                    using StreamWriter output = new(stream, file.Encoding, leaveOpen: true);
                    output.Write(file.Text);
                }

                if (!OperatingSystem.IsWindows())
                    File.SetUnixFileMode(staging, File.GetUnixFileMode(file.Path));
                File.Replace(staging, file.Path, destinationBackupFileName: null);
            } finally {
                File.Delete(staging);
            }
        });
        moves.Iter(static move => Console.Out.WriteLine($"{string.Join(", ", move.Pin.Ids)}: {move.Pin.Written} -> {move.Spelled}"));
        return 0;
    }

    private static string Aligned(string text) {
        int column = Commented.Matches(text).Select(static match => match.Groups["row"].Length).DefaultIfEmpty().Max() + 1;
        return Commented.Replace(text, match => match.Groups["row"].Value.PadRight(column));
    }

    private static Seq<ReadOnlyMemory<char>> Edited(string path, string text, FrozenDictionary<(int Line, int Column), (VersionRange Range, string Spelled)> spelled) {
        int[] lines = [0, .. text.Index().Where(at => at.Item is '\n' || (at.Item is '\r' && (at.Index + 1 == text.Length || text[at.Index + 1] is not '\n'))).Select(static at => at.Index + 1)];
        int Offset(IXmlLineInfo at) => lines[at.LineNumber - 1] + at.LinePosition - 1;
        (XObject Node, string Version)[] selected =
            [.. from element in XDocument.Parse(text, LoadOptions.SetLineInfo | LoadOptions.PreserveWhitespace).Descendants()
                from node in element.Attributes().Append<XObject>(element)
                let location = (IXmlLineInfo)node
                let pin = spelled.GetValueOrDefault((location.LineNumber, location.LinePosition - 1))
                where pin.Range is { } before && VersionRange.TryParse(node is XAttribute attribute ? attribute.Value : element.Value, out VersionRange? range) && range.Equals(before)
                select (node, pin.Spelled)];
        if (selected.Length != spelled.Count)
            throw new InvalidDataException($"{path} changed while resolving its catalog versions.");
        (int Start, int End, string Version)[] edits =
            [.. from position in selected
                let quote = position.Node is XAttribute ? text.IndexOfAny(['"', '\''], Offset(position.Node)) : -1
                from part in position.Node is XElement owner
                    ? owner.Nodes().OfType<XText>().Where(static value => !string.IsNullOrWhiteSpace(value.Value)).Index()
                        .Select(held => (Start: Offset(held.Item), Close: held.Item is XCData ? "]]>" : "<", Version: held.Index is 0 ? position.Version : ""))
                    : [(Start: quote + 1, Close: text[quote].ToString(), position.Version)]
                let end = text.IndexOf(part.Close, part.Start, StringComparison.Ordinal)
                let content = text.AsMemory(part.Start, end - part.Start).TrimStart()
                select (end - content.Length, end - content.Length + content.TrimEnd().Length, part.Version)];
        return toSeq(edits.Append((Start: text.Length, End: text.Length, Version: "")).Index())
            .Bind(held => Seq(text.AsMemory((held.Index is 0 ? 0 : edits[held.Index - 1].End)..held.Item.Start), held.Item.Version.AsMemory()))
            .Strict();
    }
}

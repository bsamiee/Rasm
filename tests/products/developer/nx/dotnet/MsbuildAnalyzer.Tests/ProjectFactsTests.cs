using System.Text.Json;
using Xunit;

namespace MsbuildAnalyzer.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class ProjectFactsWorkspace() : Analyzed(
        ("graph/Directory.Build.props", """<Project><ItemGroup Condition="'$(MSBuildProjectName)' == 'App'"><ProjectReference Include="$(MSBuildThisFileDirectory)libs/Shared/Shared.csproj" /></ItemGroup></Project>"""),
        ("graph/apps/App/App.csproj", TempWorkspace.Project("""<ItemGroup><ProjectReference Include="../../libs/Core/Core.csproj" /></ItemGroup>""")),
        ("graph/libs/Core/Core.csproj", TempWorkspace.Project()),
        ("graph/libs/Shared/Shared.csproj", TempWorkspace.Project()),
        ("locked/App/App.csproj", TempWorkspace.Project()),
        ("locked/App/packages.lock.json", Lock),
        ("locked/Custom/Custom.csproj", TempWorkspace.Project("<PropertyGroup><NuGetLockFilePath>locks/custom.json</NuGetLockFilePath></PropertyGroup>")),
        ("locked/Custom/locks/custom.json", JsonElement.Parse("""{ "version": 2, "dependencies": { "net10.0": {} } }""").GetRawText()),
        ("stated/Plugin/Plugin.csproj", """<Project Sdk="Microsoft.NET.Sdk"><PropertyGroup><TargetFrameworks>net10.0;net10.0-windows</TargetFrameworks><EnableWindowsTargeting>true</EnableWindowsTargeting></PropertyGroup><ItemGroup><NxTag Include="host:rhino" /><NxImplicitDependency Include="Host" /></ItemGroup><ItemGroup Condition="'$(TargetFramework)' == 'net10.0-windows'"><NxTag Include="os:windows" /><NxEnvironmentInput Include="HOST_INSTALLER" /></ItemGroup></Project>"""),
        ("stated/External/External.csproj", TempWorkspace.Project($"""<ItemGroup><UpToDateCheckInput Include="{typeof(ProjectFactsTests).Assembly.Location}" /><UpToDateCheckInput Include="Inside.txt" /></ItemGroup>""")),
        ("stated/External/Inside.txt", ""),
        ("stated/Rules/Rules.csproj", TempWorkspace.Project("""<ItemGroup><AdditionalFiles Include="AnalyzerReleases.Shipped.md;AnalyzerReleases.Unshipped.md" /></ItemGroup>""")),
        ("stated/Rules/AnalyzerReleases.Shipped.md", ""),
        ("stated/Rules/AnalyzerReleases.Unshipped.md", ""),
        ("release/nuget.config", """<configuration><config><add key="defaultPushSource" value="https://api.nuget.org/v3/index.json" /></config></configuration>"""),
        ("release/Directory.Build.props", "<Project><PropertyGroup><Version>2.0.0</Version></PropertyGroup></Project>"),
        ("release/Own/Own.csproj", TempWorkspace.Project("<PropertyGroup><Version>1.0.0</Version><PackageId>fixture-own</PackageId></PropertyGroup>")),
        ("release/Inherited/Inherited.csproj", TempWorkspace.Project("<PropertyGroup><IsPackable>false</IsPackable><PackageId>fixture-inherited</PackageId></PropertyGroup>"))
) {
    public static string Lock { get; } = JsonElement.Parse("""
        {
          "version": 2,
          "dependencies": {
            "net10.0": {
              "Serilog.Sinks.File": { "type": "Direct", "requested": "[7.0.0, )", "resolved": "7.0.0", "contentHash": "sha512-file", "dependencies": { "Serilog": "4.3.0", "Serilog.Formatting": "1.0.0" } },
              "Serilog": { "type": "Transitive", "resolved": "4.3.0", "contentHash": "sha512-serilog" },
              "Serilog.Formatting": { "type": "Transitive", "resolved": "1.0.0", "contentHash": "sha512-formatting", "dependencies": { "Serilog": "4.3.0" } },
              "core": { "type": "Project" }
            },
            "net10.0-windows": {
              "Serilog": { "type": "Transitive", "resolved": "4.3.0", "contentHash": "sha512-serilog" }
            }
          }
        }
        """).GetRawText();
}

public sealed class ProjectFactsTests(ProjectFactsWorkspace analyzed) : IClassFixture<ProjectFactsWorkspace> {

    // --- [GRAPH]

    [Fact]
    public void ReferencesNameTheFileDeclaringEach() =>
        Assert.Equal(
            [("graph/libs/Core", "graph/apps/App/App.csproj"), ("graph/libs/Shared", "graph/Directory.Build.props")],
            analyzed.Node("graph/apps/App/App.csproj").References
                .Select(static reference => (reference.Root, reference.Declared))
                .Order());

    [Fact]
    public void LockedPackagesAreTheLockFileGraphOnceEachWithoutProjects() {
        Node node = analyzed.Node("locked/App/App.csproj");

        Assert.Equal(
            [
                ("Serilog", "4.3.0", "sha512-serilog", false, ""),
                ("Serilog.Formatting", "1.0.0", "sha512-formatting", false, "Serilog"),
                ("Serilog.Sinks.File", "7.0.0", "sha512-file", true, "Serilog,Serilog.Formatting"),
            ],
            node.Packages
                .Select(static package => (package.Id, package.Version, package.Hash, package.Direct, Dependencies: string.Join(',', package.Dependencies.Order(StringComparer.Ordinal))))
                .OrderBy(static package => package.Id, StringComparer.Ordinal));
        Assert.Equal(["locked/App/packages.lock.json"], node.Locks);
    }

    [Fact]
    public void LockFileIsTheOneNuGetLockFilePathNames() =>
        Assert.Equal(["locked/Custom/locks/custom.json"], analyzed.Node("locked/Custom/Custom.csproj").Locks);

    // --- [STATED]

    [Fact]
    public void TagsEnvironmentInputsAndPlatformsComeFromEveryFrameworkEvaluationAndImplicitDependenciesFromTheProject() {
        Node node = analyzed.Node("stated/Plugin/Plugin.csproj");

        Assert.Equal(["host:rhino", "os:windows"], node.Tags);
        Assert.Equal(["HOST_INSTALLER"], node.Environment);
        Assert.Equal(["Host"], node.Implicit);
        Assert.Equal(["Linux", "Windows", "macOS"], node.Platforms);
    }

    [Fact]
    public void ExternalFilesAreTheBuildInputsOutsideTheWorkspace() =>
        Assert.Equal([typeof(ProjectFactsTests).Assembly.Location], analyzed.Node("stated/External/External.csproj").External);

    [Fact]
    public void ReleaseNotesAreTheAnalyzerReleaseFilesOfTheProject() {
        Assert.Equal(new Tracking("stated/Rules/AnalyzerReleases.Shipped.md", "stated/Rules/AnalyzerReleases.Unshipped.md"), analyzed.Node("stated/Rules/Rules.csproj").Releases);
        Assert.Null(analyzed.Node("stated/External/External.csproj").Releases);
    }

    // --- [RELEASE]

    [Fact]
    public void PackablePackageIsNamedByItsPackageIdAndVersionedByItsOwnFile() {
        Node own = analyzed.Node("release/Own/Own.csproj");
        Node inherited = analyzed.Node("release/Inherited/Inherited.csproj");

        Assert.Equal(("fixture-own", true, true), (own.Name, own.Versioned, own.Pushed));
        Assert.Equal(("Inherited", false, true), (inherited.Name, inherited.Versioned, inherited.Pushed));
        Assert.False(analyzed.Node("graph/libs/Core/Core.csproj").Pushed);
    }
}

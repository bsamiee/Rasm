using System.Collections.Generic;
using System.Text.Json;
using Xunit;

namespace MsbuildAnalyzer.Tests;

// --- [FIXTURES] ------------------------------------------------------------------------

public sealed class ProjectFactsWorkspace() : Analyzed(
        ("graph/Directory.Build.props", """
            <Project>
              <ItemGroup Condition="'$(MSBuildProjectName)' == 'App'">
                <ProjectReference Include="$(MSBuildThisFileDirectory)libs/Shared/Shared.csproj" OutputItemType="Analyzer" ReferenceOutputAssembly="false" />
              </ItemGroup>
            </Project>
            """),
        ("graph/apps/App/App.csproj", TempWorkspace.Project("""<ItemGroup><ProjectReference Include="../../libs/Core/Core.csproj" /></ItemGroup>""")),
        ("graph/libs/Core/Core.csproj", TempWorkspace.Project()),
        ("graph/libs/Shared/Shared.csproj", TempWorkspace.Project()),
        ("locked/App/App.csproj", TempWorkspace.Project()),
        ("locked/App/packages.lock.json", Lock),
        ("locked/Custom/Custom.csproj", TempWorkspace.Project("<PropertyGroup><NuGetLockFilePath>locks/custom.json</NuGetLockFilePath></PropertyGroup>")),
        ("locked/Custom/locks/custom.json", JsonElement.Parse("""{ "version": 2, "dependencies": { "net10.0": {} } }""").GetRawText()),
        ("stated/Plugin/Plugin.csproj", """
            <Project Sdk="Microsoft.NET.Sdk">
              <PropertyGroup>
                <TargetFrameworks>net10.0;net10.0-windows</TargetFrameworks>
                <EnableWindowsTargeting>true</EnableWindowsTargeting>
                <TestHost>rhino</TestHost>
              </PropertyGroup>
              <ItemGroup>
                <NxImplicitDependency Include="Host" />
                <NxTestPackage Include="Shell" />
              </ItemGroup>
              <ItemGroup Condition="'$(TargetFramework)' == 'net10.0-windows'">
                <NxEnvironmentInput Include="HOST_INSTALLER" />
                <NxTestPackage Include="Installer" />
              </ItemGroup>
            </Project>
            """),
        ("stated/App/App.csproj", TempWorkspace.Project()),
        ("stated/Rules/Rules.csproj", TempWorkspace.Project()),
        ("stated/Rules/AnalyzerReleases.Shipped.md", ""),
        ("stated/Rules/AnalyzerReleases.Unshipped.md", ""),
        ("release/Directory.Build.props", "<Project><PropertyGroup><Version>2.0.0</Version></PropertyGroup></Project>"),
        ("release/Own/Own.csproj", TempWorkspace.Project("<PropertyGroup><Version>1.0.0</Version><PackageId>acme-own</PackageId></PropertyGroup>")),
        ("release/Inherited/Inherited.csproj", TempWorkspace.Project("<PropertyGroup><IsPackable>false</IsPackable><PackageId>acme-inherited</PackageId></PropertyGroup>"))
) {
    public static string Lock { get; } = JsonElement.Parse("""
        {
          "version": 2,
          "dependencies": {
            "net10.0": {
              "Serilog.Sinks.File": { "type": "Direct", "requested": "[7.0.0, )", "resolved": "7.0.0", "contentHash": "sha512-file",
                "dependencies": { "Serilog": "4.3.0", "Serilog.Formatting": "1.0.0" } },
              "Serilog": { "type": "Transitive", "resolved": "4.3.0", "contentHash": "sha512-serilog" },
              "Serilog.Formatting": { "type": "Transitive", "resolved": "1.0.0", "contentHash": "sha512-formatting", "dependencies": { "Serilog": "4.3.0" } },
              "core": { "type": "Project" }
            },
            "net10.0-windows": {
              "serilog": { "type": "Direct", "requested": "[4.3.0, )", "resolved": "4.3.0", "contentHash": "sha512-serilog", "dependencies": { "Serilog.Platform": "2.0.0" } },
              "Serilog.Platform": { "type": "Transitive", "resolved": "2.0.0", "contentHash": "sha512-platform" }
            }
          }
        }
        """).GetRawText();
}

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ProjectFactsTests(ProjectFactsWorkspace analyzed) : IClassFixture<ProjectFactsWorkspace> {

    // --- [GRAPH]

    [Fact]
    public void PreservesWhetherAnImportedReferenceSuppliesCompilerTools()
        => Assert.Equal(
            [("graph/libs/Core", "graph/apps/App/App.csproj", true, false), ("graph/libs/Shared", "graph/Directory.Build.props", false, true)],
            analyzed.Node("graph/apps/App/App.csproj").References
                .Select(static reference => (reference.Root, reference.Declared, reference.Linked, reference.NamedOutput))
                .OrderBy(static reference => reference.Root, StringComparer.Ordinal));

    [Fact]
    public void SharedPackageVersionKeepsDirectEdgesAndDependenciesFromEveryFramework() {
        Node node = analyzed.Node("locked/App/App.csproj");

        Assert.Equal(
            [
                ("Serilog", "4.3.0", "sha512-serilog", true, "Serilog.Platform"),
                ("Serilog.Formatting", "1.0.0", "sha512-formatting", false, "Serilog"),
                ("Serilog.Platform", "2.0.0", "sha512-platform", false, ""),
                ("Serilog.Sinks.File", "7.0.0", "sha512-file", true, "Serilog,Serilog.Formatting"),
            ],
            node.Packages
                .Select(static package => (package.Id, package.Version, package.Hash, package.Direct, Dependencies: string.Join(',', package.Dependencies.Order(StringComparer.Ordinal))))
                .OrderBy(static package => package.Id, StringComparer.Ordinal));
        Assert.Equal(["locked/App/packages.lock.json"], node.Locks);
    }

    [Fact]
    public void LockFileIsTheOneNuGetLockFilePathNames() => Assert.Equal(["locked/Custom/locks/custom.json"], analyzed.Node("locked/Custom/Custom.csproj").Locks);

    // --- [METADATA]

    [Fact]
    public void TestHostEnvironmentInputsTestPackagesAndPlatformsComeFromEveryFrameworkEvaluationAndImplicitDependenciesFromTheProject() {
        Node node = analyzed.Node("stated/Plugin/Plugin.csproj");

        Assert.Equal("rhino", node.TestHost);
        Assert.Equal("library", node.ProjectType);
        Assert.Contains("HOST_INSTALLER", node.Environment, StringComparer.Ordinal);
        Assert.Equal(["Installer", "Shell"], node.TestPackages);
        Assert.Equal([new Implicit("Host", Linked: true, Copied: true)], node.Implicit);
        Assert.Equal(["Linux", "Windows", "macOS"], node.Platforms);
    }

    [Fact]
    public void ReleaseNotesAreTheAnalyzerReleaseFilesOfTheProject() {
        Assert.Equal(new Tracking("stated/Rules/AnalyzerReleases.Shipped.md", "stated/Rules/AnalyzerReleases.Unshipped.md"), analyzed.Node("stated/Rules/Rules.csproj").Releases);
        Assert.Null(analyzed.Node("stated/App/App.csproj").Releases);
    }

    [Fact]
    public void PackablePackageIsNamedByItsPackageIdAndVersionedByItsOwnFile() {
        Node own = analyzed.Node("release/Own/Own.csproj");
        Node inherited = analyzed.Node("release/Inherited/Inherited.csproj");

        Assert.Equal(("acme-own", "1.0.0"), (own.Name, own.Version));
        Assert.Equal("Inherited", inherited.Name);
        Assert.Null(inherited.Version);
    }

    // --- [EVALUATION]

    [Fact]
    public async Task TracksEnvironmentPropertiesReadWhileEvaluatingTheProject() {
        using TempWorkspace workspace = new();
        workspace.Write("App/App.csproj", TempWorkspace.Project("<PropertyGroup><Stamp>$(ProofSchemaRoot)$(ProofSchemaEdition)</Stamp></PropertyGroup>"));

        Report report = await workspace.AnalyzeAsync(
            ["App/App.csproj"],
            TestContext.Current.CancellationToken,
            new Dictionary<string, string?>(StringComparer.Ordinal) { ["ProofSchemaRoot"] = "schemas", ["ProofSchemaEdition"] = null, ["ProofUnrelated"] = "other" });

        Node node = Assert.Single(report.Nodes);
        Assert.Contains("ProofSchemaRoot", node.Environment, StringComparer.Ordinal);
        Assert.DoesNotContain("ProofUnrelated", node.Environment, StringComparer.OrdinalIgnoreCase);
        Assert.Contains("ProofSchemaRoot", report.Variables, StringComparer.Ordinal);
        Assert.Contains("ProofSchemaEdition", report.Variables, StringComparer.Ordinal);
        Assert.DoesNotContain("ProofUnrelated", report.Variables, StringComparer.OrdinalIgnoreCase);
    }

    [Fact]
    public async Task EvaluatesOnlyRequestedProjectAndTransitiveProjectReferences() {
        using TempWorkspace workspace = new();
        workspace
            .Write("apps/App/App.csproj", TempWorkspace.Project("""<ItemGroup><ProjectReference Include="../../libs/Core/Core.csproj" /></ItemGroup>"""))
            .Write("libs/Core/Core.csproj", TempWorkspace.Project())
            .Write("libs/Unrelated/Unrelated.csproj", TempWorkspace.Project());

        Report report = await workspace.AnalyzeAsync(["apps/App/App.csproj"], TestContext.Current.CancellationToken);

        Assert.Equal(["apps/App/App.csproj", "libs/Core/Core.csproj"], report.Nodes.Select(static node => node.File).Order(StringComparer.Ordinal), StringComparer.Ordinal);
    }
}

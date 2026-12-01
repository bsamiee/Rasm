using System.IO.Compression;
using Xunit;

namespace MsbuildAnalyzer.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class CatalogTests : IDisposable {
    private const string Catalog = """
        <Project>
            <PropertyGroup>
                <ManagePackageVersionsCentrally>true</ManagePackageVersionsCentrally>
                <FakeCVersion>1.0.0</FakeCVersion>
            </PropertyGroup>
            <ItemGroup>
                <PackageVersion Include="Fake.B"      Version="[1.0.0, 2.0.0)" />     <!-- ranged row -->
                <PackageVersion Include="Fake.A"      Version="1.0.0" />              <!-- plain row -->
                <PackageVersion Include="Fake.C"      Version="$(FakeCVersion)" />    <!-- property row -->
                <PackageVersion Include="Fake.D"      Version="[1.0.0]" />            <!-- exact row -->
            </ItemGroup>
        </Project>
        """;

    private readonly TempWorkspace workspace = new();

    public void Dispose() => workspace.Dispose();

    private CatalogTests Feed() {
        workspace
            .Write("nuget.config", """<configuration><packageSources><clear /><add key="feed" value="feed" /></packageSources></configuration>""")
            .Write("Directory.Packages.props", Catalog)
            .Write("Workspace.slnx", """<Solution><Project Path="app/app.csproj" /></Solution>""")
            .Write("feed/.keep", "")
            .Write("app/app.csproj", TempWorkspace.Project("""<ItemGroup><PackageReference Include="Fake.A" /><PackageReference Include="Fake.B" /><PackageReference Include="Fake.C" /><PackageReference Include="Fake.D" /></ItemGroup>"""));
        foreach ((string id, string version) in from id in (string[])["Fake.A", "Fake.B", "Fake.C", "Fake.D"] from version in (string[])["1.0.0", "1.2.0", "1.10.0", "2.0.0"] select (id, version)) Pack(id, version, days: 0);
        return this;
    }

    private void Pack(string id, string version, int days) {
        string file = workspace.Located($"feed/{id}.{version}.nupkg");
        using (ZipArchive archive = ZipFile.Open(file, ZipArchiveMode.Create)) {
            using StreamWriter nuspec = new(archive.CreateEntry($"{id}.nuspec").Open());
            nuspec.Write($"""<?xml version="1.0"?><package xmlns="http://schemas.microsoft.com/packaging/2013/05/nuspec.xsd"><metadata><id>{id}</id><version>{version}</version><authors>t</authors><description>t</description></metadata></package>""");
        }
        File.SetLastWriteTimeUtc(file, new DateTime(2026, 1, 1, 0, 0, 0, DateTimeKind.Utc).AddDays(days));
    }

    // --- [UPGRADE]

    [Fact]
    public void UpgradePreviewWritesNothingAndApplyMovesEachRowWithinItsRangeRewritingTheValueAlone() {
        string solution = Feed().workspace.Located("Workspace.slnx");
        string previewed = TempWorkspace.Run("", "upgrade", solution, "--dry-run");
        string previewedCatalog = workspace.Read("Directory.Packages.props");
        string applied = TempWorkspace.Run("", "upgrade", solution);

        Assert.Equal(Catalog, previewedCatalog);
        Assert.Equal(
            Catalog
                .Replace("""Version="1.0.0" />""", """Version="2.0.0" />""", StringComparison.Ordinal)
                .Replace("[1.0.0, 2.0.0)", "[1.10.0, 2.0.0)", StringComparison.Ordinal)
                .Replace("<FakeCVersion>1.0.0</FakeCVersion>", "<FakeCVersion>2.0.0</FakeCVersion>", StringComparison.Ordinal),
            workspace.Read("Directory.Packages.props"));
        Assert.Equal(previewed, applied);
        Assert.Contains("Fake.B: [1.0.0, 2.0.0) -> [1.10.0, 2.0.0)", applied, StringComparison.Ordinal);
        Assert.DoesNotContain("Fake.D", applied, StringComparison.Ordinal);
    }

    [Theory]
    [InlineData("1.1.0-beta.1", 1, "1.1.0-beta.1")]
    [InlineData("1.1.0-beta.1", 0, "1.1.0-beta.1")]
    [InlineData("1.1.0-beta.1", -1, "1.0.0")]
    [InlineData("1.0.0-beta.1", 1, "1.0.0")]
    [InlineData("1.1.0", -1, "1.1.0")]
    [InlineData("1.1.0-nightly.1a2b3c", 1, "1.1.0-nightly.1a2b3c")]
    [InlineData("1.1.0-nightly.1a2b3c4", 1, "1.0.0")]
    [InlineData("1.1.0-nightly.g1a2b3c4", 1, "1.0.0")]
    [InlineData("1.1.0-nightly.1a2b3cz", 1, "1.1.0-nightly.1a2b3cz")]
    public void UpgradeMovesARowToAPrereleaseAboveItPublishedNoEarlierThanItWithNoLabelNamingACommit(string version, int days, string moved) {
        static string Row(string stated) => $"""<Project><PropertyGroup><ManagePackageVersionsCentrally>true</ManagePackageVersionsCentrally></PropertyGroup><ItemGroup><PackageVersion Include="Fake.P" Version="{stated}" /></ItemGroup></Project>""";
        workspace
            .Write("nuget.config", """<configuration><packageSources><clear /><add key="feed" value="feed" /></packageSources></configuration>""")
            .Write("Directory.Packages.props", Row("1.0.0"))
            .Write("Workspace.slnx", """<Solution><Project Path="app/app.csproj" /></Solution>""")
            .Write("feed/.keep", "")
            .Write("app/app.csproj", TempWorkspace.Project("""<ItemGroup><PackageReference Include="Fake.P" /></ItemGroup>"""));
        Pack("Fake.P", "1.0.0", days: 0);
        Pack("Fake.P", version, days);

        TempWorkspace.Run("", "upgrade", workspace.Located("Workspace.slnx"));

        Assert.Equal(Row(moved), workspace.Read("Directory.Packages.props"));
    }
}

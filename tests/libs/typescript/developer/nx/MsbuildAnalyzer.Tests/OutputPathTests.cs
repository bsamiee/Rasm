using Xunit;

namespace MsbuildAnalyzer.Tests;

// --- [FIXTURES] ------------------------------------------------------------------------

public sealed class OutputPathWorkspace : Analyzed {
    public OutputPathWorkspace() : base(
        ("built.slnx", """<Solution><Project Path="apps/Lib/Lib.csproj" /><Project Path="apps/Tool/Tool.csproj" /><Project Path="central/src/Core/Core.csproj" /></Solution>"""),
        ("apps/Lib/Lib.csproj", TempWorkspace.Project()),
        ("apps/Multi/Multi.csproj", """<Project Sdk="Microsoft.NET.Sdk"><PropertyGroup><TargetFrameworks>net10.0;net9.0</TargetFrameworks></PropertyGroup></Project>"""),
        ("apps/Private/Private.csproj", TempWorkspace.Project("<PropertyGroup><IsPublishable>false</IsPublishable></PropertyGroup>")),
        ("apps/Tool/Tool.csproj", TempWorkspace.Project("<PropertyGroup><OutputType>Exe</OutputType><PublishDir>dist/</PublishDir></PropertyGroup>")),
        ("apps/Tool/Program.cs", "return;"),
        ("tests/Platform/Platform.csproj", TempWorkspace.Project("<PropertyGroup><OutputType>Exe</OutputType><IsTestingPlatformApplication>true</IsTestingPlatformApplication></PropertyGroup>")),
        ("tests/VsTest/VsTest.csproj", TempWorkspace.Project("<PropertyGroup><IsTestProject>true</IsTestProject></PropertyGroup>")),
        ("central/Directory.Build.props", """
            <Project>
              <PropertyGroup>
                <BaseOutputPath>$(MSBuildThisFileDirectory)dist/$(MSBuildProjectName)/bin/</BaseOutputPath>
                <BaseIntermediateOutputPath>$(MSBuildThisFileDirectory)dist/$(MSBuildProjectName)/obj/</BaseIntermediateOutputPath>
              </PropertyGroup>
            </Project>
            """),
        ("central/src/Core/Core.csproj", TempWorkspace.Project()),
        ("layout/Directory.Build.props", "<Project><PropertyGroup><UseArtifactsOutput>true</UseArtifactsOutput></PropertyGroup></Project>"),
        ("layout/tests/ApiTests/ApiTests.csproj", TempWorkspace.Project("<PropertyGroup><IsTestProject>true</IsTestProject></PropertyGroup>"))) { }

    public ImmutableArray<string> Restored { get; private set; } = [];
    public ImmutableArray<string> Built { get; private set; } = [];
    public ImmutableArray<string> Packed { get; private set; } = [];
    public ImmutableArray<string> Debugged { get; private set; } = [];

    public override async ValueTask InitializeAsync() {
        CancellationToken cancellation = TestContext.Current.CancellationToken;
        Restored = await Workspace.ChangedAsync(cancellation, "restore", "built.slnx").ConfigureAwait(false);
        Built = await Workspace.ChangedAsync(cancellation, "publish", "built.slnx", "--no-restore", "--configuration", "Release").ConfigureAwait(false);
        Packed = await Workspace.ChangedAsync(cancellation, "pack", "built.slnx", "--no-build", "--configuration", "Release").ConfigureAwait(false);
        Debugged = await Workspace.ChangedAsync(cancellation, "build", "built.slnx", "--no-restore").ConfigureAwait(false);
        await base.InitializeAsync().ConfigureAwait(false);
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class OutputPathTests(OutputPathWorkspace analyzed) : IClassFixture<OutputPathWorkspace> {

    // --- [SDK]

    [Theory]
    [InlineData("apps/Lib/Lib.csproj", "apps/Lib/")]
    [InlineData("apps/Tool/Tool.csproj", "apps/Tool/")]
    [InlineData("central/src/Core/Core.csproj", "central/")]
    public void PublishedAndBuildFoldersMatchTheReleaseFilesWrittenByTheSdk(string project, string area) {
        Node node = analyzed.Node(project);
        Mode release = Assert.Single(node.Declared, static mode => mode.Configuration.Equals("Release", StringComparison.Ordinal));
        string[] outputs = [.. release.Outputs, .. release.Published];
        string[] built = [.. analyzed.Built.Where(file => file.StartsWith(area, StringComparison.Ordinal))];
        string[] packed = [.. analyzed.Packed.Where(file => file.StartsWith(area, StringComparison.Ordinal) && file.EndsWith(".nupkg", StringComparison.Ordinal))];

        Assert.Contains(built, file => file.EndsWith(".dll", StringComparison.Ordinal) && release.Published.Any(folder => file.StartsWith($"{folder}/", StringComparison.Ordinal)));
        Assert.Contains(analyzed.Debugged, file => file.StartsWith(area, StringComparison.Ordinal) && file.EndsWith(".dll", StringComparison.Ordinal));
        Assert.All(built.Where(static file => !file.Contains("/obj/", StringComparison.Ordinal)), file => Assert.Contains(outputs, output => Holds(output, file)));
        Assert.All(outputs, output => Assert.Contains(built, file => Holds(output, file)));
        Assert.All(node.Assemblies, assembly => Assert.Contains(node.Declared.Append(node.Evaluated).SelectMany(static mode => mode.Outputs), output => Holds(output, assembly)));
        Assert.DoesNotContain(analyzed.Debugged, file => outputs.Any(output => Holds(output, file)));
        Assert.Equal(release.Packed, Path.GetDirectoryName(Assert.Single(packed))?.Replace('\\', '/'));
    }

    [Theory]
    [InlineData("apps/Lib/Lib.csproj", "apps/Lib/")]
    [InlineData("central/src/Core/Core.csproj", "central/")]
    public void RestoreOwnsTheAssetsFileAndReportsGeneratedImports(string project, string area) {
        Node node = analyzed.Node(project);
        Assert.Equal(
            analyzed.Restored.Where(file => file.StartsWith(area, StringComparison.Ordinal) && file.Contains(".nuget.g.", StringComparison.Ordinal)).Order(StringComparer.Ordinal),
            node.Restored,
            StringComparer.Ordinal);
        string assets = Assert.Single(analyzed.Restored, file => file.StartsWith(area, StringComparison.Ordinal) && file.EndsWith("/project.assets.json", StringComparison.Ordinal));
        Assert.DoesNotContain(node.Evaluated.Outputs, folder => assets.StartsWith($"{folder}/", StringComparison.Ordinal));
    }

    private static bool Holds(string output, string file) => file.Equals(output, StringComparison.Ordinal) || file.StartsWith($"{output}/", StringComparison.Ordinal);

    // --- [EVALUATION]

    [Fact]
    public void EveryTargetFrameworkAddsItsOwnFolderAndReferenceAssembly()
        => Assert.Equal(
            ["apps/Multi/bin/Debug/net10.0", "apps/Multi/bin/Debug/net9.0", "apps/Multi/obj/Debug/net10.0/ref/Multi.dll", "apps/Multi/obj/Debug/net9.0/ref/Multi.dll"],
            analyzed.Node("apps/Multi/Multi.csproj").Evaluated.Outputs);

    [Fact]
    public void UnpublishableProjectReportsNoPublishFolder()
        => Assert.Empty(Assert.Single(analyzed.Node("apps/Private/Private.csproj").Declared, static mode => mode.Configuration.Equals("Release", StringComparison.Ordinal)).Published);

    [Fact]
    public void TestResultsSitUnderAProjectSpecificTestFolderOutsideTheBuildOutputs() {
        Assert.Equal("tests/Platform/TestResults/Platform.csproj", analyzed.Node("tests/Platform/Platform.csproj").TestResults);
        Assert.Equal("tests/VsTest/TestResults/VsTest.csproj", analyzed.Node("tests/VsTest/VsTest.csproj").TestResults);
        Assert.Equal("layout/artifacts/test/layout/tests/ApiTests/ApiTests.csproj", analyzed.Node("layout/tests/ApiTests/ApiTests.csproj").TestResults);
    }
}

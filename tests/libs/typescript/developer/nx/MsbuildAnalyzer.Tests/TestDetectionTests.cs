using Xunit;

namespace MsbuildAnalyzer.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class TestDetectionWorkspace() : Analyzed(
        ("cases/TestProject/TestProject.csproj", TempWorkspace.Project("<PropertyGroup><IsTestProject>true</IsTestProject></PropertyGroup>")),
        ("cases/PlatformApplication/PlatformApplication.csproj", TempWorkspace.Project("<PropertyGroup><IsTestingPlatformApplication>True</IsTestingPlatformApplication></PropertyGroup>")),
        ("cases/TestSdk/TestSdk.csproj", TempWorkspace.Project(Package("microsoft.net.test.sdk"))),
        ("cases/TestingPackage/TestingPackage.csproj", TempWorkspace.Project(Package("Microsoft.Testing.Platform"))),
        ("cases/TestingPrefix/TestingPrefix.csproj", TempWorkspace.Project(Package("Microsoft.Testing.Extensions.TrxReport"))),
        ("cases/DeclinedWithTestSdk/DeclinedWithTestSdk.csproj", TempWorkspace.Project("<PropertyGroup><IsTestProject>false</IsTestProject></PropertyGroup>", Package("Microsoft.NET.Test.Sdk"))),
        ("cases/NoPlatformWithTestSdk/NoPlatformWithTestSdk.csproj", TempWorkspace.Project("<PropertyGroup><IsTestingPlatformApplication>false</IsTestingPlatformApplication></PropertyGroup>", Package("Microsoft.NET.Test.Sdk"))),
        ("cases/OneFramework/OneFramework.csproj", """<Project Sdk="Microsoft.NET.Sdk"><PropertyGroup><TargetFrameworks>net10.0;net9.0</TargetFrameworks></PropertyGroup><PropertyGroup Condition="'$(TargetFramework)' == 'net9.0'"><IsTestProject>true</IsTestProject></PropertyGroup></Project>"""),
        ("cases/ReleaseTest/ReleaseTest.csproj", TempWorkspace.Project("""<PropertyGroup Condition="'$(Configuration)' == 'Release'"><IsTestProject>true</IsTestProject></PropertyGroup>""")),
        ("cases/RhinoBench/Directory.Build.props", """
            <Project>
              <PropertyGroup>
                <Configurations>Interface;Headless;Debug</Configurations>
                <Configuration Condition="'$(Configuration)' == ''">Headless</Configuration>
                <RhinoMode>Interface</RhinoMode>
                <RhinoMode Condition="'$(Configuration)' == 'Headless'">Headless</RhinoMode>
                <Optimize Condition="'$(Configuration)' == '$(RhinoMode)'">true</Optimize>
                <NxBenchArguments Condition="'$(RhinoMode)' == 'Interface'">--anyCategories Interface</NxBenchArguments>
                <NxBenchSuite Condition="'$(RhinoMode)' == 'Interface'">Interface</NxBenchSuite>
              </PropertyGroup>
            </Project>
            """),
        ("cases/RhinoBench/RhinoBench.csproj", TempWorkspace.Project("<PropertyGroup><OutputType>Exe</OutputType><BenchHost>rhino</BenchHost></PropertyGroup>", Package("BenchmarkDotNet")))
) {
    private static string Package(string id) => $"""<ItemGroup><PackageReference Include="{id}" Version="1.0.0" /></ItemGroup>""";
}

public sealed class TestDetectionTests(TestDetectionWorkspace analyzed) : IClassFixture<TestDetectionWorkspace> {

    // --- [DETECTION]

    [Theory]
    [InlineData("TestProject", true, "net10.0")]
    [InlineData("PlatformApplication", true, "net10.0")]
    [InlineData("TestSdk", true, "net10.0")]
    [InlineData("TestingPackage", true, "net10.0")]
    [InlineData("TestingPrefix", false)]
    [InlineData("DeclinedWithTestSdk", false)]
    [InlineData("NoPlatformWithTestSdk", true, "net10.0")]
    [InlineData("OneFramework", true, "net9.0")]
    public void TestRegistrationPreservesOnlyTheFrameworksSelectedByPropertiesOrPackages(string project, bool test, params string[] frameworks) {
        Node node = analyzed.Node($"cases/{project}/{project}.csproj");

        Assert.Equal(test, node.Test);
        Assert.Equal(frameworks, node.Evaluated.TestFrameworks, StringComparer.Ordinal);
    }

    [Fact]
    public void ReleaseOnlyTestsRegisterTheProjectAndKeepDebugWithoutAnyTestFramework() {
        Node node = analyzed.Node("cases/ReleaseTest/ReleaseTest.csproj");

        Assert.True(node.Test);
        Assert.Empty(node.Evaluated.TestFrameworks);
        Assert.Equal(["net10.0"], Assert.Single(node.Declared, static mode => mode.Configuration.Equals("Release", StringComparison.Ordinal)).TestFrameworks, StringComparer.Ordinal);
    }

    [Fact]
    public void ProjectReportsBenchHostAndEachOptimizedConfigurationOfItsBenchmarkAssembliesWithItsArgumentsAndSuite() {
        Node node = analyzed.Node("cases/RhinoBench/RhinoBench.csproj");
        Assert.Equal("rhino", node.BenchHost);
        Assert.Equal("Headless", node.Evaluated.Configuration);
        Assert.Equal(
            [("Headless", "", ""), ("Interface", "--anyCategories Interface", "Interface")],
            node.Benchmarks.Select(static benchmark => (benchmark.Configuration, string.Join(' ', benchmark.Arguments), benchmark.Suite)).OrderBy(static benchmark => benchmark.Configuration, StringComparer.Ordinal));
    }
}

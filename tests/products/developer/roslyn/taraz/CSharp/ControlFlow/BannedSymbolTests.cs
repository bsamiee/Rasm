using Taraz.CSharp.ControlFlow;
using Xunit;

namespace Taraz.Tests.CSharp.ControlFlow;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class BannedSymbolTests : CSharpRuleTest<BannedSymbolRule> {
    [Theory]
    [InlineData("Body", "TimeProvider.System")]
    [InlineData("Entry", "TimeProvider.System")]
    [InlineData("Grasshopper", "TimeProvider.System")]
    [InlineData("99", "{|TNET0214:TimeProvider.System|}")]
    [InlineData("Unknown", "{|TNET0214:TimeProvider.System|}")]
    public Task LibraryPolicyDependsOnTheDeclaredHostRole(string role, string clock)
        => VerifyAsync(new() {
            GlobalConfig = $"is_global = true\nbuild_property.RhinoPlugInRole = {role}",
            TestCode = $$"""
                using System;
                [assembly: System.Reflection.AssemblyMetadata("Body", "test")]
                namespace RhinoEntry;
                internal static class Entry { internal static TimeProvider Clock => {{clock}}; }
                """,
        });
}

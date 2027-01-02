using Taraz.Rhino.Interop;
using Xunit;

namespace Taraz.Tests.Rhino.Interop;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class BannedSymbolTests : RhinoRuleTest<BannedSymbolRule> {
    [Fact]
    public Task ObjMeshingReadsTheSuppressionFlag()
        => VerifySourceAsync("""
            using Rhino.FileIO;

            internal static class Export {
                internal static void Unattended(FileObjWriteOptions options) => options.WriteOptions.SuppressAllInput = true;
            }
            """);

    [Fact]
    public Task OnlyTheGuidRequirementOverloadRejectsAnExistingInput()
        => VerifySourceAsync("""
            using Grasshopper2.Components;
            using System;

            internal static class Ports {
                internal static void Read(ComponentParameters ports, Guid id) {
                    _ = {|TRH0407:ports.Requirement(id)|};
                    _ = ports.Input(id)?.Requirement;
                    _ = ports.Requirement(0);
                }
            }
            """);
}

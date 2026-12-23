using Microsoft.CodeAnalysis.Testing;
using Taraz.Rhino;
using Taraz.Rhino.Results;
using Xunit;

namespace Taraz.Tests.Rhino.Hosting;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class LoadedPlugInIdTests : CodeFixVerifier<CallResultRule, RhinoCodeFix, CSharpCodeFixTest<CallResultRule, RhinoCodeFix>, DefaultVerifier> {
    [Fact]
    public Task ASecondLoadNeedsItsOwnNonemptyIdentity()
        => VerifyAnalyzerAsync("""
        using System;
        using Rhino.PlugIns;

        internal static class Registry {
            internal static Guid Reload(string path) {
                if (PlugIn.LoadPlugIn(path, out Guid first) != LoadPlugInResult.Success || first == Guid.Empty)
                    throw new InvalidOperationException(path);

                LoadPlugInResult status = PlugIn.LoadPlugIn(path, out Guid second);
                if (status != LoadPlugInResult.SuccessAlreadyLoaded) return first;
                Guid selected = second;
                return {|#0:selected|};
            }

            internal static Guid Checked(string path) {
                LoadPlugInResult status = PlugIn.LoadPlugIn(path, out Guid id);
                Guid copy = id;
                return status is LoadPlugInResult.Success or LoadPlugInResult.SuccessAlreadyLoaded && !Guid.Empty.Equals(copy)
                    ? id
                    : PlugIn.IdFromPath(path);
            }
        }
        """,
        Diagnostic("TRH0107").WithLocation(0).WithArguments("selected"));

    [Fact]
    public Task OnlyAGuardOnTheReturnedIdMakesTheSuccessArmSafe()
        => VerifyAnalyzerAsync("""
        using System;
        using LanguageExt;
        using Rhino.PlugIns;

        internal static class Registry {
            internal static Fin<Guid> Loaded(string path, bool enabled) => PlugIn.LoadPlugIn(path, out Guid id) switch {
                LoadPlugInResult.Success when id != Guid.Empty => id,
                LoadPlugInResult.SuccessAlreadyLoaded when enabled => {|#0:id|},
                LoadPlugInResult.Success => PlugIn.IdFromPath(path),
                _ => throw new InvalidOperationException(path),
            };
        }
        """,
        Diagnostic("TRH0107").WithLocation(0).WithArguments("id"));
}

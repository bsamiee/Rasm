using Taraz.Rhino.Results;
using Xunit;

namespace Taraz.Tests.Rhino.Hosting;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class LoadedPlugInIdTests : RhinoRuleTest<CallResultRule> {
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

    [Fact]
    public Task ALoadStatusDoesNotProveRegistrationIdentity()
        => VerifySourceAsync("""
            using Rhino.PlugIns;
            using System;

            internal static class Registry {
                internal static bool Matches(string path) {
                    var status = PlugIn.LoadPlugIn(path, out var id);
                    var copy = id;
                    return status is LoadPlugInResult.Success or LoadPlugInResult.SuccessAlreadyLoaded
                        && PlugIn.IdFromPath(path) == {|TRH0107:copy|};
                }

                internal static PlugIn? Lookup(string path) {
                    if (PlugIn.LoadPlugIn(path, out var id) != LoadPlugInResult.Success) return null;
                    return PlugIn.Find({|TRH0107:id|});
                }

                private static readonly Guid Expected = new(-1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11);
                internal static bool Registered(string path) {
                    if (PlugIn.LoadPlugIn(path, out var id) != LoadPlugInResult.Success) return false;
                    return Expected.Equals({|TRH0107:id|});
                }

                internal static PlugIn? Fallback(string path) {
                    if (PlugIn.LoadPlugIn(path, out var id) != LoadPlugInResult.Success) return null;
                    return PlugIn.Find(id) ?? PlugIn.Find(PlugIn.IdFromPath(path));
                }

                internal static bool Recovered(string path, Guid expected) {
                    if (PlugIn.LoadPlugIn(path, out var id) != LoadPlugInResult.Success) return false;
                    var actual = id == Guid.Empty ? PlugIn.IdFromPath(path) : id;
                    return actual != Guid.Empty && actual == expected;
                }
            }
            """);
}

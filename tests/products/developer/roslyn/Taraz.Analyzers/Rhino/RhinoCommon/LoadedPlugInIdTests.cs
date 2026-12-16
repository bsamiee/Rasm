extern alias rhino;

using rhino::Taraz.Analyzers.Rhino;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Rhino.RhinoCommon;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class LoadedPlugInIdTests : CSharpAnalyzerVerifier<LoadedPlugInIdRule> {
    [Fact]
    public Task RejectsReturningAnUncheckedIdFromAPathLoadSuccess() => VerifyAnalyzerAsync(
        """
        using System;
        using LanguageExt;
        using Rhino.PlugIns;

        internal static class Registry {
            internal static Fin<Guid> Loaded(string path) => PlugIn.LoadPlugIn(path, out Guid id) switch {
                LoadPlugInResult.Success or LoadPlugInResult.SuccessAlreadyLoaded => {|#0:id|},
                _ => throw new InvalidOperationException(path),
            };

            internal static Guid Registered(string path)
                => PlugIn.LoadPlugIn(path, out Guid loaded) is LoadPlugInResult.Success ? {|#1:loaded|} : throw new InvalidOperationException(path);

            internal static Guid Installed(string path) {
                if (PlugIn.LoadPlugIn(path, out Guid installed) is LoadPlugInResult.SuccessAlreadyLoaded) {
                    return {|#2:installed|};
                }
                throw new InvalidOperationException(path);
            }

            internal static Guid LoadsFromStatus(string path) {
                LoadPlugInResult status = PlugIn.LoadPlugIn(path, out Guid id);
                if (status != LoadPlugInResult.Success) throw new InvalidOperationException(path);
                return {|#3:id|};
            }

            internal static Guid OnlyEnabled(string path, bool enabled) => PlugIn.LoadPlugIn(path, out Guid id) switch {
                LoadPlugInResult.SuccessAlreadyLoaded when enabled => {|#4:id|},
                _ => throw new InvalidOperationException(path),
            };
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("id"),
        Diagnostic().WithLocation(1).WithArguments("loaded"),
        Diagnostic().WithLocation(2).WithArguments("installed"),
        Diagnostic().WithLocation(3).WithArguments("id"),
        Diagnostic().WithLocation(4).WithArguments("id"));

    [Fact]
    public Task AcceptsResolvedIdsAndAnOutIdUsedAsOptionalEvidence() => VerifyAnalyzerAsync(
        """
        using System;
        using Rhino.PlugIns;

        internal static class Registry {
            internal static Guid Loaded(string path) => PlugIn.LoadPlugIn(path, out Guid id) switch {
                LoadPlugInResult.Success or LoadPlugInResult.SuccessAlreadyLoaded => Required(id == Guid.Empty ? PlugIn.IdFromPath(path) : id, path),
                _ => throw new InvalidOperationException(path),
            };

            internal static Guid Required(string path) => PlugIn.LoadPlugIn(path, out Guid id) switch {
                LoadPlugInResult.Success when id != Guid.Empty => id,
                _ => throw new InvalidOperationException(path),
            };

            internal static Guid Queried(string path)
                => PlugIn.LoadPlugIn(path, out _) is LoadPlugInResult.Success ? Required(PlugIn.IdFromPath(path), path) : throw new InvalidOperationException(path);

            internal static Guid? Optional(string path)
                => PlugIn.LoadPlugIn(path, out Guid id) is LoadPlugInResult.Success && id != Guid.Empty ? id : null;

            internal static bool LoadKnown(Guid id) => PlugIn.LoadPlugIn(id);

            private static Guid Required(Guid id, string path)
                => id != Guid.Empty ? id : throw new InvalidOperationException(path);
        }
        """);
}

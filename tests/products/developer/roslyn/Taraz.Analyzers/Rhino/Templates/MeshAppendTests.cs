extern alias rhino;

using rhino::Taraz.Analyzers.Rhino;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Rhino.Templates;

public sealed class MeshAppendTests : CSharpAnalyzerVerifier<MeshAppendRule> {
    [Fact]
    public Task ASequenceWithAMissingMeshCannotReplaceSingleAppends()
        => VerifyAnalyzerAsync("""
        using System.Collections.Generic;
        using System.Linq;
        using Rhino.Geometry;

        internal static class Joins {
            internal static void Join(Mesh joined, Mesh first, Mesh last, IEnumerable<Mesh?> parts) {
                joined.Append({|TRZ2030:new List<Mesh> { first, null!, last }|});
                joined.Append({|TRZ2030:[first, default!, last]|});
                joined.Append(new Mesh[] { first, last });
                joined.Append(parts.OfType<Mesh>());
                foreach (Mesh? part in parts) joined.Append(part);
            }
        }
        """);

    [Fact]
    public Task TheOverloadDeterminesWhetherNullIsAnEmptyInput()
        => VerifyAnalyzerAsync("""
        using Rhino.Geometry;

        internal static class Joins {
            internal static void Join(Mesh joined) {
                joined.Append(default(Mesh));
                joined.Append({|TRZ2030:default(Mesh[])|});
            }
        }
        """);
}

using Taraz.Analyzers.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code.State;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class StoredCollectionViewTests : CSharpAnalyzerVerifier<StoredCollectionViewRule> {
    [Fact]
    public Task ReportsAFieldHoldingACopyOfAnotherMember()
        => VerifyAnalyzerAsync(
            """
            using System.Collections.Generic;

            internal sealed class Path {
                private readonly List<int> _points = [];
                private readonly int[] _snapshot;

                internal Path() => {|TRZ3118:_snapshot = _points.ToArray()|};

                internal int Count => _snapshot.Length + _points.Count;
            }

            internal sealed class Line(List<int> points) {
                private readonly int[] _snapshot {|TRZ3118:= points.ToArray()|};

                internal int Count => _snapshot.Length + points.Count;
            }
            """);

    [Fact]
    public Task KeepsACopyOfAConstructorParameterNothingHolds()
        => VerifyAnalyzerAsync(
            """
            using System.Collections.Generic;
            using System.Linq;

            internal sealed class Path(IEnumerable<int> points) {
                private readonly int[] _points = points.ToArray();

                internal int Count => _points.Length;
            }
            """);
}

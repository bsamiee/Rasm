using Taraz.CSharp;
using Taraz.CSharp.State;
using Xunit;

namespace Taraz.Tests.CSharp.StoredDerivation;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class StoredCollectionViewTests : CSharpRuleTest<StoredCollectionViewRule> {
    [Fact]
    public Task ReportsAFieldHoldingACopyOfAnotherMember()
        => VerifyAnalyzerAsync(
            """
            using System.Collections.Generic;

            internal sealed class Path {
                private readonly List<int> _points = [];
                private readonly int[] _snapshot;

                internal Path() => {|TNET0408:_snapshot = _points.ToArray()|};
                internal void Append(int point) => _points.Add(point);

                internal int Count => _snapshot.Length + _points.Count;
            }

            internal sealed record Route(List<int> Points) {
                internal int[] Snapshot { get; } {|TNET0408:= [.. Points]|};
                internal int[] Current => [.. Points];
            }

            internal sealed class Line(List<int> points) {
                private readonly int[] _snapshot {|TNET0408:= points.ToArray()|};

                internal int Count => _snapshot.Length + points.Count;
            }
            """);

    [Fact]
    public Task AViewRetainsTheArrayThatAnotherPartOfTheTypeStillUses()
        => new CSharpCodeFixTest<StoredCollectionViewRule, CSharpCodeFix> {
            TestState = { Sources = {
                ("/Storage.cs", """
            using System;

            internal sealed partial class Block(byte[] source, byte[] input) {
                internal ReadOnlyMemory<byte> Window { get; } {|TNET0408:= new ReadOnlyMemory<byte>(length: 1, start: 0, array: source)|};
                internal ReadOnlyMemory<byte> Independent { get; } = new ReadOnlyMemory<byte>(length: 1, start: 0, array: input);
            }
            """),
                ("/Writes.cs", """
            internal sealed partial class Block {
                internal void Replace(byte[] next) => source = next;
            }
            """),
            }, },
        }.RunAsync(TestContext.Current.CancellationToken);
}

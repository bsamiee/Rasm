extern alias rhino;

using rhino::Taraz.Analyzers.Rhino;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Rhino.Grasshopper;

public sealed class UnstoredObjectTests : CSharpAnalyzerVerifier<UnstoredObjectRule> {
    public static TheoryData<string, string> BrokenRoundTrips => new() {
        { "", "base.Store(writer);" },
        { "internal Offset(IReader reader) : base(Nomen.Empty) { }", "base.Store(writer);" },
        { "internal Offset(IReader reader) : base(reader) { }", "base.Store(Other);" },
        { "internal Offset(IReader reader) : base(reader) { }", "if (Save) base.Store(writer);" },
    };

    [Theory]
    [MemberData(nameof(BrokenRoundTrips))]
    public Task EveryCopyMustReadAndWriteTheBaseStateOnEveryPath(string constructor, string store)
        => VerifyAnalyzerAsync($$"""
        using Grasshopper2.Components;
        using Grasshopper2.UI;
        using GrasshopperIO;

        internal abstract class Position : Component {
            protected Position(Nomen name) : base(name) { }
            protected Position(IReader reader) : base(reader) { }
            protected override void AddInputs(InputAdder inputs) { }
            protected override void AddOutputs(OutputAdder outputs) { }
            protected override void Process(IDataAccess access) { }
        }

        internal sealed class {|#0:Offset|} : Position {
            internal Offset() : base(Nomen.Empty) { }
            {{constructor}}
            internal bool Save { get; set; }
            internal IWriter Other { get; set; } = null!;
            public override void Store(IWriter writer) { {{store}} }
        }

        internal sealed class Translation : Position {
            internal Translation() : base(Nomen.Empty) { }
            internal Translation(IReader reader) : this(reader, 0) { }
            private Translation(IReader reader, int index) : base(reader) { }
            public override void Store(IWriter writer) {
                IWriter destination = writer;
                base.Store(destination);
            }
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("Offset"));
}

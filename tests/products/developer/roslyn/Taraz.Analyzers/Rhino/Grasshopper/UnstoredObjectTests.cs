extern alias rhino;

using rhino::Taraz.Analyzers.Rhino;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Rhino.Grasshopper;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class UnstoredObjectTests : CSharpAnalyzerVerifier<UnstoredObjectRule> {
    private const string Fixture = """
        using Grasshopper2.Components;
        using Grasshopper2.UI;
        using GrasshopperIO;

        """;

    [Fact]
    public Task ReportsAMissingReaderASkippedBaseReadAndASkippedBaseStore()
        => VerifyAnalyzerAsync(Fixture + """
        internal sealed class {|#0:Unread|} : Component {
            internal Unread() : base(Nomen.Empty) { }

            protected override void AddInputs(InputAdder inputs) { }

            protected override void AddOutputs(OutputAdder outputs) { }

            protected override void Process(IDataAccess access) { }
        }

        internal sealed class {|#1:Skipped|} : Component {
            internal Skipped() : base(Nomen.Empty) { }

            internal Skipped(IReader reader) : base(Nomen.Empty) { }

            protected override void AddInputs(InputAdder inputs) { }

            protected override void AddOutputs(OutputAdder outputs) { }

            protected override void Process(IDataAccess access) { }
        }

        internal sealed class {|#2:Unstored|} : Component {
            internal Unstored() : base(Nomen.Empty) { }

            internal Unstored(IReader reader) : base(reader) { }

            public override void Store(IWriter writer) { }

            protected override void AddInputs(InputAdder inputs) { }

            protected override void AddOutputs(OutputAdder outputs) { }

            protected override void Process(IDataAccess access) { }
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("Unread"),
        Diagnostic().WithLocation(1).WithArguments("Skipped"),
        Diagnostic().WithLocation(2).WithArguments("Unstored"));

    [Fact]
    public Task KeepsAReaderChainingTheBaseAndAStoreCallingTheBase()
        => VerifyAnalyzerAsync(Fixture + """
        internal sealed class Stored : Component {
            internal Stored() : base(Nomen.Empty) { }

            internal Stored(IReader reader) : base(reader) { }

            public override void Store(IWriter writer) => base.Store(writer);

            protected override void AddInputs(InputAdder inputs) { }

            protected override void AddOutputs(OutputAdder outputs) { }

            protected override void Process(IDataAccess access) { }
        }

        internal abstract class Partial : Component {
            protected Partial() : base(Nomen.Empty) { }
        }
        """);
}

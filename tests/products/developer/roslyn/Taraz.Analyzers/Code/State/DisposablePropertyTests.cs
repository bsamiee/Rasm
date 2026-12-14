using Taraz.Analyzers.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code.State;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class DisposablePropertyTests : CSharpAnalyzerVerifier<DisposablePropertyRule> {
    [Fact]
    public Task RequiresANewInstancePerRead() => VerifyAnalyzerAsync(
        """
        using System.IO;
        using System.Threading.Tasks;

        internal interface ISource {
            MemoryStream Opened { get; }
        }

        internal sealed class Documents(byte[]? content) : ISource {
            internal MemoryStream Fresh => {|TRZ3044:new MemoryStream()|};
            internal MemoryStream Content => content is null ? {|TRZ3044:new MemoryStream()|} : Held;
            internal MemoryStream Held { get; } = new MemoryStream();
            internal MemoryStream Kept => field ??= new MemoryStream();
            internal Task Idle => new(static () => { });
            internal string Text => new('x', 3);
            internal MemoryStream Open() => new(content ?? []);

            public MemoryStream Opened => new();
        }
        """);
}

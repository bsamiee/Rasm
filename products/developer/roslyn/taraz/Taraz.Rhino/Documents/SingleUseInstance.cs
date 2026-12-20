using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Rhino.Documents;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class SingleUseInstanceRule() : CompilationStartAnalyzer(Descriptors.SingleUseInstance) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        ImmutableArray<ISymbol> regions = host.Members(
            "O:Grasshopper2.Types.Shapes.Region.#ctor", "O:Grasshopper2.Types.Shapes.Region.op_Implicit", "O:Grasshopper2.Types.Shapes.Region.CreateFromBrep",
            "O:Grasshopper2.Types.Shapes.Region.CreateFromBreps", "O:Grasshopper2.Types.Shapes.Region.CreateFromCurves");
        ImmutableArray<ISymbol> frameReaders = host.Members(
            "M:Rhino.Display.PostProcessFrameBufferEventArgs.TryCopyFrameBuffer(System.Byte[],System.Int32)",
            "M:Rhino.Display.PostProcessFrameBufferEventArgs.TryCopyFrameBuffer(System.Byte[],System.Int32,System.Boolean)");
        ImmutableArray<ISymbol> frameWriters = host.Members("M:Rhino.Display.VideoWriter.AddFrame(System.Byte[],System.Int32)");
        ImmutableArray<ISymbol> allocators = host.Members($"O:{typeof(GC).FullName}.AllocateArray", $"O:{typeof(GC).FullName}.AllocateUninitializedArray");

        return [
            new AnalyzerAction.MemberReference(host.Members("O:Grasshopper2.Types.Shapes.Region.ContainsFast"), (operation, analysis)
                => operation is IInvocationOperation { Instance: { } instance } test
                    && host.Flow(test, analysis.GetControlFlowGraph(), analysis.CancellationToken).ReachingDefinitions(instance) is [var creation]
                    && IsOneOf(TargetSymbol(creation), regions) && Usages(creation) is var reads
                    && reads.Select(InstanceCall).OfType<IInvocationOperation>().ToImmutableArray() is [var only] && only == test
                    && reads.All(read => InstanceCall(read) == test ? !IsRepeated(read, creation)
                        : ExplicitParent(read) is IIsPatternOperation or IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals })
                    ? [Diagnostic.Create(Descriptors.SingleUseInstance, NameLocation(test), DisplayName(test.TargetMethod),
                        "a lookup table for one point", "call `Region.Contains`, or hold the region across points")]
                    : []),
            new AnalyzerAction.MemberReference(frameWriters, (operation, analysis)
                => operation is IInvocationOperation write && Argument(write, 0) is { } buffer
                    && host.Flow(write, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                    && flow.ReachingDefinitions(buffer) is [var creation]
                    && (creation is IArrayCreationOperation || IsOneOf(TargetSymbol(creation), allocators)) && Usages(creation) is var reads
                    && FirstAncestor<ILoopOperation>(creation, loop => loop.Syntax.Span.Contains(write.Syntax.Span)) is not null
                    && flow.Reaches(write, creation, static _ => false)
                    && reads.Where(read => IsOneOf(ArgumentTarget(read), frameWriters)).ToImmutableArray() is [var output]
                    && ExplicitParent(output) is IArgumentOperation { Parent: var call } && call == write
                    && reads.Any(read => IsOneOf(ArgumentTarget(read), frameReaders))
                    && reads.All(read => !IsRepeated(read, creation) && (read == output || AccessedProperty(read) is not null || IsOneOf(ArgumentTarget(read), frameReaders)))
                    ? [Diagnostic.Create(Descriptors.SingleUseInstance, creation.Syntax.GetLocation(), creation.Syntax, "a pixel buffer for one frame", "hold one array across frames")]
                    : []),
        ];
    }

    private static IMethodSymbol? ArgumentTarget(IOperation read)
        => ExplicitParent(read) is IArgumentOperation { Parameter.Ordinal: 0, Parent: IInvocationOperation call } ? call.TargetMethod : null;

    private static IInvocationOperation? InstanceCall(IOperation read)
        => read.Parent switch {
            IInvocationOperation call when call.Instance == read => call,
            IConditionalAccessOperation { WhenNotNull: IInvocationOperation { Instance: IConditionalAccessInstanceOperation } call } access when access.Operation == read => call,
            _ => null,
        };

    private static bool IsRepeated(IOperation read, IOperation creation)
        => read != creation && Iterate(read.Parent, static child => child.Parent)
            .TakeWhile(ancestor => !(ancestor is IBlockOperation && ancestor.Syntax.Span.Contains(creation.Syntax.Span)))
            .Any(static ancestor => ancestor is ILoopOperation or IAnonymousFunctionOperation or ILocalFunctionOperation);
}

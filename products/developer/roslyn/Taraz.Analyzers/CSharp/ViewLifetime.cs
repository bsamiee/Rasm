using System.Buffers;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers.CSharp;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Views {
    internal static IOperation? Source(IOperation operation, ImmutableArray<ISymbol> views)
        => operation switch {
            IInvocationOperation { Instance: { } instance, TargetMethod: var method } when Among(method, views) => instance,
            IImplicitIndexerReferenceOperation { IndexerSymbol: var slice, Instance: var instance } when Among(slice, views) => instance,
            IPropertyReferenceOperation { Instance: { } instance, Property: var property } when Among(property, views) => instance,
            IConversionOperation { OperatorMethod: { } method, Operand: var operand } when Among(method, views) => operand,
            _ => null,
        };
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class BorrowedMemoryEscapeRule() : CompilationStartAnalyzer(Descriptors.BorrowedMemoryEscape) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        string sequence = typeof(ReadOnlySequence<>).FullName;
        ImmutableArray<string> views = [typeof(Memory<>).FullName, typeof(ReadOnlyMemory<>).FullName, typeof(Span<>).FullName, typeof(ReadOnlySpan<>).FullName];
        ImmutableArray<ISymbol> returned = host.Members([.. views.Append(sequence).Select(static view => $"T:{view}")]);
        ImmutableArray<ISymbol> lent = host.Members(
            $"P:{typeof(IMemoryOwner<>).FullName}.{nameof(IMemoryOwner<>.Memory)}", "O:Microsoft.IO.RecyclableMemoryStream.GetReadOnlySequence",
            "P:CommunityToolkit.HighPerformance.Buffers.MemoryOwner`1.Memory", "P:CommunityToolkit.HighPerformance.Buffers.MemoryOwner`1.Span",
            "P:CommunityToolkit.HighPerformance.Buffers.SpanOwner`1.Span");
        ImmutableArray<ISymbol> narrowed = host.Members([
            .. views.Append(sequence).Select(static view => $"O:{view}.{nameof(Memory<>.Slice)}"),
            .. views.Select(static view => $"O:{view}.{WellKnownMemberNames.ImplicitConversionName}"),
            $"P:{typeof(Memory<>).FullName}.{nameof(Memory<>.Span)}", $"P:{typeof(ReadOnlyMemory<>).FullName}.{nameof(ReadOnlyMemory<>.Span)}",
            $"P:{sequence}.{nameof(ReadOnlySequence<>.First)}", $"P:{sequence}.FirstSpan",
        ]);
        IOperation? Owner(IOperation origin)
            => origin switch {
                IPropertyReferenceOperation { Instance: { } instance, Property: var property } when Fulfilled(property).Any(member => Among(member, lent)) => instance,
                IInvocationOperation { Instance: { } instance, TargetMethod: var method } when Fulfilled(method).Any(member => Among(member, lent)) => instance,
                _ => null,
            };
        return returned.IsEmpty ? [] : [new AnalyzerAction.Operation([OperationKind.Return], (found, analysis) => {
            if (found is IReturnOperation { ReturnedValue: { } value } && Among(value.Type, returned) && Resources(found).ToImmutableArray() is { IsEmpty: false } resources
                && host.Flow(found, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                && flow.ReachingDefinitions(value, held => Views.Source(held, narrowed)) is { IsEmpty: false } origins
                && resources.SelectMany(resource => flow.ReachingDefinitions(resource)).ToImmutableArray() is { IsEmpty: false } released
                && origins.All(origin => Owner(origin) is { } owner && flow.ReachingDefinitions(owner) is { IsEmpty: false } sources
                    && sources.All(source => released.Any(resource => Alike(source, resource)))))
                analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.BorrowedMemoryEscape, value.Syntax.GetLocation(), value.Syntax));
        })];
    }

    private static IEnumerable<IOperation> Resources(IOperation returned)
        => Chain(returned.Parent, static held => held.Parent).TakeWhile(static held => held is not (IAnonymousFunctionOperation or ILocalFunctionOperation))
            .SelectMany(held => Scoped(held, returned.Syntax.SpanStart))
            .SelectMany(static resource => resource is IVariableDeclarationGroupOperation { Declarations: var declarations }
                ? declarations.SelectMany(static declaration => declaration.Declarators).Select(static declarator => declarator.Initializer?.Value).OfType<IOperation>()
                : [resource]);

    private static IEnumerable<IOperation> Scoped(IOperation held, int before)
        => held switch {
            IUsingOperation { Resources: var resources } => [resources],
            IBlockOperation { Operations: var steps } => steps.TakeWhile(step => step.Syntax.SpanStart < before).OfType<IUsingDeclarationOperation>()
                .Select(static IOperation (declaration) => declaration.DeclarationGroup),
            _ => [],
        };

    private static bool Alike(IOperation origin, IOperation resource)
        => (origin.Syntax == resource.Syntax && origin.Kind == resource.Kind)
        || (origin is IParameterReferenceOperation { Parameter: var parameter } && Same(Variable(resource), parameter));
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class AdvancedBufferViewRule() : CompilationStartAnalyzer(Descriptors.AdvancedBufferView) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        string writer = typeof(IBufferWriter<>).FullName;
        string span = typeof(Span<>).FullName;
        string memory = typeof(Memory<>).FullName;
        ImmutableArray<string> readable = [span, typeof(ReadOnlySpan<>).FullName, memory, typeof(ReadOnlyMemory<>).FullName];
        ImmutableArray<ISymbol> advances = host.Members($"O:{writer}.{nameof(IBufferWriter<>.Advance)}");
        ImmutableArray<ISymbol> acquisitions = host.Members($"O:{writer}.{nameof(IBufferWriter<>.GetSpan)}", $"O:{writer}.{nameof(IBufferWriter<>.GetMemory)}");
        ImmutableArray<ISymbol> writable = host.Members($"T:{span}", $"T:{memory}");
        ImmutableArray<ISymbol> narrowed = host.Members(
            $"O:{span}.{nameof(Span<>.Slice)}", $"O:{memory}.{nameof(Memory<>.Slice)}", $"P:{memory}.{nameof(Memory<>.Span)}", $"P:{span}.Item(System.Int32)");
        bool Commits(IInvocationOperation call, IOperation receiver, IOperation scope, DataFlow flow)
            => call.Instance is { } committed && Fulfilled(call.TargetMethod).Any(member => Among(member, advances))
            && (Shared(receiver, committed, scope)
                || (receiver.Type?.IsReferenceType is true && committed.Type?.IsReferenceType is true
                    && flow.ReachingDefinitions(receiver) is [var acquired] && flow.ReachingDefinitions(committed) is [var advanced] && Shared(acquired, advanced, scope)));
        bool Advanced(IOperation view, IOperation use, DataFlow flow)
            => flow.ReachingDefinitions(view, held => Views.Source(held, narrowed)) is [IInvocationOperation { Instance: { } receiver } acquired, ..] origins
            && origins.All(origin => origin.Syntax == acquired.Syntax) && Fulfilled(acquired.TargetMethod).Any(member => Among(member, acquisitions))
            && Root(use) is var scope
            && flow.Before(use, held => held is IInvocationOperation call && (call.Syntax == acquired.Syntax || Commits(call, receiver, scope, flow)))
                .Nearest.Any(held => held.Syntax != acquired.Syntax && flow.Reaches(held, use, step => step.Syntax == acquired.Syntax));
        void Check(IOperation? view, IOperation use, OperationAnalysisContext analysis) {
            if (view is not null && Advanced(view, use, host.Flow(use, analysis.GetControlFlowGraph(), analysis.CancellationToken)))
                analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.AdvancedBufferView, view.Syntax.GetLocation(), view.Syntax));
        }

        return advances.IsEmpty ? [] : [
            new AnalyzerAction.MemberReference(host.Members($"O:{span}.{nameof(Span<>.Clear)}", $"O:{span}.{nameof(Span<>.Fill)}"), (found, analysis)
                => Check(found is IInvocationOperation { Instance: { } target } ? target : null, found, analysis)),
            new AnalyzerAction.MemberReference(host.Members([.. readable.SelectMany(static view
                => new[] { $"O:{view}.{nameof(Span<>.CopyTo)}", $"O:{view}.{nameof(Span<>.TryCopyTo)}" })]), (found, analysis)
                => Check(found is IInvocationOperation { Arguments: [{ Value: var destination }] } ? destination : null, found, analysis)),
            new AnalyzerAction.Operation(
                [OperationKind.SimpleAssignment, OperationKind.CompoundAssignment,
                    OperationKind.CoalesceAssignment, OperationKind.Increment, OperationKind.Decrement, OperationKind.Return],
                (found, analysis) => Check(View(found, analysis.ContainingSymbol, writable), found, analysis)),
        ];
    }

    private static IOperation? View(IOperation found, ISymbol owner, ImmutableArray<ISymbol> writable)
        => found switch {
            IReturnOperation { ReturnedValue: { } result } when owner is IMethodSymbol { ReturnsByRef: true } && Indexed(result, writable) is { } view => view,
            IReturnOperation { ReturnedValue: { } result } when Among(result.Type, writable) => result,
            ISimpleAssignmentOperation { IsRef: true } => null,
            IAssignmentOperation { Target: var target } => Indexed(target, writable),
            IIncrementOrDecrementOperation { Target: var target } => Indexed(target, writable),
            _ => null,
        };

    private static IOperation? Indexed(IOperation target, ImmutableArray<ISymbol> writable)
        => target switch {
            IPropertyReferenceOperation { Property.IsIndexer: true, Instance: { } instance } when Among(instance.Type, writable) => instance,
            IImplicitIndexerReferenceOperation { Instance: { } instance } when Among(instance.Type, writable) => instance,
            ILocalReferenceOperation { Local.RefKind: RefKind.Ref } local => local,
            _ => null,
        };

    private static bool Shared(IOperation? left, IOperation? right, IOperation body)
        => (left, right) switch {
            (IConversionOperation { Conversion: { IsIdentity: true } or { IsReference: true }, Operand: var operand }, _) => Shared(operand, right, body),
            (_, IConversionOperation { Conversion: { IsIdentity: true } or { IsReference: true }, Operand: var operand }) => Shared(left, operand, body),
            (IFieldReferenceOperation { Field: { IsReadOnly: true, RefKind: RefKind.None, Type.IsReferenceType: true } field, Instance: var first },
                IFieldReferenceOperation { Field: var other, Instance: var second }) when Same(field, other)
                && !body.DescendantsAndSelf().OfType<IFieldReferenceOperation>().Any(reference => Same(reference.Field, field) && Written(reference))
                => Shared(first, second, body),
            (IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance },
                IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance }) => true,
            (null, null) => true,
            ( { } first, { } second) when Variable(first) is (ILocalSymbol { RefKind: RefKind.None } or IParameterSymbol { RefKind: RefKind.None }) and var variable
                && Same(variable, Variable(second))
                => !References(body, variable).Any(static held => Written(held)
                    || held.Parent is IAddressOfOperation or ISimpleAssignmentOperation { IsRef: true }
                        or IVariableInitializerOperation { Parent: IVariableDeclaratorOperation { Symbol.IsRef: true } }),
            _ => false,
        };
}

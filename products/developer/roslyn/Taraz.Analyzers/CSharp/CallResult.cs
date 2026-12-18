using System.Collections.Concurrent;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.Analyzers.Thinktecture;

namespace Taraz.Analyzers.CSharp;

// --- [OPERATIONS] ----------------------------------------------------------------------

file static class Drops {
    internal static bool Unused(IInvocationOperation call)
        => Discarded(call) && (Ancestor<ISimpleAssignmentOperation>(call, static _ => true)?.Target
            is not IParameterReferenceOperation { Parameter: { Name: "_" } parameter }
            || References(call, parameter).All(Written));
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class DroppedOutcomeRule() : CompilationStartAnalyzer(Descriptors.DroppedOutcome) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        ThinktectureSymbols generated = host.Table(static held => new ThinktectureSymbols(held));
        bool Outcome(IMethodSymbol method)
            => method.ReturnType.SpecialType is SpecialType.System_Boolean || method.ReturnType.AllInterfaces.Any(face => Same(face, generated.ValidationError));
        return [
            new AnalyzerAction.Operation([OperationKind.Invocation], (found, analysis) => {
                if (found is IInvocationOperation { TargetMethod: var method } call && Outcome(method) && Drops.Unused(call)
                    && call.Arguments.Any(static argument => argument.Parameter?.RefKind is RefKind.Out) && !host.Defined(method, analysis.CancellationToken)
                    && host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                    && call.Arguments.Where(static argument => argument.Parameter?.RefKind is RefKind.Out
                        && argument.Value is IDeclarationExpressionOperation { Expression: ILocalReferenceOperation } or ILocalReferenceOperation)
                        .SelectMany(argument => flow.Reads(argument)).Any(read => !Checked(read, flow)))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.DroppedOutcome, call.Syntax.GetLocation(), method.Name));
            }),
        ];
    }

    private static bool Checked(IOperation read, DataFlow flow)
        => Variable(read) is { } variable
        && (Consumer(read) switch {
            IConditionalAccessOperation { Operation: var held } => Stripped(held) == read,
            ICoalesceOperation { Value: var held } => Stripped(held) == read,
            ISwitchExpressionOperation { Value: var held } => Stripped(held) == read,
            var test => test is not null && Same(Subject(test, holds: null), variable),
        } || flow.Guarded(read, (condition, holds) => Same(Subject(condition, holds), variable)));

    private static ISymbol? Subject(IOperation test, bool? holds)
        => Stripped(test) switch {
            IIsPatternOperation { Value: var value, Pattern: var pattern } when Excludes(pattern, holds) => Variable(Stripped(value)),
            IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals, LeftOperand: var left, RightOperand: var right } comparison
                when holds is null || holds == (comparison.OperatorKind is BinaryOperatorKind.NotEquals)
                => Defaulted(right) ? Variable(Stripped(left)) : Defaulted(left) ? Variable(Stripped(right)) : null,
            _ => null,
        };

    private static bool Excludes(IPatternOperation pattern, bool? matches)
        => pattern switch {
            INegatedPatternOperation negated => Excludes(negated.Pattern, !matches),
            IConstantPatternOperation constant => matches is null || matches != Defaulted(constant.Value),
            IDeclarationPatternOperation { MatchesNull: true } or IDiscardPatternOperation => false,
            IRecursivePatternOperation or IDeclarationPatternOperation or ITypePatternOperation => matches is not false,
            _ => matches is null,
        };

    private static bool Defaulted(IOperation operand)
        => Null(operand) || Stripped(operand) is IDefaultValueOperation
        || operand.ConstantValue is { HasValue: true, Value: false or '\0' or 0 or 0U or 0L or 0UL or 0F or 0D or 0M or (byte)0 or (sbyte)0 or (short)0 or (ushort)0 };
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class DroppedStructEditRule() : CompilationStartAnalyzer(Descriptors.DroppedStructEdit) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        RuntimeSymbols runtime = host.Table(static held => new RuntimeSymbols(held));
        ConcurrentDictionary<ITypeSymbol, bool> owned = new(SymbolEqualityComparer.Default);
        ConcurrentDictionary<IMethodSymbol, bool> mutating = new(SymbolEqualityComparer.Default);
        static bool ReceiverWrite(IOperation operation)
            => operation is IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance }
            && Chain(operation, static held => held.Parent is IMemberReferenceOperation member && member.Instance == held ? member : null)
                .Any(static held => Written(held) || (held.Parent is IInvocationOperation { TargetMethod.IsReadOnly: false } call && call.Instance == held));
        bool Mutates(IMethodSymbol method, CancellationToken cancellation)
            => method.DeclaringSyntaxReferences.IsEmpty || method.IsExtern || method.DeclaringSyntaxReferences.Any(reference =>
                host.Operation(reference.GetSyntax(cancellation), cancellation)
                    ?.DescendantsAndSelf().Any(ReceiverWrite) is not false);
        return [
            new AnalyzerAction.Operation([OperationKind.Invocation], (found, analysis) => {
                if (found is IInvocationOperation {
                        TargetMethod: { IsStatic: false, IsReadOnly: false, ContainingType: { TypeKind: TypeKind.Struct, IsReadOnly: false } owner } method,
                        Instance: { } instance,
                    } call
                    && Drops.Unused(call) && !call.Arguments.Any(static argument => argument.Parameter?.RefKind is RefKind.Out)
                    && !Contracts(method).Any(contract => Among(contract, runtime.Releases))
                    && Copied(Stripped(instance), analysis.ContainingSymbol)
                    && owned.GetOrAdd(owner, Owns)
                    && mutating.GetOrAdd(method.OriginalDefinition, held => Mutates(held, analysis.CancellationToken)))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.DroppedStructEdit, call.Syntax.GetLocation(), method.Name, instance.Syntax));
            }),
        ];
    }

    private static bool Copied(IOperation instance, ISymbol container)
        => instance switch {
            IPropertyReferenceOperation { Property.ReturnsByRef: false } => true,
            IInvocationOperation { TargetMethod.ReturnsByRef: false } => true,
            IFieldReferenceOperation { Field: { IsReadOnly: true } field }
                => !(container is IMethodSymbol { MethodKind: MethodKind.Constructor or MethodKind.StaticConstructor } or IMethodSymbol { IsInitOnly: true }
                    && Same(container.ContainingType, field.ContainingType)),
            IParameterReferenceOperation { Parameter.RefKind: RefKind.In or RefKind.RefReadOnlyParameter } => true,
            ILocalReferenceOperation { Local: { IsForEach: true, RefKind: RefKind.None } or { RefKind: RefKind.RefReadOnly } } => true,
            IFieldReferenceOperation { Instance: { } receiver } => Copied(receiver, container),
            _ => false,
        };

    private static bool Owns(ITypeSymbol type)
        => type.IsUnmanagedType && type.GetMembers().OfType<IFieldSymbol>().Where(static field => !field.IsStatic).All(static field => field.Type switch {
            IPointerTypeSymbol or IFunctionPointerTypeSymbol => false,
            { SpecialType: SpecialType.System_IntPtr or SpecialType.System_UIntPtr } => false,
            { SpecialType: not SpecialType.None } => true,
            { TypeKind: TypeKind.Struct } nested => Owns(nested),
            _ => true,
        });
}

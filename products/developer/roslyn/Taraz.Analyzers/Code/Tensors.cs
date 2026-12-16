using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers.Code;

// --- [COMPOSITION] ---------------------------------------------------------------------

public sealed class TensorPredicateRule() : RuleSource(Descriptors.s_tensorPredicate) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        LanguageExtTypes package = host.Table(static held => new LanguageExtTypes(held));
        INamedTypeSymbol? tensor = host.Type("T:System.Numerics.Tensors.TensorPrimitives");
        INamedTypeSymbol? number = host.Type("T:System.Numerics.INumberBase`1");
        INamedTypeSymbol? readSpan = host.Type(typeof(ReadOnlySpan<>));
        INamedTypeSymbol? enumerable = host.Type(typeof(Enumerable));
        ImmutableArray<INamedTypeSymbol> numeric = [
            .. new[] {
                SpecialType.System_Byte, SpecialType.System_SByte, SpecialType.System_Int16, SpecialType.System_UInt16, SpecialType.System_Int32, SpecialType.System_UInt32,
                SpecialType.System_Int64, SpecialType.System_UInt64, SpecialType.System_IntPtr, SpecialType.System_UIntPtr, SpecialType.System_Single, SpecialType.System_Double,
                SpecialType.System_Decimal,
            }.Select(host.Compilation.GetSpecialType),
            .. host.Members("T:System.Int128", "T:System.UInt128", "T:System.Half").OfType<INamedTypeSymbol>(),
        ];
        ImmutableArray<IMethodSymbol> copy = [
            .. host.Members("T:System.Span`1", "T:System.ReadOnlySpan`1").OfType<INamedTypeSymbol>().SelectMany(static span => Members(span, nameof(ReadOnlySpan<>.ToArray))),
        ];
        ImmutableArray<IMethodSymbol> all = [
            .. Members(enumerable, nameof(Enumerable.All)),
            .. Members(package.Seq, "ForAll").Where(static method => !Sourced(method)),
        ];
        ImmutableArray<IMethodSymbol> any = [
            .. Members(enumerable, nameof(Enumerable.Any)).Where(static method => method.Parameters.Length is 2),
            .. Members(package.Seq, "Exists").Where(static method => !Sourced(method)),
        ];
        ImmutableArray<IMethodSymbol> factories = [
            .. Members(package.Prelude, "Seq").Where(static method => !Sourced(method) && method.TypeParameters is [var element] && method.Parameters.Length > 1
                && method.Parameters.All(parameter => Same(parameter.Type, element))),
        ];

        bool TensorTest(IMethodSymbol method)
            => method.TypeParameters is [var element] && method.ReturnType.SpecialType is SpecialType.System_Boolean
            && method.Parameters is [{ Type: INamedTypeSymbol { TypeArguments: [var input] } span }]
            && Same(span, readSpan) && Same(input, element);

        ImmutableDictionary<ISymbol, (string? All, string? Any)> predicates = (
            from method in (number?.GetMembers() ?? []).OfType<IMethodSymbol>()
            where method.IsStatic && method.ReturnType.SpecialType is SpecialType.System_Boolean && method.Parameters.Length is 1
            let every = Members(tensor, method.Name + nameof(Enumerable.All)).FirstOrDefault(TensorTest)
            let some = Members(tensor, method.Name + nameof(Enumerable.Any)).FirstOrDefault(TensorTest)
            where every is not null || some is not null
            from scalar in numeric.SelectMany(type => Members(type, method.Name))
            where scalar.IsStatic && scalar.ReturnType.SpecialType is SpecialType.System_Boolean
                && scalar.Parameters is [{ Type: var input }] && Same(input, scalar.ContainingType)
            select (Method: (ISymbol)scalar, Tests: (All: every?.Name, Any: some?.Name)))
            .ToImmutableDictionary(static row => row.Method, static row => row.Tests, SymbolEqualityComparer.Default);

        string? Suffix(IOperation values, bool narrows, bool every)
            => values switch {
                IInvocationOperation fresh when Among(fresh.TargetMethod, factories) => "",
                IInvocationOperation span when !narrows && Among(span.TargetMethod, copy) && (!every || span.Instance is ILocalReferenceOperation or IParameterReferenceOperation)
                    => every ? " and accept an empty span" : "",
                IArrayCreationOperation { DimensionSizes: [{ ConstantValue: { HasValue: true, Value: int length } }] } when !narrows && (!every || length > 0) => "",
                ICollectionExpressionOperation { Type: IArrayTypeSymbol, Elements: var elements }
                    when !narrows && (!every || !elements.IsEmpty) && elements.All(static element => element is not ISpreadOperation) => "",
                IConversionOperation { Type: IArrayTypeSymbol, OperatorMethod: null, Operand: ICollectionExpressionOperation { Elements: var elements } }
                    when !narrows && (!every || !elements.IsEmpty) && elements.All(static element => element is not ISpreadOperation) => "",
                _ => null,
            };

        Diagnostic? Finding(IOperation found, bool every)
            => found is IInvocationOperation call && Receiver(call) is { } receiver
            && call.Arguments.FirstOrDefault(static argument => argument.Parameter?.Type.TypeKind is TypeKind.Delegate) is { Value: var test }
            && Predicate(test) is { } predicate && predicates.TryGetValue(predicate.Method, out (string? All, string? Any) choices)
            && (every ? choices.All : choices.Any) is { } native
            && !Quoted(call, host)
            && Suffix(Stripped(receiver), predicate.Narrows, every) is { } suffix
                ? Diagnostic.Create(Descriptors.s_tensorPredicate, Named(call), native, suffix)
                : null;

        return tensor is null || Sourced(tensor) || predicates.IsEmpty ? [] : [
            new Rule.Call([.. all], (found, analysis) => {
                if (Finding(found, every: true) is { } finding) analysis.ReportDiagnostic(finding);
            }),
            new Rule.Call([.. any], (found, analysis) => {
                if (Finding(found, every: false) is { } finding) analysis.ReportDiagnostic(finding);
            }),
        ];
    }

    private static (IMethodSymbol Method, bool Narrows)? Predicate(IOperation predicate)
        => Stripped(predicate) switch {
            IDelegateCreationOperation { Target: IMethodReferenceOperation { Instance: null, Method: var method } } => (method, false),
            IDelegateCreationOperation {
                Target: IAnonymousFunctionOperation {
                    Symbol.Parameters: [var parameter], Body.Operations: [IReturnOperation { ReturnedValue: IInvocationOperation { Arguments: [var argument] } test }],
                },
            } => argument.Value switch {
                IParameterReferenceOperation read when Same(read.Parameter, parameter) => (test.TargetMethod, false),
                IConversionOperation {
                    IsChecked: false, OperatorMethod: null, Type.SpecialType: SpecialType.System_Single,
                    Operand: IParameterReferenceOperation { Type.SpecialType: SpecialType.System_Double } read,
                } when Same(read.Parameter, parameter) => (test.TargetMethod, true),
                _ => null,
            },
            _ => null,
        };
}

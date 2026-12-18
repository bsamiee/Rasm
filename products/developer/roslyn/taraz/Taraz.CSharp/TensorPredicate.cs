using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.CSharp.LanguageExt;

namespace Taraz.CSharp;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class TensorPredicateRule() : CompilationStartAnalyzer(Descriptors.TensorPredicate) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        LanguageExtSymbols package = host.Table(static held => new LanguageExtSymbols(held));
        INamedTypeSymbol? tensor = host.Type("T:System.Numerics.Tensors.TensorPrimitives");
        INamedTypeSymbol? number = host.Type("T:System.Numerics.INumberBase`1");
        INamedTypeSymbol? readSpan = host.Type(typeof(ReadOnlySpan<>));
        INamedTypeSymbol? enumerable = host.Type(typeof(Enumerable));
        INamedTypeSymbol? immutable = host.Type(typeof(ImmutableArray<>));
        INamedTypeSymbol? immutableQueries = host.Type(typeof(ImmutableArrayExtensions));
        ImmutableArray<IMethodSymbol> copy = [
            .. host.Members("T:System.Span`1", "T:System.ReadOnlySpan`1").OfType<INamedTypeSymbol>().SelectMany(static span => Members(span, nameof(ReadOnlySpan<>.ToArray))),
        ];
        ImmutableArray<IMethodSymbol> all = [
            .. Members(enumerable, nameof(Enumerable.All)), .. Members(immutableQueries, nameof(ImmutableArrayExtensions.All)),
            .. Members(package.Seq, "ForAll").Where(static method => !IsInSource(method)),
        ];
        ImmutableArray<IMethodSymbol> any = [
            .. Members(enumerable, nameof(Enumerable.Any)).Concat(Members(immutableQueries, nameof(ImmutableArrayExtensions.Any))).Where(static method => method.Parameters.Length is 2),
            .. Members(package.Seq, "Exists").Where(static method => !IsInSource(method)),
        ];
        ImmutableArray<IMethodSymbol> factories = [
            .. Members(package.Prelude, "Seq").Where(static method => !IsInSource(method) && method.TypeParameters is [var element] && method.Parameters.Length > 1
                && method.Parameters.All(parameter => Same(parameter.Type, element))),
        ];

        bool TensorTest(IMethodSymbol method)
            => method.TypeParameters is [var element] && method.ReturnType.SpecialType is SpecialType.System_Boolean
            && method.Parameters is [{ Type: INamedTypeSymbol { TypeArguments: [var input] } span }]
            && Same(span, readSpan) && Same(input, element);

        ImmutableDictionary<ISymbol, (IMethodSymbol? All, IMethodSymbol? Any)> predicates = (
            from method in (number?.GetMembers() ?? []).OfType<IMethodSymbol>()
            where method.IsStatic && method.ReturnType.SpecialType is SpecialType.System_Boolean && method.Parameters.Length is 1
            let every = Members(tensor, method.Name + nameof(Enumerable.All)).FirstOrDefault(TensorTest)
            let some = Members(tensor, method.Name + nameof(Enumerable.Any)).FirstOrDefault(TensorTest)
            where every is not null || some is not null
            select (Method: (ISymbol)method, Tests: (All: every, Any: some)))
            .ToImmutableDictionary(static row => row.Method, static row => row.Tests, SymbolEqualityComparer.Default);

        bool Contiguous(IOperation source)
            => Typed(Holder(source)) is { } held && (held is IArrayTypeSymbol { IsSZArray: true, NullableAnnotation: NullableAnnotation.NotAnnotated } || Same(held, immutable));

        return tensor is null || IsInSource(tensor) || predicates.IsEmpty ? [] : [
            new AnalyzerAction.MemberReference([.. all, .. any], (found, analysis) => {
                if (found is IInvocationOperation call && Receiver(call) is { } receiver
                    && call.Arguments.FirstOrDefault(static argument => argument.Parameter?.Type.TypeKind is TypeKind.Delegate) is { Value: var test }
                    && Predicate(test) is { } predicate && !IsInSource(predicate)
                    && Fulfilled(predicate).Select(Declaration).FirstOrDefault(predicates.ContainsKey) is { } contract
                    && Among(call.TargetMethod, all) is var every
                    && (every ? predicates[contract].All : predicates[contract].Any) is { } native && !Quoted(call, host)
                    && Stripped(receiver) switch {
                        IConversionOperation { OperatorMethod: null, Type: IArrayTypeSymbol, Operand: ICollectionExpressionOperation collection } => collection,
                        var source => source,
                    } switch {
                        IInvocationOperation fresh when Among(fresh.TargetMethod, factories) => "",
                        IInvocationOperation span when Among(span.TargetMethod, copy)
                            && (!every || span.Instance is ILocalReferenceOperation or IParameterReferenceOperation)
                            => every ? " and accept an empty span" : "",
                        IArrayCreationOperation { DimensionSizes: [{ ConstantValue: { HasValue: true, Value: int length } }] }
                            when !every || length > 0 => "",
                        ICollectionExpressionOperation { Type: IArrayTypeSymbol, Elements: var elements }
                            when (!every || !elements.IsEmpty) && elements.All(static element => element is not ISpreadOperation) => "",
                        var source when Contiguous(source) => every ? " and accept an empty span" : "",
                        _ => null,
                    } is { } suffix)
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.TensorPredicate, Named(call), native.Name, suffix));
            }),
        ];
    }

    private static IMethodSymbol? Predicate(IOperation predicate)
        => Stripped(predicate) switch {
            IDelegateCreationOperation { Target: IMethodReferenceOperation { Instance: null, Method: var method } } => method,
            IDelegateCreationOperation {
                Target: IAnonymousFunctionOperation {
                    Symbol.Parameters: [var parameter],
                    Body.Operations: [IReturnOperation { ReturnedValue: IInvocationOperation { Arguments: [{ Value: IParameterReferenceOperation read }] } test }],
                },
            } when Same(read.Parameter, parameter) => test.TargetMethod,
            _ => null,
        };
}

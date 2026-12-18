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
        if (host.Type("T:System.Numerics.Tensors.TensorPrimitives") is not { } tensor || IsInSource(tensor)) return [];

        INamedTypeSymbol? readOnlySpan = host.Type(typeof(ReadOnlySpan<>));
        ImmutableArray<INamedTypeSymbol> contracts = [
            .. host.Members("T:System.Numerics.INumberBase`1", "T:System.Numerics.IBinaryNumber`1").OfType<INamedTypeSymbol>(),
        ];

        bool IsTensorTest(IMethodSymbol method)
            => method.TypeParameters is [var element] && method.ReturnType.SpecialType is SpecialType.System_Boolean
            && method.Parameters is [{ Type: INamedTypeSymbol { TypeArguments: [var input] } span }]
            && IsSame(span, readOnlySpan) && IsSame(input, element);

        ImmutableDictionary<ISymbol, (IMethodSymbol? All, IMethodSymbol? Any)> predicates = (
            from contract in contracts
            from method in contract.GetMembers().OfType<IMethodSymbol>()
            where method.IsStatic && method.ReturnType.SpecialType is SpecialType.System_Boolean && method.Parameters.Length is 1
            let allTest = GetMethods(tensor, method.Name + nameof(Enumerable.All)).FirstOrDefault(IsTensorTest)
            let anyTest = GetMethods(tensor, method.Name + nameof(Enumerable.Any)).FirstOrDefault(IsTensorTest)
            where allTest is not null || anyTest is not null
            select (Method: (ISymbol)method, Tests: (All: allTest, Any: anyTest)))
            .ToImmutableDictionary(static row => row.Method, static row => row.Tests, SymbolEqualityComparer.Default);
        if (predicates.IsEmpty) return [];

        LanguageExtSymbols package = host.Table(static start => new LanguageExtSymbols(start));
        INamedTypeSymbol? enumerable = host.Type(typeof(Enumerable));
        INamedTypeSymbol? immutable = host.Type(typeof(ImmutableArray<>));
        INamedTypeSymbol? immutableQueries = host.Type(typeof(ImmutableArrayExtensions));
        ImmutableArray<IMethodSymbol> spanCopies = [
            .. host.Members("T:System.Span`1", "T:System.ReadOnlySpan`1").OfType<INamedTypeSymbol>().SelectMany(static span => GetMethods(span, nameof(ReadOnlySpan<>.ToArray))),
        ];
        ImmutableArray<IMethodSymbol> all = [
            .. GetMethods(enumerable, nameof(Enumerable.All)), .. GetMethods(immutableQueries, nameof(ImmutableArrayExtensions.All)),
            .. GetMethods(package.Seq, "ForAll").Where(static method => !IsInSource(method)),
        ];
        ImmutableArray<IMethodSymbol> any = [
            .. GetMethods(enumerable, nameof(Enumerable.Any)).Concat(GetMethods(immutableQueries, nameof(ImmutableArrayExtensions.Any))).Where(static method => method.Parameters.Length is 2),
            .. GetMethods(package.Seq, "Exists").Where(static method => !IsInSource(method)),
        ];
        ImmutableArray<IMethodSymbol> factories = [
            .. GetMethods(package.Prelude, "Seq").Where(static method => !IsInSource(method) && method.TypeParameters is [var element] && method.Parameters.Length > 1
                && method.Parameters.All(parameter => IsSame(parameter.Type, element))),
        ];

        bool IsContiguous(IOperation source)
            => MemberType(ReferencedSymbol(source)) is { } type
            && (type is IArrayTypeSymbol { IsSZArray: true, NullableAnnotation: NullableAnnotation.NotAnnotated } || IsSame(type, immutable));

        bool? AcceptsEmpty(IOperation receiver, bool isAll)
            => SkipConversions(receiver) switch {
                IConversionOperation { OperatorMethod: null, Type: IArrayTypeSymbol, Operand: ICollectionExpressionOperation collection } => collection,
                var source => source,
            } switch {
                IInvocationOperation creation when IsOneOf(creation.TargetMethod, factories) => false,
                IInvocationOperation { Instance: var span, TargetMethod: var method } when IsOneOf(method, spanCopies)
                    && (!isAll || span is ILocalReferenceOperation or IParameterReferenceOperation) => isAll,
                IArrayCreationOperation { DimensionSizes: [{ ConstantValue: { HasValue: true, Value: int length } }] } when !isAll || length > 0 => false,
                ICollectionExpressionOperation { Type: IArrayTypeSymbol, Elements: var elements }
                    when (!isAll || !elements.IsEmpty) && elements.All(static element => element is not ISpreadOperation) => false,
                var source when IsContiguous(source) => isAll,
                _ => null,
            };

        return [
            new AnalyzerAction.MemberReference([.. all, .. any], (operation, analysis)
                => operation is IInvocationOperation call && Receiver(call) is { } receiver
                    && call.Arguments.FirstOrDefault(static argument => argument.Parameter?.Type.TypeKind is TypeKind.Delegate) is { Value: var callback }
                    && Predicate(callback) is { } predicate && !IsInSource(predicate)
                    && OverriddenOrImplementedMembers(predicate).Select(OriginalDeclaration).FirstOrDefault(predicates.ContainsKey) is { } contract
                    && IsOneOf(call.TargetMethod, all) is var isAll
                    && (isAll ? predicates[contract].All : predicates[contract].Any) is { } tensorTest && !IsCapturedAsSyntax(call, host)
                    && AcceptsEmpty(receiver, isAll) is { } acceptsEmpty
                        ? [Diagnostic.Create(Descriptors.TensorPredicate, NameLocation(call), tensorTest.Name, acceptsEmpty ? " and accept an empty span" : "")]
                        : []),
        ];
    }

    private static IMethodSymbol? Predicate(IOperation callback)
        => SkipConversions(callback) switch {
            IDelegateCreationOperation { Target: IMethodReferenceOperation { Instance: null, Method: var method } } => method,
            IDelegateCreationOperation {
                Target: IAnonymousFunctionOperation {
                    Symbol.Parameters: [var parameter],
                    Body.Operations: [IReturnOperation { ReturnedValue: IInvocationOperation { Arguments: [{ Value: IParameterReferenceOperation read }] } test }],
                },
            } when IsSame(read.Parameter, parameter) => test.TargetMethod,
            _ => null,
        };
}

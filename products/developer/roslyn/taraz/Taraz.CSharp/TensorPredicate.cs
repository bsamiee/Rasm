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

        bool TensorTest(IMethodSymbol method)
            => method.TypeParameters is [var element] && method.ReturnType.SpecialType is SpecialType.System_Boolean
            && method.Parameters is [{ Type: INamedTypeSymbol { TypeArguments: [var input] } span }]
            && IsSame(span, readSpan) && IsSame(input, element);

        ImmutableDictionary<ISymbol, (IMethodSymbol? All, IMethodSymbol? Any)> predicates = (
            from method in (number?.GetMembers() ?? []).OfType<IMethodSymbol>()
            where method.IsStatic && method.ReturnType.SpecialType is SpecialType.System_Boolean && method.Parameters.Length is 1
            let every = GetMethods(tensor, method.Name + nameof(Enumerable.All)).FirstOrDefault(TensorTest)
            let some = GetMethods(tensor, method.Name + nameof(Enumerable.Any)).FirstOrDefault(TensorTest)
            where every is not null || some is not null
            select (Method: (ISymbol)method, Tests: (All: every, Any: some)))
            .ToImmutableDictionary(static row => row.Method, static row => row.Tests, SymbolEqualityComparer.Default);

        bool Contiguous(IOperation source)
            => MemberType(ReferencedSymbol(source)) is { } held && (held is IArrayTypeSymbol { IsSZArray: true, NullableAnnotation: NullableAnnotation.NotAnnotated } || IsSame(held, immutable));

        return tensor is null || IsInSource(tensor) || predicates.IsEmpty ? [] : [
            new AnalyzerAction.MemberReference([.. all, .. any], (found, analysis) => {
                if (found is IInvocationOperation call && Receiver(call) is { } receiver
                    && call.Arguments.FirstOrDefault(static argument => argument.Parameter?.Type.TypeKind is TypeKind.Delegate) is { Value: var test }
                    && Predicate(test) is { } predicate && !IsInSource(predicate)
                    && OverriddenOrImplementedMembers(predicate).Select(OriginalDeclaration).FirstOrDefault(predicates.ContainsKey) is { } contract
                    && IsOneOf(call.TargetMethod, all) is var every
                    && (every ? predicates[contract].All : predicates[contract].Any) is { } native && !IsCapturedAsSyntax(call, host)
                    && SkipConversions(receiver) switch {
                        IConversionOperation { OperatorMethod: null, Type: IArrayTypeSymbol, Operand: ICollectionExpressionOperation collection } => collection,
                        var source => source,
                    } switch {
                        IInvocationOperation fresh when IsOneOf(fresh.TargetMethod, factories) => "",
                        IInvocationOperation span when IsOneOf(span.TargetMethod, copy)
                            && (!every || span.Instance is ILocalReferenceOperation or IParameterReferenceOperation)
                            => every ? " and accept an empty span" : "",
                        IArrayCreationOperation { DimensionSizes: [{ ConstantValue: { HasValue: true, Value: int length } }] }
                            when !every || length > 0 => "",
                        ICollectionExpressionOperation { Type: IArrayTypeSymbol, Elements: var elements }
                            when (!every || !elements.IsEmpty) && elements.All(static element => element is not ISpreadOperation) => "",
                        var source when Contiguous(source) => every ? " and accept an empty span" : "",
                        _ => null,
                    } is { } suffix)
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.TensorPredicate, NameLocation(call), native.Name, suffix));
            }),
        ];
    }

    private static IMethodSymbol? Predicate(IOperation predicate)
        => SkipConversions(predicate) switch {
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

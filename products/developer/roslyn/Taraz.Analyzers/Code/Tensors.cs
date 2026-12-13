using System.Collections.Immutable;
using Analyzer.Utilities;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers.Code;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class TensorPredicateAnalyzer() : RuleAnalyzer(Descriptors.s_tensorPredicate) {
    private protected override IEnumerable<Rule> Rules(Compilation compilation) {
        WellKnownTypeProvider types = WellKnownTypeProvider.GetOrCreate(compilation);
        INamedTypeSymbol? tensor = types.GetOrCreateTypeByMetadataName("System.Numerics.Tensors.TensorPrimitives");
        INamedTypeSymbol? number = types.GetOrCreateTypeByMetadataName("System.Numerics.INumberBase`1");
        INamedTypeSymbol? readSpan = types.Resolved(typeof(ReadOnlySpan<>));
        INamedTypeSymbol? tree = types.GetOrCreateTypeByMetadataName("System.Linq.Expressions.Expression`1");
        LanguageExtTypes languageExt = LanguageExtTypes.For(compilation);
        ImmutableArray<INamedTypeSymbol> numeric = types.Present(
            "System.Byte", "System.SByte", "System.Int16", "System.UInt16", "System.Int32", "System.UInt32",
            "System.Int64", "System.UInt64", "System.IntPtr", "System.UIntPtr", "System.Int128", "System.UInt128",
            "System.Half", "System.Single", "System.Double", "System.Decimal");
        ImmutableArray<IMethodSymbol> copy = [.. types.Present("System.Span`1", "System.ReadOnlySpan`1")
            .SelectMany(static span => Members(span, nameof(ReadOnlySpan<>.ToArray)))];
        ImmutableArray<IMethodSymbol> all = [
            .. Members(types.Resolved(typeof(Enumerable)), nameof(Enumerable.All)),
            .. Members(languageExt.Seq, "ForAll").Where(static method => !Sourced(method)),
        ];
        ImmutableArray<IMethodSymbol> any = [
            .. Members(types.Resolved(typeof(Enumerable)), nameof(Enumerable.Any)).Where(static method => method.Parameters.Length is 2),
            .. Members(languageExt.Seq, "Exists").Where(static method => !Sourced(method)),
        ];
        ImmutableArray<IMethodSymbol> factories = [.. Members(languageExt.Prelude, "Seq")
            .Where(static method => !Sourced(method) && method.TypeParameters is [var element] && method.Parameters.Length > 1
                && method.Parameters.All(parameter => Same(parameter.Type, element)))];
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

        bool TensorTest(IMethodSymbol method)
            => method.TypeParameters is [var element] && method.ReturnType.SpecialType is SpecialType.System_Boolean
            && method.Parameters is [{ Type: INamedTypeSymbol { TypeArguments: [var input] } span }]
            && Same(span, readSpan) && Same(input, element);

        return tensor is null || !string.Equals(tensor.ContainingAssembly.Identity.Name, "System.Numerics.Tensors", StringComparison.Ordinal) || predicates.IsEmpty
            ? [] : [new SyntaxRule([SyntaxKind.InvocationExpression], (node, analysis) =>
            node is InvocationExpressionSyntax { Expression: MemberAccessExpressionSyntax { Name.Identifier.ValueText: "All" or "Any" or "ForAll" or "Exists" } or SimpleNameSyntax { Identifier.ValueText: "All" or "Any" } }
            && analysis.SemanticModel.GetOperation(node, analysis.CancellationToken) is IInvocationOperation call
            && (Among(call.TargetMethod, all), Among(call.TargetMethod, any)) is (var every, var some) && (every || some)
            && Receiver(call) is { } receiver
            && call.Arguments.FirstOrDefault(static argument => argument.Parameter?.Type.TypeKind is TypeKind.Delegate) is { Value: var test }
            && Predicate(test) is { } predicate && predicates.TryGetValue(predicate.Method, out (string? All, string? Any) choices)
            && (every ? choices.All : choices.Any) is { } native
            && Ancestor<IConversionOperation>(call, cast => Same(cast.Type, tree)) is null
            ? Stripped(receiver) switch {
                IInvocationOperation fresh when Among(fresh.TargetMethod, factories)
                    => [Diagnostic.Create(Descriptors.s_tensorPredicate, Named(call), native, "")],
                IInvocationOperation span when !predicate.Narrows && Among(span.TargetMethod, copy)
                    && (!every || span.Instance is ILocalReferenceOperation or IParameterReferenceOperation)
                    => [Diagnostic.Create(Descriptors.s_tensorPredicate, Named(call), native, every ? " and accept an empty span" : "")],
                IArrayCreationOperation { DimensionSizes: [{ ConstantValue: { HasValue: true, Value: int length } }] }
                    when !predicate.Narrows && (!every || length > 0)
                    => [Diagnostic.Create(Descriptors.s_tensorPredicate, Named(call), native, "")],
                ICollectionExpressionOperation { Type: IArrayTypeSymbol, Elements: var elements }
                    when !predicate.Narrows && (!every || !elements.IsEmpty) && elements.All(static element => element is not ISpreadOperation)
                    => [Diagnostic.Create(Descriptors.s_tensorPredicate, Named(call), native, "")],
                IConversionOperation { Type: IArrayTypeSymbol, OperatorMethod: null, Operand: ICollectionExpressionOperation { Elements: var elements } }
                    when !predicate.Narrows && (!every || !elements.IsEmpty) && elements.All(static element => element is not ISpreadOperation)
                    => [Diagnostic.Create(Descriptors.s_tensorPredicate, Named(call), native, "")],
                _ => [],
            }
            : [])];
    }

    private static (IMethodSymbol Method, bool Narrows)? Predicate(IOperation predicate)
        => Stripped(predicate) switch {
            IDelegateCreationOperation { Target: IMethodReferenceOperation { Instance: null, Method: var method } } => (method, false),
            IDelegateCreationOperation { Target: IAnonymousFunctionOperation { Symbol.Parameters: [var parameter], Body.Operations: [IReturnOperation { ReturnedValue: IInvocationOperation { Arguments: [var argument] } test }] } } =>
                argument.Value switch {
                    IParameterReferenceOperation read when Same(read.Parameter, parameter) => (test.TargetMethod, false),
                    IConversionOperation {
                        IsChecked: false, OperatorMethod: null, Type.SpecialType: SpecialType.System_Single,
                        Operand: IParameterReferenceOperation { Type.SpecialType: SpecialType.System_Double } read
                    } when Same(read.Parameter, parameter) => (test.TargetMethod, true),
                    _ => null,
                },
            _ => null,
        };
}

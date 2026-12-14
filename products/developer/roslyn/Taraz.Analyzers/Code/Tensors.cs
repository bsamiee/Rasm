using System.Collections.Immutable;
using Analyzer.Utilities;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers.Code;

// --- [COMPOSITION] ---------------------------------------------------------------------

public sealed class TensorPredicateRule() : RuleSource(Descriptors.s_tensorPredicate) {
    internal override IEnumerable<Rule> Rules(Compilation compilation, AnalyzerOptions options) {
        WellKnownTypeProvider types = WellKnownTypeProvider.GetOrCreate(compilation);
        INamedTypeSymbol? tensor = types.GetOrCreateTypeByMetadataName("System.Numerics.Tensors.TensorPrimitives");
        INamedTypeSymbol? number = types.GetOrCreateTypeByMetadataName("System.Numerics.INumberBase`1");
        INamedTypeSymbol? readSpan = types.Resolved(typeof(ReadOnlySpan<>));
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

        IEnumerable<Diagnostic> Replacements(IInvocationOperation call, bool every)
            => Receiver(call) is { } receiver
            && call.Arguments.FirstOrDefault(static argument => argument.Parameter?.Type.TypeKind is TypeKind.Delegate) is { Value: var test }
            && Predicate(test) is { } predicate && predicates.TryGetValue(predicate.Method, out (string? All, string? Any) choices)
            && (every ? choices.All : choices.Any) is { } native
            && !Quoted(call)
            && Stripped(receiver) is var values
            && (values switch {
                IInvocationOperation fresh when Among(fresh.TargetMethod, factories) => "",
                IInvocationOperation span when !predicate.Narrows && Among(span.TargetMethod, copy)
                    && (!every || span.Instance is ILocalReferenceOperation or IParameterReferenceOperation)
                    => every ? " and accept an empty span" : "",
                IArrayCreationOperation { DimensionSizes: [{ ConstantValue: { HasValue: true, Value: int length } }] }
                    when !predicate.Narrows && (!every || length > 0) => "",
                ICollectionExpressionOperation { Type: IArrayTypeSymbol, Elements: var elements }
                    when !predicate.Narrows && (!every || !elements.IsEmpty) && elements.All(static element => element is not ISpreadOperation) => "",
                IConversionOperation { Type: IArrayTypeSymbol, OperatorMethod: null, Operand: ICollectionExpressionOperation { Elements: var elements } }
                    when !predicate.Narrows && (!every || !elements.IsEmpty) && elements.All(static element => element is not ISpreadOperation) => "",
                _ => null,
            }) is { } suffix
                ? [Edit.Report(Descriptors.s_tensorPredicate, Named(call), (suffix, values) switch {
                    ("", IInvocationOperation { Instance: { } span }) => [(call.Syntax.GetLocation(), $"{tensor!}.{native}({span})")],
                    ("", IArrayCreationOperation array) => [(call.Syntax.GetLocation(), $"{tensor!}.{native}({array})")],
                    _ => [],
                }, native, suffix)]
                : [];

        return !Shipped(tensor, "System.Numerics.Tensors") || predicates.IsEmpty ? [] : [
            new Rule.Members<IInvocationOperation>([.. all], (call, _) => Replacements(call, every: true)),
            new Rule.Members<IInvocationOperation>([.. any], (call, _) => Replacements(call, every: false)),
        ];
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

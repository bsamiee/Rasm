using System.Collections.Immutable;
using System.Linq.Expressions;
using System.Runtime.CompilerServices;
using Analyzer.Utilities;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers.Code;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class WindowProjectionAnalyzer() : RuleAnalyzer(Descriptors.s_windowProjection) {
    private protected override IEnumerable<Rule> Rules(Compilation compilation) {
        WellKnownTypeProvider types = WellKnownTypeProvider.GetOrCreate(compilation);
        INamedTypeSymbol? expression = types.Resolved(typeof(Expression<>));
        INamedTypeSymbol? caller = types.Resolved(typeof(CallerArgumentExpressionAttribute));
        INamedTypeSymbol? super = types.GetOrCreateTypeByMetadataName("SuperLinq.SuperEnumerable");
        ImmutableArray<IMethodSymbol> windows = Members(super, "Window");
        IMethodSymbol? unbuffered = windows.SingleOrDefault(static method => method is { Arity: 1, Parameters: [_, { Type.SpecialType: SpecialType.System_Int32 }] });
        bool available = windows.Any(static method => method is { Arity: 2, Parameters: [_, { Type.SpecialType: SpecialType.System_Int32 }, { Type.TypeKind: TypeKind.Delegate }] });
        INamedTypeSymbol? enumerable = types.Resolved(typeof(Enumerable));
        INamedTypeSymbol? immutable = types.Resolved(typeof(ImmutableArray<>));
        INamedTypeSymbol? seq = types.GetOrCreateTypeByMetadataName("LanguageExt.Seq`1");
        IPropertySymbol? item = types.Resolved(typeof(IList<>))?.GetMembers().OfType<IPropertySymbol>().SingleOrDefault(static property => property.IsIndexer);
        ImmutableArray<IMethodSymbol> views = Members(seq, "AsIterable", "AsEnumerable").AddRange(Members(enumerable, nameof(Enumerable.AsEnumerable)));
        ImmutableArray<IMethodSymbol> owned = Members(enumerable, nameof(Enumerable.ToArray), nameof(Enumerable.ToList))
            .AddRange(Members(types.Resolved(typeof(ImmutableArray)), nameof(ImmutableArray.ToImmutableArray)));
        ImmutableArray<IMethodSymbol> select = Members(enumerable, nameof(Enumerable.Select));
        ImmutableArray<IMethodSymbol> toSeq = Members(types.GetOrCreateTypeByMetadataName("LanguageExt.Prelude"), "toSeq");
        IMethodSymbol? strict = Members(seq, "Strict").SingleOrDefault(static method => method.Parameters.IsEmpty);

        return !available || unbuffered is null || !string.Equals(unbuffered.ContainingAssembly.Identity.Name, "SuperLinq", StringComparison.Ordinal)
            ? []
            : [new Rule.Operations<IInvocationOperation>([OperationKind.Invocation], (call, _) =>
                call.Arguments.Length is 2
                && Same(call.TargetMethod, unbuffered)
                && call.Arguments.FirstOrDefault(static argument => argument.Parameter?.Ordinal is 1)?.Value.ConstantValue is { HasValue: true, Value: int size }
                && size > 0
                && call.Arguments.FirstOrDefault(static argument => argument.Parameter?.Ordinal is 0) is { Value: var source }
                && Stable(source)
                && Consumer(call) is IArgumentOperation { Parameter.Ordinal: 0, Parent: IInvocationOperation projected }
                && Among(projected.TargetMethod, select)
                && projected.Arguments.FirstOrDefault(static argument => argument.Parameter?.Ordinal is 1) is { Value: var selector }
                && Lambda(selector) is { Symbol.Parameters: [var window], Body.Operations: [IReturnOperation { ReturnedValue: { } value }] }
                && value.DescendantsAndSelf().All(operation => Projected(operation, window, size))
                && Consumed(projected)
                && !CapturesText(call, caller) && Ancestor<IConversionOperation>(call, cast => Same(cast.Type, expression)) is null
                    ? [Diagnostic.Create(Descriptors.s_windowProjection, Named(call))]
                    : [])];

        bool Stable(IOperation value)
            => Stripped(value) switch {
                IInvocationOperation call when Same(call.TargetMethod, strict) => true,
                IInvocationOperation view when Among(view.TargetMethod, views) && Receiver(view) is { } source => Stable(source),
                { Type: IArrayTypeSymbol { IsSZArray: true } } => true,
                ICollectionExpressionOperation created when Same(created.Type, seq) => true,
                var held => Same(held.Type, immutable),
            };

        bool Projected(IOperation operation, IParameterSymbol window, int size)
            => operation switch {
                IParameterReferenceOperation reference => !Same(reference.Parameter, window)
                    || (reference.Parent is IPropertyReferenceOperation property && property.Instance == reference && Same(property.Property, item)),
                IPropertyReferenceOperation { Instance: IParameterReferenceOperation reference, Arguments: [{ Value.ConstantValue: { HasValue: true, Value: int index } }] } property
                    => Same(reference.Parameter, window) && Same(property.Property, item) && index >= 0 && index < size,
                IBinaryOperation binary => binary.OperatorMethod is null,
                IUnaryOperation unary => unary.OperatorMethod is null,
                IConversionOperation conversion => conversion.OperatorMethod is null,
                IFieldReferenceOperation field => field.Field.IsConst || field.Field.ContainingType.IsTupleType,
                ILocalReferenceOperation or ITupleOperation or ILiteralOperation or IArgumentOperation or IParenthesizedOperation => true,
                _ => false,
            };

        bool Consumed(IInvocationOperation projected)
            => Consumer(projected) switch {
                ISpreadOperation { Parent: ICollectionExpressionOperation } => true,
                IArgumentOperation { Parameter.Ordinal: 0, Parent: IInvocationOperation next } => Among(next.TargetMethod, owned)
                    || (Among(next.TargetMethod, toSeq) && Consumer(next) is IInvocationOperation { Instance: { } instance } force
                        && Stripped(instance) == next && Same(force.TargetMethod, strict)),
                _ => false,
            };
    }
}

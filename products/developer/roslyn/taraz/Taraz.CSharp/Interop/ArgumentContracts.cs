using System.Collections.Immutable;
using System.Globalization;
using System.Text.RegularExpressions;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.CSharp.Numerics;

namespace Taraz.CSharp.Interop;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class RefusedArgumentRule() : CompilationStartAnalyzer(Descriptors.RefusedArgument) {
    private readonly record struct Candidate(IOperation Call, IOperation Input, IOperation Value, DataFlow Flow);
    private sealed record Contract(IParameterSymbol? Slot, TypeSyntax? Destination, string Name, Func<Candidate, bool?>[][] Refused, string Effect);

    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        Dictionary<string, ImmutableHashSet<ITypeSymbol>> inputs = [with(StringComparer.Ordinal)];
        ImmutableHashSet<ITypeSymbol> Accepted(string id)
            => inputs.TryGetValue(id, out ImmutableHashSet<ITypeSymbol>? types) ? types : inputs[id] = host.Members(id).OfType<IMethodSymbol>()
                .Where(static method => method.Parameters is [{ Type.SpecialType: not SpecialType.System_Object }])
                .Select(static method => method.Parameters[0].Type).ToImmutableHashSet<ITypeSymbol>(SymbolEqualityComparer.Default);

        ILookup<ISymbol, Contract> contracts = (
            from row in host.Rows("Arguments")
            where row is [_, _, _, { Length: > 0 }]
            from member in host.Members(row[0])
            let parameters = member switch {
                IMethodSymbol method => method.Parameters,
                IPropertySymbol { SetMethod: { } setter } => setter.Parameters,
                _ => [],
            }
            let slot = parameters.FirstOrDefault(parameter => string.Equals(parameter.Name, row[1], StringComparison.Ordinal))
            where member is ITypeSymbol || slot is not null
            let destination = member is ITypeSymbol ? SyntaxFactory.ParseTypeName(row[1]) : null
            let refused = row[2].Split('|').Select(choice => choice.Split('&').Select(condition => Bind(condition.Trim(), host, parameters, member, Accepted)).ToArray()).ToArray()
            select (Member: member, Contract: new Contract(slot, destination, row[1], refused, row[3])))
            .ToLookup(static row => row.Member, static row => row.Contract, DeclarationComparer.s_shared);

        IEnumerable<Diagnostic> Find(ISymbol target, IOperation operation, OperationAnalysisContext analysis)
            => from contract in contracts[target]
               where contract.Destination is null || (operation.SemanticModel is { } model && SymbolEqualityComparer.Default.Equals(operation.Type,
                   model.GetSpeculativeTypeInfo(operation.Syntax.SpanStart, contract.Destination, SpeculativeBindingOption.BindAsTypeOrNamespace).Type))
               let input = Input(operation, contract.Slot)
               where input is not null
               let flow = host.Flow(analysis)
               where Values(input, flow) is { IsEmpty: false } values
                   && values.All(value => contract.Refused.Any(choice => choice.All(test => test(new(operation, input, value, flow)) is true)))
               let site = input.Parent is IArgumentOperation { ArgumentKind: not ArgumentKind.Explicit } ? operation.Syntax : input.Syntax
               group contract by (Site: site, contract.Name, contract.Effect) into report
               select Diagnostic.Create(Descriptors.RefusedArgument, report.Key.Site.GetLocation(), target is ITypeSymbol ? target.Name : DisplayName(target),
                   report.Key.Site, report.Key.Name, report.Key.Effect);

        return [
            .. from grouping in contracts
               let target = grouping.Key
               where target is not ITypeSymbol
               select new AnalyzerAction.MemberReference([target], (operation, analysis) => Find(target, operation, analysis)),
            .. contracts.Any(static grouping => grouping.Key is ITypeSymbol)
                ? [new AnalyzerAction.Operation([OperationKind.Conversion], (operation, analysis) =>
                    operation is IConversionOperation { OperatorMethod: null, Operand.Type: { } source } && contracts.Contains(source) ? Find(source, operation, analysis) : [])]
                : ImmutableArray<AnalyzerAction>.Empty,
        ];
    }

    // --- [INPUTS]

    private static IOperation? Input(IOperation operation, IParameterSymbol? parameter)
        => operation switch {
            IConversionOperation conversion => conversion.Operand,
            IPropertyReferenceOperation { Property.SetMethod.Parameters: [.., var last], Parent: ISimpleAssignmentOperation assignment }
                when assignment.Target == operation && parameter?.Ordinal == last.Ordinal => assignment.Value,
            IInvocationOperation { TargetMethod.ReducedFrom: not null } call when parameter is not null => parameter.Ordinal is 0 ? call.Instance : Argument(call, parameter.Ordinal - 1),
            IBinaryOperation binary => parameter?.Ordinal is 0 ? binary.LeftOperand : binary.RightOperand,
            IUnaryOperation unary => unary.Operand,
            _ => parameter is null ? null : Argument(operation, parameter.Ordinal),
        };

    private static ImmutableArray<IOperation> Values(IOperation input, DataFlow flow)
        => flow.ReachingDefinitions(input, stop: static value => value is IConversionOperation {
            Type: { IsValueType: true, OriginalDefinition.SpecialType: not SpecialType.System_Nullable_T }, Conversion.IsIdentity: false,
        });

    private static IOperation ConversionSource(IOperation value)
        => Iterate(value, static conversion => conversion is IConversionOperation { OperatorMethod: null, Operand: var operand } ? operand : null).Last();

    private static IEnumerable<ITypeSymbol> ConversionTypes(IOperation value, IOperation input)
        => Iterate(value, static source => source.Parent is IConversionOperation parent ? parent : null).Append(SkipConversions(input)).Select(static source => source.Type).OfType<ITypeSymbol>();

    private static IEnumerable<IOperation> Elements(IOperation collection)
        => collection switch {
            IObjectCreationOperation { Initializer.Initializers: var additions }
                => additions.OfType<IInvocationOperation>().Select(static call => Argument(call, 0)).OfType<IOperation>(),
            _ => InitializedElements(collection),
        };

    // --- [CONDITIONS]

    private static bool? Every(IOperation? input, Candidate candidate, Func<Candidate, bool?> test)
        => input is not null && Values(input, candidate.Flow) is { IsEmpty: false } values
            ? values.Aggregate((bool?)true, (all, value) => all & test(candidate with { Input = input, Value = value }))
            : null;

    private static Func<Candidate, bool?> Bind(string condition, CompilationStart host, ImmutableArray<IParameterSymbol> parameters, ISymbol member,
        Func<string, ImmutableHashSet<ITypeSymbol>> accepted) {
        Func<Candidate, bool?> Nested(string text) => Bind(text, host, parameters, member, accepted);
        IParameterSymbol? Parameter(string name) => parameters.FirstOrDefault(parameter => string.Equals(parameter.Name, name, StringComparison.Ordinal));
        return condition switch {
            ['!', .. var inner] when Nested(inner) is var negated => candidate => !negated(candidate),
            "default" => static candidate => candidate.Value is IDefaultValueOperation
                or IObjectCreationOperation { Constructor.IsImplicitlyDeclared: true, Arguments.IsEmpty: true, Initializer: null, Type.IsValueType: true },
            "relative" => static candidate => candidate.Value.ConstantValue.Value is string path && IsRelativePath(path),
            "literal" => static candidate => ConversionSource(candidate.Value) is ILiteralOperation or IUnaryOperation { Operand: ILiteralOperation },
            "direct" => candidate => member is IMethodSymbol method && candidate.Call is IInvocationOperation call && IsSame(call.TargetMethod, method)
                && MemberDispatch.UsesImplementation(call, candidate.Flow, method, exact: true),
            "exact" => static candidate => candidate.Value is IObjectCreationOperation or IArrayCreationOperation or ILiteralOperation { ConstantValue: { HasValue: true, Value: not null } }
                || ConversionTypes(candidate.Value, candidate.Input).Any(static type => type is {
                    IsValueType: true, TypeKind: not TypeKind.TypeParameter, OriginalDefinition.SpecialType: not SpecialType.System_Nullable_T,
                }),
            "static" => static candidate => candidate.Value is IFieldReferenceOperation { Field: { IsStatic: true, IsReadOnly: true } }
                || (candidate.Value is IPropertyReferenceOperation { Property: { IsStatic: true, SetMethod: null } property } && HasBackingField(property)),
            "=null" or "=true" or "=false" when (condition is "=null" ? (bool?)null : condition is "=true") is var literal
                => candidate => candidate.Value.ConstantValue is { HasValue: true, Value: var value } ? Equals(value, literal) : null,
            [('>' or '<' or '=') and var sign, .. var bound] => Comparison(sign, bound, Parameter(bound.TrimStart('='))),
            ['T', ':', .. var name] when (name.EndsWith("[]", StringComparison.Ordinal)
                    ? DocumentationCommentId.GetFirstSymbolForReferenceId(name, host.Compilation) : host.Type(condition)) is ITypeSymbol type
                => candidate => ConversionTypes(candidate.Value, candidate.Input).Any(source => BaseTypesAndSelf(source).Concat(source.AllInterfaces).Any(contract => IsSame(contract, type))),
            [not 'T', ':', ..] when host.Members(condition) is { IsEmpty: false } members
                => candidate => IsOneOf(TargetSymbol(ForwardedCall(candidate.Value)), members)
                    || (candidate.Value.ConstantValue is { HasValue: true, Value: { } constant } && members.OfType<IFieldSymbol>().Any(field =>
                        field.HasConstantValue && Equals(field.ConstantValue, constant) && IsSame(field.Type, candidate.Value.Type))),
            _ => condition.Split([' '], 2) switch {
                ["matches", var pattern] => TextPattern(pattern),
                ["from", var source] when Nested(source) is var test => candidate => test(candidate with { Value = ConversionSource(candidate.Value) }),
                ["on", var owner] when Nested(owner) is var test
                    => candidate => Every(candidate.Value is IConversionOperation cast ? cast.Operand : CallGraph.Instance(candidate.Value), candidate, test),
                ["accepts", var id] when accepted(id) is { IsEmpty: false } types
                    => candidate => candidate.Value.Type is { TypeKind: not (TypeKind.Error or TypeKind.Dynamic or TypeKind.TypeParameter) } type
                        && type.OriginalDefinition.SpecialType is not SpecialType.System_Nullable_T && !IsNullConstant(candidate.Value) ? types.Contains(type) : null,
                ["after", var id] when host.Members(id) is { IsEmpty: false } earlier
                    => candidate => candidate.Flow.Before(candidate.Call, step => step is IInvocationOperation { Instance: { } instance } call && IsOneOf(call.TargetMethod, earlier)
                        && candidate.Flow.SameOrigin(instance, candidate.Input, static _ => false)) is ( { IsEmpty: false }, false),
                ["each", var element] when Nested(element) is var test
                    => candidate => candidate.Flow.Copies(candidate.Value).Skip(1)
                        .All(copy => copy.Syntax == SkipConversions(candidate.Input).Syntax || ExplicitParent(copy) is IVariableInitializerOperation)
                    && (Elements(candidate.Value).Any(item => Every(item, candidate, test) is true)
                        || (element is "=null" && candidate.Value is IArrayCreationOperation {
                            Initializer: null, DimensionSizes: [{ ConstantValue: { HasValue: true, Value: int and > 0 } }],
                            Type: IArrayTypeSymbol { ElementType.IsReferenceType: true },
                        })),
                ["with", var rest] when rest.Split([' '], 2) is [var name, var other] && Parameter(name) is { } parameter && Nested(other) is var test
                    => candidate => Every(Input(candidate.Call, parameter), candidate, test),
                _ => static _ => null,
            },
        };
    }

    private static Func<Candidate, bool?> Comparison(char sign, string bound, IParameterSymbol? parameter) {
        BinaryOperatorKind comparison = (sign, bound.StartsWith("=", StringComparison.Ordinal)) switch {
            ('=', _) => BinaryOperatorKind.Equals,
            ('<', true) => BinaryOperatorKind.LessThanOrEqual,
            ('<', false) => BinaryOperatorKind.LessThan,
            (_, true) => BinaryOperatorKind.GreaterThanOrEqual,
            _ => BinaryOperatorKind.GreaterThan,
        };
        double? limit = double.TryParse(bound.TrimStart('='), NumberStyles.Float, CultureInfo.InvariantCulture, out double number) ? number : null;
        return candidate => Numeric.Constant(candidate.Value) is { } value
            && (limit ?? (parameter is not null && Input(candidate.Call, parameter) is { } input && Values(input, candidate.Flow) is [var sole] ? Numeric.Constant(sole) : null)) is { } right
                ? comparison is BinaryOperatorKind.Equals ? value.Equals(right) : CompareNumbers(comparison, value, right)
                : null;
    }

    private static Func<Candidate, bool?> TextPattern(string pattern) {
        try {
            Regex regex = new(pattern, RegexOptions.CultureInvariant, TimeSpan.FromSeconds(1));
            return candidate => {
                try {
                    return candidate.Value.ConstantValue is { HasValue: true, Value: string text } ? regex.IsMatch(text) : null;
                } catch (RegexMatchTimeoutException) {
                    return null;
                }
            };
        } catch (ArgumentException) {
            return static _ => null;
        }
    }

    private static IOperation ForwardedCall(IOperation value)
        => value is IAnonymousFunctionOperation { Symbol.Parameters: var parameters, Body: var body } && SingleOperation(body) is IInvocationOperation { Arguments: var arguments } call
            && parameters.Length == arguments.Length && parameters.All(parameter => arguments.Any(argument => IsSame(Variable(SkipConversions(argument.Value)), parameter)))
            ? call
            : value;
}

using System.Collections.Concurrent;
using System.Collections.Immutable;
using System.Globalization;
using System.Text.RegularExpressions;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.CSharp;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class RefusedArgumentRule() : CompilationStartAnalyzer(Descriptors.RefusedArgument) {
    private static readonly ConcurrentDictionary<string, Regex> s_patterns = new(StringComparer.Ordinal);

    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        ILookup<ISymbol, (int Slot, string Name, string[][] Refused, string Effect)> contracts = (
            from row in host.Rows("Arguments")
            where row is [_, _, _, { Length: > 0 }]
            let refused = row[2].Split('|').Select(static choice => choice.Split('&').Select(static condition => condition.Trim()).ToArray()).ToArray()
            from member in host.Members(row[0])
            from slot in member is not ITypeSymbol
                ? ((member as IMethodSymbol ?? (member as IPropertySymbol)?.SetMethod)?.Parameters ?? [])
                    .Where(parameter => string.Equals(parameter.Name, row[1], StringComparison.Ordinal)).Select(static parameter => parameter.Ordinal)
                : [0]
            select (Member: OriginalDeclaration(member), Slot: slot, Name: row[1], Refused: refused, Effect: row[3]))
            .ToLookup(static row => row.Member, static row => (row.Slot, row.Name, row.Refused, row.Effect), SymbolEqualityComparer.Default);
        ImmutableArray<ISymbol> members = [.. contracts.Select(static row => row.Key)];
        IEnumerable<Diagnostic> Find(IOperation operation, OperationAnalysisContext analysis)
            => from member in new[] { operation is IConversionOperation { OperatorMethod: null, Operand.Type: var source } ? source : TargetSymbol(operation) }.OfType<ISymbol>()
               from contract in contracts[OriginalDeclaration(member)]
               from input in Inputs(operation)
               where member is ITypeSymbol
                   ? string.Equals(operation.Type?.ToDisplayString(), contract.Name, StringComparison.Ordinal)
                   : input.Parameter?.Ordinal + (member is IMethodSymbol { ReducedFrom: not null } ? 1 : 0) == contract.Slot
               let flow = host.Flow(operation, analysis.GetControlFlowGraph(), analysis.CancellationToken)
               let values = Values(input.Value, flow)
               where !values.IsEmpty
                   && values.All(value => contract.Refused.Any(choice => choice.All(condition => Holds(condition, (operation, input.Value, value, flow), host) is true)))
               group contract by (Member: member, input.Site, Name: input.Parameter?.Name ?? contract.Name, contract.Effect) into report
               select Diagnostic.Create(
                   Descriptors.RefusedArgument, report.Key.Site.GetLocation(),
                   report.Key.Member is ITypeSymbol ? report.Key.Member.Name : DisplayName(report.Key.Member), report.Key.Site, report.Key.Name, report.Key.Effect);

        return members.IsEmpty ? [] : [
            new AnalyzerAction.MemberReference([.. members.Where(static member => member is not ITypeSymbol)], Find),
            .. members.Any(static member => member is ITypeSymbol)
                ? [new AnalyzerAction.Operation([OperationKind.Conversion], Find)]
                : ImmutableArray<AnalyzerAction>.Empty,
        ];
    }

    // --- [INPUTS]

    private static ImmutableArray<(IParameterSymbol? Parameter, IOperation Value, SyntaxNode Site)> Inputs(IOperation operation)
        => operation switch {
            IConversionOperation { OperatorMethod: null, Operand: var operand } => [(null, operand, operand.Syntax)],
            IPropertyReferenceOperation {
                Property.SetMethod.Parameters: [.., var parameter], Parent: ISimpleAssignmentOperation { Target: var target, Value: var value },
            } when target == operation => [(parameter, value, value.Syntax)],
            _ => [
                .. from argument in operation.ChildOperations.OfType<IArgumentOperation>()
                   select (argument.Parameter, argument.Value, argument.ArgumentKind is ArgumentKind.Explicit ? argument.Value.Syntax : operation.Syntax),
            ],
        };

    private static IOperation? Input(string name, IOperation operation) => Inputs(operation).FirstOrDefault(input => string.Equals(input.Parameter?.Name, name, StringComparison.Ordinal)).Value;

    private static ImmutableArray<IOperation> Values(IOperation input, DataFlow flow)
        => [
            .. flow.ReachingDefinitions(input).Select(value => Iterate(
                value, source => source != input && source.Parent is IConversionOperation { OperatorMethod: null, Type.IsValueType: true } conversion ? conversion : null).Last()),
        ];

    private static IOperation ConversionSource(IOperation value)
        => Iterate(value, static conversion => conversion is IConversionOperation { OperatorMethod: null, Operand: var operand } ? operand : null).Last();

    private static IEnumerable<ITypeSymbol> ConversionTypes(IOperation value, IOperation input)
        => Iterate(value, static source => source.Parent as IConversionOperation).Append(SkipConversions(input)).Select(static source => source.Type).OfType<ITypeSymbol>();

    private static IEnumerable<IOperation> Elements(IOperation collection)
        => collection switch {
            IArrayCreationOperation { Initializer.ElementValues: var elements } => elements,
            ICollectionExpressionOperation { Elements: var elements } => elements,
            IObjectCreationOperation { Initializer.Initializers: var additions }
                => additions.OfType<IInvocationOperation>().Select(static call => Argument(call, 0)).OfType<IOperation>(),
            _ => [],
        };

    // --- [CONDITIONS]

    private static bool? HoldsForEvery(string condition, IOperation input, (IOperation Call, IOperation Input, IOperation Value, DataFlow Flow) candidate, CompilationStart host)
        => Values(input, candidate.Flow) is { IsEmpty: false } values
            ? values.Select(value => Holds(condition, candidate with { Input = input, Value = value }, host)).Aggregate((bool?)true, static (all, holds) => all & holds)
            : null;

    private static bool? Holds(string condition, (IOperation Call, IOperation Input, IOperation Value, DataFlow Flow) candidate, CompilationStart host)
        => condition.StartsWith("!", StringComparison.Ordinal) ? !Holds(condition[1..], candidate, host) : condition.Split([' '], 2) switch {
            ["default"] => candidate.Value is IDefaultValueOperation
                or IObjectCreationOperation { Constructor.IsImplicitlyDeclared: true, Arguments.IsEmpty: true, Initializer: null, Type.IsValueType: true },
            ["literal"] => ConversionSource(candidate.Value) is ILiteralOperation or IUnaryOperation { Operand: ILiteralOperation },
            ["direct"] => candidate.Call is IInvocationOperation { Instance: { } receiver, TargetMethod: var method }
                && candidate.Flow.ReachingDefinitions(receiver) is { IsEmpty: false } owners && owners.All(owner =>
                    owner is IObjectCreationOperation or { Syntax: BaseExpressionSyntax } or { Type.IsSealed: true }
                    && !BaseTypesAndSelf(owner.Type).SelectMany(type => type.GetMembers(method.Name)).Any(member => member.IsOverride
                        && OverriddenMembersAndSelf(member).Any(overridden => IsSame(overridden, method)))),
            ["exact"] => candidate.Value is IObjectCreationOperation or IArrayCreationOperation or ILiteralOperation { ConstantValue: { HasValue: true, Value: not null } }
                || ConversionTypes(candidate.Value, candidate.Input).Any(static type => type is {
                    IsValueType: true, TypeKind: not TypeKind.TypeParameter, OriginalDefinition.SpecialType: not SpecialType.System_Nullable_T,
                }),
            ["static"] => candidate.Value switch {
                IFieldReferenceOperation { Field: { IsStatic: true, IsReadOnly: true } } => true,
                IPropertyReferenceOperation { Property: { IsStatic: true, SetMethod: null } property } => HasBackingField(property),
                _ => false,
            },
            ["matches", var pattern] => candidate.Value.ConstantValue is { HasValue: true, Value: string text }
                ? s_patterns.GetOrAdd(pattern, static expression => new(expression, RegexOptions.CultureInvariant, TimeSpan.FromSeconds(1))).IsMatch(text)
                : null,
            ["from", var source] => Holds(source, candidate with { Value = ConversionSource(candidate.Value) }, host),
            ["on", var owner] => candidate.Value switch {
                IMemberReferenceOperation { Instance: { } instance } => HoldsForEvery(owner, instance, candidate, host),
                IInvocationOperation { Instance: { } instance } => HoldsForEvery(owner, instance, candidate, host),
                IConversionOperation { Operand: var operand } => HoldsForEvery(owner, operand, candidate, host),
                _ => false,
            },
            ["after", var id] => host.Members(id) is { IsEmpty: false } earlier
                ? candidate.Flow.Before(candidate.Call, step => step is IInvocationOperation { Instance: { } instance } call && IsOneOf(call.TargetMethod, earlier)
                    && candidate.Flow.SameOrigin(instance, candidate.Input, static _ => false)) is ( { IsEmpty: false }, false)
                : null,
            ["each", var element] => candidate.Flow.Copies(candidate.Value).Skip(1)
                    .All(copy => copy.Syntax == SkipConversions(candidate.Input).Syntax || ExplicitParent(copy) is IVariableInitializerOperation)
                && (Elements(candidate.Value).Any(item => HoldsForEvery(element, item, candidate, host) is true)
                    || (element is "=null" && candidate.Value is IArrayCreationOperation {
                        Initializer: null, DimensionSizes: [{ ConstantValue: { HasValue: true, Value: int and > 0 } }],
                        Type: IArrayTypeSymbol { ElementType.IsReferenceType: true },
                    })),
            ["with", var rest] => rest.Split([' '], 2) is [var name, var other] && Input(name, candidate.Call) is { } input ? HoldsForEvery(other, input, candidate, host) : null,
            ["=null"] => candidate.Value.ConstantValue is { HasValue: true, Value: var constant } ? constant is null : null,
            ["=true"] => candidate.Value.ConstantValue is { HasValue: true, Value: var constant } ? constant is true : null,
            ["=false"] => candidate.Value.ConstantValue is { HasValue: true, Value: var constant } ? constant is false : null,
            [[('<' or '>' or '=') and var sign, .. var bound]]
                => (sign, bound.StartsWith("=", StringComparison.Ordinal), Numeric.Constant(candidate.Value), Bound(bound.TrimStart('='), candidate)) switch {
                    ('=', _, { } left, { } right) => left.Equals(right),
                    ('<', true, { } left, { } right) => left <= right,
                    ('<', false, { } left, { } right) => left < right,
                    (_, true, { } left, { } right) => left >= right,
                    (_, false, { } left, { } right) => left > right,
                    _ => null,
                },
            [['T', ':', .. var name] id] => (name.EndsWith("[]", StringComparison.Ordinal)
                    ? DocumentationCommentId.GetFirstSymbolForReferenceId(name, host.Compilation) as ITypeSymbol
                    : host.Type(id)) is { } type
                ? ConversionTypes(candidate.Value, candidate.Input).Any(source => BaseTypesAndSelf(source).Concat(source.AllInterfaces).Any(contract => IsSame(contract, type)))
                : null,
            [[_, ':', ..] id] => host.Members(id) is { IsEmpty: false } members
                ? IsOneOf(TargetSymbol(ForwardedCall(candidate.Value)), members)
                    || (candidate.Value.ConstantValue is { HasValue: true, Value: { } constant } && members.OfType<IFieldSymbol>().Any(field =>
                        field.HasConstantValue && Equals(field.ConstantValue, constant) && IsSame(field.Type, candidate.Value.Type)))
                : null,
            _ => null,
        };

    private static IOperation ForwardedCall(IOperation value)
        => value is IAnonymousFunctionOperation { Symbol.Parameters: var parameters, Body: var body } && SingleOperation(body) is IInvocationOperation { Arguments: var arguments } call
            && parameters.Length == arguments.Length && parameters.All(parameter => arguments.Any(argument => IsSame(Variable(SkipConversions(argument.Value)), parameter)))
            ? call
            : value;

    private static double? Bound(string bound, (IOperation Call, IOperation Input, IOperation Value, DataFlow Flow) candidate)
        => double.TryParse(bound, NumberStyles.Float, CultureInfo.InvariantCulture, out double number) ? number
            : Input(bound, candidate.Call) is { } input && Values(input, candidate.Flow) is [var sole] ? Numeric.Constant(sole)
            : null;
}

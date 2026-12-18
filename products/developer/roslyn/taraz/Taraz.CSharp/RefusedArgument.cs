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
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        ILookup<ISymbol, (int Slot, string Name, string[][] Refused, string Effect)> contracts = (
            from row in host.Listed("Arguments", token)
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
        void Find(IOperation found, OperationAnalysisContext analysis) {
            if ((found is IConversionOperation { OperatorMethod: null, Operand.Type: var source } ? source : TargetSymbol(found)) is not { } member
                || !contracts.Contains(OriginalDeclaration(member)) || Inputs(found) is not { IsEmpty: false } inputs) return;

            DataFlow flow = host.Flow(found, analysis.GetControlFlowGraph(), analysis.CancellationToken);
            foreach (Diagnostic finding in
                from contract in contracts[OriginalDeclaration(member)]
                from input in inputs
                where (member is ITypeSymbol
                        ? string.Equals(found.Type?.ToDisplayString(), contract.Name, StringComparison.Ordinal)
                        : input.Parameter?.Ordinal + (member is IMethodSymbol { ReducedFrom: not null } ? 1 : 0) == contract.Slot)
                    && Values(input.Value, flow) is { IsEmpty: false } values
                    && values.All(value => contract.Refused.Any(choice => choice.All(condition => Holds(condition, (found, input.Value, value, flow), host) is true)))
                group input by (input.Site, Name: input.Parameter?.Name ?? contract.Name, contract.Effect) into reports
                select Diagnostic.Create(
                    Descriptors.RefusedArgument, reports.Key.Site.GetLocation(),
                    member is ITypeSymbol ? member.Name : DisplayName(member), reports.Key.Site, reports.Key.Name, reports.Key.Effect))
                analysis.ReportDiagnostic(finding);
        }

        return members.IsEmpty ? [] : [
            new AnalyzerAction.MemberReference([.. members.Where(static member => member is not ITypeSymbol)], Find),
            new AnalyzerAction.Operation(members.Any(static member => member is ITypeSymbol) ? [OperationKind.Conversion] : [], Find),
        ];
    }

    // --- [INPUTS]

    private static ImmutableArray<(IParameterSymbol? Parameter, IOperation Value, SyntaxNode Site)> Inputs(IOperation found)
        => found switch {
            IConversionOperation { OperatorMethod: null, Operand: var converted } => [(null, converted, converted.Syntax)],
            IPropertyReferenceOperation {
                Property.SetMethod.Parameters: [.., var taken], Parent: ISimpleAssignmentOperation { Target: var target, Value: var written },
            } when target == found => [(taken, written, written.Syntax)],
            _ => [
                .. from argument in found.ChildOperations.OfType<IArgumentOperation>()
                   select (argument.Parameter, argument.Value, argument.ArgumentKind is ArgumentKind.Explicit ? argument.Value.Syntax : found.Syntax),
            ],
        };

    private static IOperation? Passed(string name, IOperation found) => Inputs(found).FirstOrDefault(input => string.Equals(input.Parameter?.Name, name, StringComparison.Ordinal)).Value;

    private static ImmutableArray<IOperation> Values(IOperation input, DataFlow flow)
        => [
            .. flow.ReachingDefinitions(input).Select(value => Iterate(
                value, held => held != input && held.Parent is IConversionOperation { OperatorMethod: null, Type.IsValueType: true } converted ? converted : null).Last()),
        ];

    private static IOperation Unconverted(IOperation value) => Iterate(value, static held => held is IConversionOperation { OperatorMethod: null, Operand: var operand } ? operand : null).Last();

    private static IEnumerable<ITypeSymbol> Types(IOperation value, IOperation input)
        => Iterate(value, static held => held.Parent as IConversionOperation).Append(SkipConversions(input)).Select(static held => held.Type).OfType<ITypeSymbol>();

    private static IEnumerable<IOperation> Elements(IOperation made)
        => made switch {
            IArrayCreationOperation { Initializer.ElementValues: var elements } => elements,
            ICollectionExpressionOperation { Elements: var elements } => elements,
            IObjectCreationOperation { Initializer.Initializers: var added }
                => added.OfType<IInvocationOperation>().Select(static call => Argument(call, 0)).OfType<IOperation>(),
            _ => [],
        };

    // --- [CONDITIONS]

    private static bool? Every(string condition, IOperation input, (IOperation Call, IOperation Input, IOperation Value, DataFlow Flow) given, CompilationStart host)
        => Values(input, given.Flow) is { IsEmpty: false } values
            ? values.Select(value => Holds(condition, given with { Input = input, Value = value }, host)).Aggregate((bool?)true, static (all, held) => all & held)
            : null;

    private static bool? Holds(string condition, (IOperation Call, IOperation Input, IOperation Value, DataFlow Flow) given, CompilationStart host)
        => condition.StartsWith("!", StringComparison.Ordinal) ? !Holds(condition[1..], given, host) : condition.Split([' '], 2) switch {
            ["default"] => given.Value is IDefaultValueOperation
                or IObjectCreationOperation { Constructor.IsImplicitlyDeclared: true, Arguments.IsEmpty: true, Initializer: null, Type.IsValueType: true },
            ["literal"] => Unconverted(given.Value) is ILiteralOperation or IUnaryOperation { Operand: ILiteralOperation },
            ["direct"] => given.Call is IInvocationOperation { Instance: { } receiver, TargetMethod: var called }
                && given.Flow.ReachingDefinitions(receiver) is { IsEmpty: false } owners && owners.All(owner =>
                    owner is IObjectCreationOperation or { Syntax: BaseExpressionSyntax } or { Type.IsSealed: true }
                    && !BaseTypesAndSelf(owner.Type).SelectMany(type => type.GetMembers(called.Name)).Any(held => held.IsOverride
                        && OverriddenMembersAndSelf(held).Any(member => IsSame(member, called)))),
            ["exact"] => given.Value is IObjectCreationOperation or IArrayCreationOperation or ILiteralOperation { ConstantValue: { HasValue: true, Value: not null } }
                || Types(given.Value, given.Input).Any(static type => type is {
                    IsValueType: true, TypeKind: not TypeKind.TypeParameter, OriginalDefinition.SpecialType: not SpecialType.System_Nullable_T,
                }),
            ["static"] => given.Value switch {
                IFieldReferenceOperation { Field: { IsStatic: true, IsReadOnly: true } } => true,
                IPropertyReferenceOperation { Property: { IsStatic: true, SetMethod: null } property }
                    => property.ContainingType.GetMembers().OfType<IFieldSymbol>().Any(field => IsSame(field.AssociatedSymbol, property)),
                _ => false,
            },
            ["matches", var pattern] => given.Value.ConstantValue is { HasValue: true, Value: string text }
                ? Regex.IsMatch(text, pattern, RegexOptions.CultureInvariant, TimeSpan.FromSeconds(1))
                : null,
            ["from", var source] => Holds(source, given with { Value = Unconverted(given.Value) }, host),
            ["on", var owner] => given.Value switch {
                IMemberReferenceOperation { Instance: { } instance } => Every(owner, instance, given, host),
                IInvocationOperation { Instance: { } instance } => Every(owner, instance, given, host),
                IConversionOperation { Operand: var operand } => Every(owner, operand, given, host),
                _ => false,
            },
            ["after", var id] => host.Members(id) is { IsEmpty: false } earlier
                ? given.Flow.Before(given.Call, held => held is IInvocationOperation { Instance: { } instance } call && IsOneOf(call.TargetMethod, earlier)
                    && given.Flow.SameOrigin(instance, given.Input, static _ => false)) is ( { IsEmpty: false }, false)
                : null,
            ["each", var element] => given.Flow.Copies(given.Value).Skip(1)
                    .All(copy => copy.Syntax == SkipConversions(given.Input).Syntax || ExplicitParent(copy) is IVariableInitializerOperation)
                && (Elements(given.Value).Any(item => Every(element, item, given, host) is true)
                    || (element is "=null" && given.Value is IArrayCreationOperation {
                        Initializer: null, DimensionSizes: [{ ConstantValue: { HasValue: true, Value: int and > 0 } }],
                        Type: IArrayTypeSymbol { ElementType.IsReferenceType: true },
                    })),
            ["with", var rest] => rest.Split([' '], 2) is [var name, var other] && Passed(name, given.Call) is { } input ? Every(other, input, given, host) : null,
            ["=null"] => given.Value.ConstantValue is { HasValue: true, Value: var held } ? held is null : null,
            ["=true"] => given.Value.ConstantValue is { HasValue: true, Value: var held } ? held is true : null,
            [[('<' or '>' or '=') and var sign, .. var bound]] => (Number(given.Value), Bound(bound.TrimStart('='), given)) is ( { } left, { } right)
                ? (sign, bound.StartsWith("=", StringComparison.Ordinal)) switch {
                    ('=', _) => left.Equals(right),
                    ('<', true) => left <= right,
                    ('<', false) => left < right,
                    (_, true) => left >= right,
                    (_, false) => left > right,
                }
                : null,
            [['T', ':', .. var name] id] => (name.EndsWith("[]", StringComparison.Ordinal)
                    ? DocumentationCommentId.GetFirstSymbolForReferenceId(name, host.Compilation) as ITypeSymbol
                    : host.Type(id)) is { } type
                ? Types(given.Value, given.Input).Any(held => BaseTypesAndSelf(held).Concat(held.AllInterfaces).Any(root => IsSame(root, type)))
                : null,
            [[_, ':', ..] id] => host.Members(id) is { IsEmpty: false } members
                ? IsOneOf(TargetSymbol(Forwarded(given.Value)), members)
                    || (given.Value.ConstantValue is { HasValue: true, Value: { } constant } && members.OfType<IFieldSymbol>().Any(field =>
                        field.HasConstantValue && Equals(field.ConstantValue, constant) && IsSame(field.Type, given.Value.Type)))
                : null,
            _ => null,
        };

    private static IOperation Forwarded(IOperation value)
        => value is IAnonymousFunctionOperation { Symbol.Parameters: var taken, Body: var body } && SingleOperation(body) is IInvocationOperation { Arguments: var passed } call
            && taken.Length == passed.Length && taken.All(parameter => passed.Any(argument => IsSame(Variable(SkipConversions(argument.Value)), parameter)))
            ? call
            : value;

    private static double? Bound(string written, (IOperation Call, IOperation Input, IOperation Value, DataFlow Flow) given)
        => double.TryParse(written, NumberStyles.Float, CultureInfo.InvariantCulture, out double number) ? number
            : Passed(written, given.Call) is { } input && Values(input, given.Flow) is [var sole] ? Number(sole)
            : null;

    private static double? Number(IOperation operation)
        => operation.ConstantValue is { HasValue: true, Value: IConvertible numeric } && numeric is not (string or char or bool)
            ? numeric.ToDouble(CultureInfo.InvariantCulture)
            : null;
}

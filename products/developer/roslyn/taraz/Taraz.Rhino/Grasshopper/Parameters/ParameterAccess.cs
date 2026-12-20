using System.Collections.Concurrent;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.FlowAnalysis;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Rhino.Grasshopper.Parameters;

// --- [MODELS] --------------------------------------------------------------------------

file sealed record Slot(ImmutableArray<ISymbol> Accesses, ITypeSymbol? Item) {
    internal Slot Merge(Slot other)
        => new(Accesses.SequenceEqual(other.Accesses, SymbolEqualityComparer.Default) ? Accesses : [], SymbolEqualityComparer.Default.Equals(Item, other.Item) ? Item : null);
}

file sealed record Layout(ImmutableArray<Slot> Slots, bool Complete = true) {
    internal static readonly Layout s_unknown = new([], Complete: false);

    internal Layout Append(Layout next) => Complete ? new(Slots.AddRange(next.Slots), next.Complete) : this;

    internal Layout Merge(Layout other)
        => new([.. Slots.Zip(other.Slots, static (left, right) => left.Merge(right))], Complete && other.Complete && Slots.Length == other.Slots.Length);
}

// --- [SERVICES] ------------------------------------------------------------------------

file sealed class ParameterLayouts(CompilationStart host, GrasshopperSymbols sdk) {
    private readonly ConcurrentDictionary<IParameterSymbol, Layout> _layouts = new(DeclarationComparer.s_shared);

    private readonly INamedTypeSymbol? _access = host.Type("T:Grasshopper2.Parameters.Access");

    private readonly INamedTypeSymbol? _typedParameter = host.Type("T:Grasshopper2.Parameters.Parameter`1");

    private readonly ImmutableArray<ISymbol> _treeAccess = host.Members("F:Grasshopper2.Parameters.Access.Tree");

    private readonly ImmutableArray<ISymbol> _itemAccess = host.Members("F:Grasshopper2.Parameters.Access.Item");

    private readonly ImmutableArray<ISymbol> _topological = host.Members("O:Grasshopper2.Components.InputAdder.AddTopological");

    private readonly ImmutableArray<ISymbol> _random = host.Members("M:Grasshopper2.Components.InputAdder.AddRandom(System.String)");

    private readonly ImmutableArray<ISymbol> _fluentSetters = host.Members("O:Grasshopper2.Parameters.Parameter`1.Set");

    private readonly ImmutableArray<ISymbol> _accessOverrides = host.Members("O:Grasshopper2.Parameters.AbstractParameter.OverrideAccess");

    internal Slot? At(IMethodSymbol process, ImmutableArray<ISymbol> declarations, int index, CancellationToken token)
        => BaseTypesAndSelf(process.ContainingType).SelectMany(type => declarations.SelectMany(declaration => type.GetMembers(declaration.Name))).OfType<IMethodSymbol>()
            .FirstOrDefault(method => OverriddenMembersAndSelf(method).Any(overridden => IsOneOf(overridden, declarations))) is { Parameters: [var adder] }
                ? Compute(adder.OriginalDefinition, [], token).Slots.ElementAtOrDefault(index) : null;

    private Layout Compute(IParameterSymbol adder, ImmutableArray<ISymbol> callers, CancellationToken token)
        => _layouts.TryGetValue(adder, out Layout? cached) ? cached
            : !IsOneOf(adder, callers) && adder.ContainingSymbol.DeclaringSyntaxReferences.FirstOrDefault()?.GetSyntax(token) is { } syntax
                && host.Operation(syntax, token) is IMethodBodyOperation { Parent: null } body
                    ? _layouts.GetOrAdd(adder, parameter => Read(parameter, body, callers.Add(parameter), token)) : Layout.s_unknown;

    private Layout Read(IParameterSymbol adder, IMethodBodyOperation body, ImmutableArray<ISymbol> callers, CancellationToken token) {
        DataFlow flow = host.Flow(body, ControlFlowGraph.Create(body, token), token);
        ITypeSymbol? regular = sdk.RegularAdders.OfType<IPropertySymbol>().FirstOrDefault(property => IsSame(property.ContainingType, adder.Type))?.Type;
        bool IsAdder(ITypeSymbol? type) => IsSame(type, adder.Type) || IsSame(type, regular);
        ImmutableArray<IOperation> operations = [.. body.Descendants()];
        ILookup<IOperation, IOperation> steps = (
            from value in operations
            where IsAdder(value.Type)
            let user = ExplicitParent(value)
            where user is not (IVariableInitializerOperation or IPropertyReferenceOperation)
            select (Operation: (user is IArgumentOperation { Parent: { } call } ? call : user) ?? value, Value: value))
            .ToLookup(static row => row.Operation, static row => row.Value);
        ILookup<SyntaxNode, IOperation> overrides = (
            from operation in operations
            from write in Overrides(operation)
            from origin in write.Parameter is IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ImplicitReceiver }
                ? Iterate(operation.Parent, static ancestor => ancestor.Parent).Where(static ancestor => ancestor is IObjectCreationOperation).Take(1)
                : Origins(write.Parameter)
            select (origin.Syntax, write.Value)).ToLookup(static row => row.Syntax, static row => row.Value);

        ImmutableArray<IOperation> ordered = [.. steps.Select(static step => step.Key).OrderBy(static step => step.Syntax.Span.End)];
        return ordered.Any(static step => ContainingBody(step) != Root(step)) ? Layout.s_unknown
            : Before(body, ordered.Aggregate(ImmutableDictionary<IOperation, Layout>.Empty, (earlier, step) => earlier.Add(step, Before(step, earlier).Append(Added(step)))));

        Layout Before(IOperation site, ImmutableDictionary<IOperation, Layout> earlier) {
            (ImmutableArray<IOperation> preceding, bool entered) = flow.Before(site, steps.Contains);
            return preceding.Select(step => earlier.GetValueOrDefault(step) ?? Layout.s_unknown).Concat(entered ? [new Layout([])] : [])
                .DefaultIfEmpty(Layout.s_unknown).Aggregate(static (left, right) => left.Merge(right));
        }

        ImmutableArray<IOperation> Origins(IOperation value)
            => flow.ReachingDefinitions(value, step => step is IInvocationOperation { Instance: { } parameter, TargetMethod: var method } && IsOneOf(method, _fluentSetters) ? parameter : null);

        IEnumerable<(IOperation Parameter, IOperation Value)> Overrides(IOperation operation)
            => operation switch {
                ISimpleAssignmentOperation { Target: IPropertyReferenceOperation { Instance: { } owner, Property: var property }, Value: var value }
                    when IsOneOf(property, sdk.AccessVariability) => [(owner, value)],
                IInvocationOperation { Instance: { } owner, TargetMethod: var method } when IsOneOf(method, _accessOverrides) => [(owner, operation)],
                _ => [],
            };

        Layout Added(IOperation operation)
            => operation switch {
                _ when !steps[operation].All(value => flow.ReachingDefinitions(
                        value, step => step is IPropertyReferenceOperation { Instance: { } owner, Property: var property } && IsOneOf(property, sdk.RegularAdders) ? owner : null)
                    is { IsEmpty: false } origins && origins.All(origin => IsSame(Variable(origin), adder))) => Layout.s_unknown,
                IInvocationOperation { TargetMethod: { MethodKind: MethodKind.Ordinary, IsStatic: false } method } call when IsAdder(method.ContainingType) => new([Parameter(call)]),
                IInvocationOperation { IsVirtual: false, Arguments: var arguments }
                    when arguments.RemoveAll(argument => !IsAdder(argument.Value.Type)) is [{ Parameter.OriginalDefinition: { } forwarded }] => Compute(forwarded, callers, token),
                _ => Layout.s_unknown,
            };

        Slot Parameter(IInvocationOperation call) {
            IOperation? argument = call.Arguments.FirstOrDefault(input => IsSame(input.Parameter?.Type, sdk.Parameter))?.Value;
            ImmutableArray<IOperation> parameters = argument is null ? [] : Origins(argument);
            ImmutableArray<IArgumentOperation> inputs = parameters is [IObjectCreationOperation creation] && InAssemblyOf(creation.Constructor, sdk.Parameter) ? creation.Arguments : call.Arguments;
            ImmutableArray<ISymbol> declared = IsOneOf(call.TargetMethod, _topological) ? _treeAccess : IsOneOf(call.TargetMethod, _random) ? _itemAccess
                : inputs.FirstOrDefault(input => IsSame(input.Parameter?.Type, _access))?.Value.ConstantValue is { HasValue: true, Value: { } constant }
                    ? [.. sdk.Accesses.Select(static row => row.Access).Where(access => Equals(access.ConstantValue, constant))] : [];
            ImmutableArray<ISymbol> accesses = parameters.Prepend(call).SelectMany(parameter => overrides[parameter.Syntax]).ToImmutableArray() switch {
                [] => declared,
                [{ ConstantValue: { HasValue: true, Value: { } value } }] when sdk.Variations.TryGetValue(value, out ImmutableArray<ISymbol> options) => options.IsEmpty ? declared : options,
                _ => [],
            };
            ITypeSymbol? type = parameters is [var source] ? source.Type : argument is null ? call.Type : SkipConversions(argument).Type;
            return new(accesses, BaseTypesAndSelf(type).OfType<INamedTypeSymbol>().FirstOrDefault(parameter => IsSame(parameter, _typedParameter))?.TypeArguments[0]);
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class MismatchedAccessRule() : CompilationStartAnalyzer(Descriptors.MismatchedAccess, Descriptors.MismatchedItem) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        GrasshopperSymbols sdk = host.Table(static start => new GrasshopperSymbols(start));
        ParameterLayouts layouts = new(host, sdk);
        ImmutableArray<IMethodSymbol> items = GetMethods(sdk.DataAccess, "GetItem");
        ImmutableArray<IMethodSymbol> plane = GetMethods(sdk.DataAccess, "GetPointsInPlane");
        ImmutableArray<ISymbol> levels = host.Members("F:Grasshopper2.Parameters.Access.Item", "F:Grasshopper2.Parameters.Access.Twig");
        return sdk.DataAccess is null ? [] : [Rule(input: true), Rule(input: false)];

        AnalyzerAction Rule(bool input) {
            string direction = input ? "Inputs" : "Outputs";
            ImmutableArray<ISymbol> declarations = host.Members($"O:Grasshopper2.Components.Component.Add{direction}", $"O:Grasshopper2.Components.ModularComponent.Add{direction}");
            ImmutableArray<IMethodSymbol> tests = GetMethods(sdk.DataAccess, input ? "AccessIn" : "AccessOut");
            ImmutableArray<(IFieldSymbol Access, ImmutableArray<IMethodSymbol> Methods)> rows = [.. sdk.Accesses.Select(row => (row.Access, input ? row.Reads : row.Writes))];
            ILookup<ISymbol, (IFieldSymbol Access, int Ordinal)> contracts = (
                from row in rows
                from method in row.Methods.Where(static method => method.Parameters is [{ Type.SpecialType: SpecialType.System_Int32 }, ..])
                    .Concat(input && IsOneOf(row.Access, levels) ? plane : [])
                select (Member: OriginalDeclaration(method), row.Access, Ordinal: IsOneOf(method, plane) ? levels.IndexOf(row.Access, 0, SymbolEqualityComparer.Default) : 0))
                .ToLookup(static row => row.Member, static row => (row.Access, row.Ordinal), DeclarationComparer.s_shared);
            return new AnalyzerAction.MemberReference([.. contracts.Select(static group => group.Key)], (operation, analysis)
                => operation is IInvocationOperation { Instance: { } receiver } call && analysis.ContainingSymbol is IMethodSymbol { Parameters: [var data, ..] } method
                    && OverriddenMembersAndSelf(method).Any(member => IsOneOf(member, sdk.Processes) || IsSame(member, sdk.BatchProcess))
                    && OverriddenOrImplementedMembers(call.TargetMethod).FirstOrDefault(contracts.Contains) is { } member
                    && host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow && flow.ReachingDefinitions(receiver) is { IsEmpty: false } origins
                    && (IsSame(data.Type, sdk.DataAccess) ? origins.All(origin => IsSame(Variable(origin), data))
                        : data.Type is IArrayTypeSymbol array && IsSame(array.ElementType, sdk.DataAccess) && origins.All(origin => FromBatch(origin, data, flow)))
                    ? contracts[member].GroupBy(static contract => contract.Ordinal, static contract => contract.Access)
                        .SelectMany(slot => Argument(call, slot.Key)?.ConstantValue.Value is int and >= 0 and var index
                            ? Mismatch(call, method, index, slot, flow, analysis.CancellationToken) : [])
                    : []);

            IEnumerable<Diagnostic> Mismatch(IInvocationOperation call, IMethodSymbol process, int index, IEnumerable<IFieldSymbol> accepted, DataFlow flow, CancellationToken cancellation)
                => layouts.At(process, declarations, index, cancellation) switch {
                    { } slot when slot.Accesses.OfType<IFieldSymbol>().FirstOrDefault(access => !accepted.Contains(access, SymbolEqualityComparer.Default)
                        && !flow.Guarded(call, (condition, outcome) => Excludes(condition, outcome, access, call, index, tests, flow))) is { } required
                        && (slot.Accesses.Length is 1 ? rows.First(row => IsSame(row.Access, required)).Methods.FirstOrDefault() : tests.FirstOrDefault()) is { } preferred
                        => [Diagnostic.Create(Descriptors.MismatchedAccess, NameLocation(call), call.TargetMethod.Name, index, required.Name, preferred.Name)],
                    { Item: { } item } when IsOneOf(call.TargetMethod, items) && call.TargetMethod.TypeArguments is [var type] && !CanRead(item, type)
                        => [Diagnostic.Create(Descriptors.MismatchedItem, NameLocation(call), type.ToDisplayString(s_displayFormat), index, item.ToDisplayString(s_displayFormat))],
                    _ => [],
                };
        }

        bool CanRead(ITypeSymbol item, ITypeSymbol type)
            => !Closed(item) || !Closed(type) || (Unwrap(item).SpecialType is SpecialType.System_Int32 && type is INamedTypeSymbol { EnumUnderlyingType.SpecialType: SpecialType.System_Int32 })
                || host.Compilation.ClassifyConversion(Unwrap(item), Unwrap(type)) is { IsIdentity: true } or { IsReference: true } or { IsBoxing: true } or { IsUnboxing: true };
    }

    private static bool FromBatch(IOperation value, IParameterSymbol data, DataFlow flow)
        => (value switch {
            IArrayElementReferenceOperation { ArrayReference: var array, Indices: [{ ConstantValue.Value: int and >= 0 }] } => array,
            IVariableDeclaratorOperation { Parent: IForEachLoopOperation { Collection: var batch } } => batch,
            _ => null,
        }) is { } source && flow.ReachingDefinitions(source) is [var origin] && IsSame(Variable(origin), data)
        && References(source, data).SelectMany(flow.Copies).All(static copy => ExplicitParent(copy) switch {
            IArrayElementReferenceOperation element when element.ArrayReference == copy => !IsWrite(element),
            IForEachLoopOperation loop when loop.Collection == copy => true,
            IVariableInitializerOperation { Parent: IVariableDeclaratorOperation { Symbol.RefKind: RefKind.None } } => true,
            _ => false,
        });

    private static bool Excludes(IOperation condition, bool outcome, IFieldSymbol access, IInvocationOperation call, int index, ImmutableArray<IMethodSymbol> tests, DataFlow flow) {
        bool Matches(IOperation test, IOperation constant, bool equal)
            => constant.ConstantValue is { HasValue: true, Value: { } value } && Equals(value, access.ConstantValue) != equal
            && flow.ReachingDefinitions(test) is { IsEmpty: false } origins && origins.All(origin => origin is IInvocationOperation inspection && IsOneOf(inspection.TargetMethod, tests)
                && Argument(inspection, 0)?.ConstantValue.Value is int slot && slot == index && SameIteration(inspection.Instance, call.Instance, flow));
        return condition switch {
            IBinaryOperation { OperatorMethod: null, OperatorKind: (BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals) and var kind, LeftOperand: var left, RightOperand: var right }
                => Matches(left, right, outcome == (kind is BinaryOperatorKind.Equals)) || Matches(right, left, outcome == (kind is BinaryOperatorKind.Equals)),
            IConstantPatternOperation pattern when MatchedValue(pattern) is { } test => Matches(test, pattern.Value, outcome),
            _ => false,
        };
    }

    private static bool SameIteration(IOperation? first, IOperation? second, DataFlow flow)
        => flow.SameOrigin(first, second, static _ => false)
        || (first is not null && second is not null
            && flow.ReachingDefinitions(first) is [IArrayElementReferenceOperation { ArrayReference: var left, Indices: [{ ConstantValue.Value: int leftIndex }] }]
            && flow.ReachingDefinitions(second) is [IArrayElementReferenceOperation { ArrayReference: var right, Indices: [{ ConstantValue.Value: int rightIndex }] }]
            && leftIndex == rightIndex && flow.SameOrigin(left, right, static _ => false));

    private static ITypeSymbol Unwrap(ITypeSymbol type)
        => type is INamedTypeSymbol { OriginalDefinition.SpecialType: SpecialType.System_Nullable_T, TypeArguments: [var value] } ? value : type;

    private static bool Closed(ITypeSymbol type)
        => type switch {
            INamedTypeSymbol { TypeKind: not (TypeKind.Error or TypeKind.Dynamic), IsUnboundGenericType: false } named
                => named.TypeArguments.All(Closed) && (named.ContainingType is null || Closed(named.ContainingType)),
            IArrayTypeSymbol array => Closed(array.ElementType),
            _ => false,
        };
}

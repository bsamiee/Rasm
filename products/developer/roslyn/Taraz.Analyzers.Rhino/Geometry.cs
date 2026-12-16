using System.Collections.Immutable;
using System.Globalization;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers.Rhino;

// --- [COMPOSITION] ---------------------------------------------------------------------

public sealed class SingleFailureCodeRule() : RuleSource(Descriptors.s_singleFailureCode) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        RhinoSdk sdk = host.Table(static held => new RhinoSdk(held));
        return sdk.Collapses.IsEmpty ? [] : [
            new Rule.Operation([OperationKind.Binary, OperationKind.IsPattern], (operation, analysis) => {
                if (Comparison(operation) is ({ } tested, { } code, var equality) && operation.SemanticModel is { } model
                    && host.Flow(operation, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                    && flow.Origins(tested) is [IInvocationOperation call, ..] origins
                    && origins.All(origin => origin is IInvocationOperation candidate && Among(candidate.TargetMethod, sdk.Collapses))
                    && !CoversBoth(flow, operation, code, equality, origins))
                    analysis.ReportDiagnostic(Descriptors.s_singleFailureCode.With(
                        operation.Syntax.GetLocation(), model,
                        [equality ? Edits.Replace(operation.Syntax, $"{tested} < 0") : Edits.Replace(operation.Syntax, $"{tested} >= 0")],
                        analysis.CancellationToken, call.TargetMethod.Name, code.Syntax));
            }),
        ];
    }

    private static IOperation? Code(IOperation value) => Stripped(value) is { ConstantValue: { HasValue: true, Value: -1 or -2 } } code ? code : null;

    private static (IOperation? Tested, IOperation? Code, bool Equality) Comparison(IOperation operation)
        => Stripped(operation) switch {
            IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals, LeftOperand: var left, RightOperand: var right } comparison
                => Code(right) is { } negative
                    ? (left, negative, comparison.OperatorKind is BinaryOperatorKind.Equals)
                    : (right, Code(left), comparison.OperatorKind is BinaryOperatorKind.Equals),
            IIsPatternOperation { Value: var tested, Pattern: INegatedPatternOperation { Pattern: IConstantPatternOperation { Value: var constant } } } => (tested, Code(constant), false),
            IIsPatternOperation { Value: var tested, Pattern: IConstantPatternOperation { Value: var constant } } => (tested, Code(constant), true),
            _ => default,
        };

    private static bool CoversBoth(Flow flow, IOperation operation, IOperation code, bool equality, ImmutableArray<IOperation> origins)
        => Consumer(operation) is IBinaryOperation joined
        && (joined.OperatorKind, equality) is (BinaryOperatorKind.ConditionalOr, true) or (BinaryOperatorKind.ConditionalAnd, false)
        && Comparison(Stripped(joined.LeftOperand) == operation ? joined.RightOperand : joined.LeftOperand) is ( { } other, { } second, var alsoEqual)
        && equality == alsoEqual && !Equals(code.ConstantValue.Value, second.ConstantValue.Value)
        && flow.Origins(other).SequenceEqual(origins);
}

public sealed class UnsetSentinelRule() : RuleSource(Descriptors.s_unsetSentinel) {
    private const string Fallback = "a fallback";

    private const string Equality = "an equality test";

    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        RhinoSdk sdk = host.Table(static held => new RhinoSdk(held));
        Sentinels sentinels = host.Table(static held => new Sentinels(held));

        (string Use, bool Validated)? Use(IOperation? consumer, IOperation reference)
            => consumer switch {
                IParameterInitializerOperation => ("a parameter default", false),
                IArgumentOperation { Parent: IInvocationOperation { TargetMethod: var method } } when Among(method, sentinels.Defaults) => (Fallback, false),
                ICoalesceOperation { WhenNull: var fallback } when Stripped(fallback) == Stripped(reference) => (Fallback, false),
                IConditionalOperation { Type: not null } or ISwitchExpressionArmOperation => (Fallback, false),
                IConstantPatternOperation or IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals } => (Equality, true),
                IArgumentOperation { Parent: IInvocationOperation { TargetMethod: var method } } when Fulfills(method, contract => Among(contract, sentinels.Equalities)) => (Equality, true),
                IInvocationOperation { TargetMethod: var method } when Fulfills(method, contract => Among(contract, sentinels.Equalities)) => (Equality, true),
                _ => null,
            };

        bool Encoded(IOperation sentinel, ISymbol owner)
            => Chain(sentinel, value => Consumer(value) switch {
                IConditionalOperation { Type: not null } conditional => conditional,
                ICoalesceOperation coalesce => coalesce,
                ISwitchExpressionArmOperation { Parent: ISwitchExpressionOperation choices } => choices,
                IArgumentOperation { Parent: IInvocationOperation call } when Among(call.TargetMethod, sentinels.Defaults) => call,
                _ => null,
            }).Last() is var supplied
            && (supplied, Consumer(supplied)) switch {
                (IInvocationOperation { Instance: IParameterReferenceOperation receiver }, IReturnOperation) when Among(Target(supplied), sentinels.Defaults)
                    && owner is IMethodSymbol { Parameters: [var input], ReturnType: var output }
                    => Same(receiver.Parameter, input) && Same(output, sentinel.Type),
                _ when sentinel.Type?.SpecialType is not SpecialType.System_Int32 => false,
                (_, IArgumentOperation { Parameter.Type.SpecialType: SpecialType.System_Int32, Parent: IInvocationOperation called }) => Among(called.TargetMethod, sentinels.Progress),
                (_, ISimpleAssignmentOperation { Target: IPropertyReferenceOperation target }) => Among(target.Property, sentinels.Sections),
                _ => false,
            };

        return sdk.Unsets.IsEmpty ? [] : [
            new Rule.Operation([OperationKind.FieldReference, OperationKind.PropertyReference, OperationKind.LocalReference], (reference, analysis) => {
                if (Consumer(reference) is var consumer && Use(consumer, reference) is var (use, validated)
                    && reference switch {
                        IMemberReferenceOperation { Member: var member } when Among(member, sdk.Unsets) => member,
                        ILocalReferenceOperation { IsDeclaration: false } local
                            when host.Flow(local, analysis.GetControlFlowGraph(), analysis.CancellationToken).Origins(local) is [IMemberReferenceOperation { Member: var member }] && Among(member, sdk.Unsets)
                            => member,
                        _ => null,
                    } is { } sentinel
                    && (!validated || Among(sentinel, sentinels.Validated)) && !Encoded(reference, analysis.ContainingSymbol))
                    analysis.ReportDiagnostic(Diagnostic.Create(
                        Descriptors.s_unsetSentinel, reference.Syntax.GetLocation(),
                        (consumer is IConstantPatternOperation ? Ancestor<IIsPatternOperation>(consumer, static _ => true) : null)?.Syntax ?? consumer?.Syntax ?? reference.Syntax,
                        Label(sentinel), use));
            }),
            new Rule.Call(sentinels.Tests, (found, analysis) => {
                if (found is IInvocationOperation { Arguments: [{ Value: var tested }] } call
                    && host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken).Origins(tested).Select(Target).FirstOrDefault(member => Among(member, sdk.UnsetResults)) is { } missing)
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_unsetSentinel, call.Syntax.GetLocation(), call.Syntax, Label(missing), "an ordinary number"));
            }),
        ];
    }

    // --- [TABLES]

    private sealed record Sentinels(Host Host) {
        private readonly RhinoSdk _sdk = Host.Table(static held => new RhinoSdk(held));

        internal ImmutableArray<ISymbol> Validated
            => field.IsDefault
                ? field = [
                    .. _sdk.Unsets.Where(static member => member is IFieldSymbol { Type.SpecialType: SpecialType.System_Double or SpecialType.System_Single }
                        || member.ContainingType.GetMembers("IsValid").Concat(member.ContainingType.GetMembers("IsUnset")).Any(static check => check switch {
                            IPropertySymbol { IsStatic: false, Type.SpecialType: SpecialType.System_Boolean } => true,
                            IMethodSymbol { IsStatic: false, Parameters.IsEmpty: true, ReturnType.SpecialType: SpecialType.System_Boolean } => true,
                            _ => false,
                        })),
                ]
                : field;

        internal ImmutableArray<ISymbol> Defaults { get; } = Host.Members("O:LanguageExt.Option`1.IfNone");

        internal ImmutableArray<IMethodSymbol> Equalities { get; } = [
            .. Members(Host.Compilation.GetSpecialType(SpecialType.System_Object), nameof(Equals)),
            .. Members(Host.Type(typeof(IEquatable<>)), nameof(IEquatable<>.Equals)),
            .. Members(Host.Type(typeof(IEqualityComparer<>)), nameof(IEqualityComparer<>.Equals)),
        ];

        internal ImmutableArray<IPropertySymbol> Sections => [.. _sdk.UnsetInputs.OfType<IPropertySymbol>()];

        internal ImmutableArray<IMethodSymbol> Progress => [.. _sdk.UnsetInputs.OfType<IMethodSymbol>()];

        internal ImmutableArray<ISymbol> Tests { get; } = [
            .. Members(Host.Compilation.GetSpecialType(SpecialType.System_Double), nameof(double.IsNaN), nameof(double.IsInfinity), "IsFinite")
                .Where(static method => method.Parameters is [{ Type.SpecialType: SpecialType.System_Double }]),
        ];
    }
}

public sealed class UntestedResultRule() : RuleSource(Descriptors.s_untestedResult) {
    private const string Absent = "null";

    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        RhinoSdk sdk = host.Table(static held => new RhinoSdk(held));
        ImmutableArray<(ImmutableArray<ISymbol> Members, string Failure, Func<IInvocationOperation, IOperation?> Use)> direct = [
            (sdk.EmptyResults, "an empty array", static call => Consumer(call) is IArrayElementReferenceOperation { ArrayReference: var array } element && Stripped(array) == call ? element : null),
            (sdk.MissingIndexes, "-1", static call => Consumer(call) switch {
                IArrayElementReferenceOperation element when element.Indices.Any(index => Stripped(index) == call) => element,
                IArgumentOperation { Parent: IPropertyReferenceOperation { Property.IsIndexer: true } indexer } => indexer,
                _ => null,
            }),
        ];
        return [
            new Rule.Call([.. sdk.NullResults], (found, analysis) => {
                if (found is IInvocationOperation { TargetMethod.ReturnNullableAnnotation: not NullableAnnotation.NotAnnotated and var annotation } call)
                    foreach (IOperation use in Unguarded(() => host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken), call)
                        .Where(use => annotation is NullableAnnotation.None || Possible(use, analysis.CancellationToken)))
                        analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_untestedResult, use.Syntax.GetLocation(), Label(call.TargetMethod), use.Syntax, Absent));
            }),
            new Rule.Call([.. direct.SelectMany(static row => row.Members)], (found, analysis) => {
                if (found is IInvocationOperation call && direct.FirstOrDefault(row => Among(call.TargetMethod, row.Members)) is { Use: { } use, Failure: var failure } && use(call) is { } read)
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_untestedResult, read.Syntax.GetLocation(), Label(call.TargetMethod), read.Syntax, failure));
            }),
        ];
    }

    private static bool Possible(IOperation use, CancellationToken token)
        => (use switch {
            IMemberReferenceOperation { Instance: { } instance } => instance,
            IInvocationOperation { Instance: { } instance } => instance,
            IArrayElementReferenceOperation { ArrayReference: var array } => array,
            var held => held,
        }) is { SemanticModel: { } model, Syntax: var value } && model.GetTypeInfo(value, token).Nullability.FlowState is not NullableFlowState.NotNull;

    private static IEnumerable<IOperation> Unguarded(Func<Flow> flow, IInvocationOperation call)
        => Consumer(call) switch {
            IVariableInitializerOperation { Parent: IVariableDeclaratorOperation declarator } => Untested(flow(), declarator),
            ISimpleAssignmentOperation { Target: ILocalReferenceOperation } assignment => Untested(flow(), assignment),
            _ => Dereferences(call),
        };

    private static IEnumerable<IOperation> Untested(Flow flow, IOperation write)
        => from variable in Assigned(write).Take(count: 1)
           from read in flow.Reads(write)
           from use in Dereferences(read)
           where !flow.Guarded(read, (condition, outcome) => Tests(condition, outcome, variable))
           select use;

    private static IEnumerable<IOperation> Dereferences(IOperation value)
        => Consumer(value) switch {
            IMemberReferenceOperation { Instance: { } instance } member when Stripped(instance) == value => [member],
            IInvocationOperation { Instance: { } instance } call when Stripped(instance) == value => [call],
            IArrayElementReferenceOperation { ArrayReference: var array } element when Stripped(array) == value => [element],
            IForEachLoopOperation { Collection: var collection } when Stripped(collection) == value => [collection],
            _ => [],
        };

    private static bool Tests(IOperation condition, bool outcome, ISymbol variable)
        => Stripped(condition) switch {
            IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals, LeftOperand: var left, RightOperand: var right } comparison
                => outcome == (comparison.OperatorKind is BinaryOperatorKind.NotEquals)
                && ((Null(left) && Same(Variable(Stripped(right)), variable)) || (Null(right) && Same(Variable(Stripped(left)), variable))),
            IIsPatternOperation { Value: var tested, Pattern: var pattern } => Same(Variable(Stripped(tested)), variable) && outcome != Matches(pattern),
            _ => false,
        };

    private static bool Matches(IPatternOperation pattern)
        => pattern switch {
            IConstantPatternOperation { Value: var value } => Null(value),
            IDiscardPatternOperation => true,
            IDeclarationPatternOperation { MatchesNull: var matches } => matches,
            INegatedPatternOperation { Pattern: var negated } => !Matches(negated),
            IBinaryPatternOperation { OperatorKind: BinaryOperatorKind.Or, LeftPattern: var left, RightPattern: var right } => Matches(left) || Matches(right),
            IBinaryPatternOperation { LeftPattern: var left, RightPattern: var right } => Matches(left) && Matches(right),
            _ => false,
        };
}

public sealed class IgnoredArgumentRule() : RuleSource(Descriptors.s_ignoredArgument) {
    private const string Serial = "threaded: false";

    private const string Legacy = "UseLegacySweeper = true";


    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        RhinoSdk sdk = host.Table(static held => new RhinoSdk(held));
        ImmutableArray<ISymbol> none = host.Members($"P:{typeof(CancellationToken).FullName}.{nameof(CancellationToken.None)}");
        INamedTypeSymbol? parameters = sdk.ReductionObservers.FirstOrDefault()?.ContainingType;
        ImmutableArray<IParameterSymbol> rails = [
            .. from method in sdk.RailSweeps.OfType<IMethodSymbol>()
               from bare in sdk.RailSweeps.OfType<IMethodSymbol>()
               where string.Equals(bare.Name, method.Name, StringComparison.Ordinal) && bare.Parameters.Length < method.Parameters.Length
                   && Same(bare.Parameters[2].Type, method.Parameters[2].Type)
               from parameter in method.Parameters
               where !bare.Parameters.Any(kept => string.Equals(kept.Name, parameter.Name, StringComparison.Ordinal))
               select parameter,
        ];

        bool Given(IOperation value)
            => Stripped(value) is not (IDefaultValueOperation or { ConstantValue: { HasValue: true, Value: null } })
            && !(Stripped(value) is IPropertyReferenceOperation { Property: var property } && Among(property, none));

        IEnumerable<IOperation> Observed(Flow flow, IInvocationOperation call)
            => call.Arguments.Where(argument => sdk.ReductionObservers.OfType<IPropertySymbol>().Any(observer => Same(observer.Type, argument.Parameter?.Type)) && Given(argument.Value))
                .Select(static argument => argument.Value)
                .Concat(
                    from argument in call.Arguments
                    where Same(argument.Parameter?.Type, parameters)
                    from creation in flow.Origins(argument.Value).OfType<IObjectCreationOperation>()
                    from assignment in Root(call).Descendants().OfType<ISimpleAssignmentOperation>()
                    where assignment.Target is IPropertyReferenceOperation { Property: var property } && Among(property, sdk.ReductionObservers)
                        && Given(assignment.Value) && flow.Sets(assignment, creation)
                    select assignment.Target);

        bool Classic(Flow flow, IInvocationOperation call, IObjectCreationOperation creation)
            => Root(call).Descendants().OfType<ISimpleAssignmentOperation>().Any(assignment =>
                assignment.Target is IPropertyReferenceOperation { Property: var property } && Among(property, sdk.LegacySweeper)
                && assignment.Value.ConstantValue is not { HasValue: true, Value: false } && flow.Sets(assignment, creation));

        return [
            new Rule.Call(sdk.Reductions, (found, analysis) => {
                if (found is IInvocationOperation { TargetMethod.Parameters: [.., { Type.SpecialType: SpecialType.System_Boolean } threaded] } call
                    && Argument(call, threaded.Ordinal) is { ConstantValue: not { HasValue: true, Value: false } }
                    && Observed(host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken), call).FirstOrDefault() is { } observer)
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_ignoredArgument, call.Syntax.GetLocation(), Label(call.TargetMethod), observer.Syntax, Serial));
            }),
            new Rule.Call(sdk.RailSweeps, (found, analysis) => {
                if (found is IInvocationOperation { Instance: { } sweeper } call
                    && call.Arguments.FirstOrDefault(argument => Among(argument.Parameter, rails)) is { } rail
                    && host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow && flow.Origins(sweeper) is [IObjectCreationOperation creation]
                    && !Classic(flow, call, creation))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_ignoredArgument, call.Syntax.GetLocation(), Label(call.TargetMethod), rail.Syntax, Legacy));
            }),
            new Rule.Call([.. sdk.Requested.SelectMany(static row => row.Outputs)], (found, analysis) => {
                if (found is IPropertyReferenceOperation { Instance: { } options, Property: var output } read && !Written(read)
                    && sdk.Requested.FirstOrDefault(row => Among(output, row.Outputs)).Requests is { IsDefaultOrEmpty: false } requests
                    && host.Flow(read, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow && flow.Origins(options) is [IObjectCreationOperation creation]
                    && !Root(read).Descendants().OfType<ISimpleAssignmentOperation>().Any(assignment =>
                        assignment.Target is IPropertyReferenceOperation { Property: var flag } && Among(flag, requests)
                        && assignment.Value.ConstantValue is not { HasValue: true, Value: false } && flow.Sets(assignment, creation)))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_ignoredArgument, read.Syntax.GetLocation(), creation.Syntax, read.Syntax, $"{requests[0].Name} = true"));
            }),
        ];
    }
}

public sealed class LiteralToleranceRule() : RuleSource(Descriptors.s_literalTolerance) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        Tolerances tolerances = host.Table(static held => new Tolerances(held));
        return tolerances.Members.IsEmpty ? [] : [
            new Rule.Call(tolerances.Members, (found, analysis) => {
                foreach (Diagnostic finding in
                    from argument in found switch {
                        IInvocationOperation call => call.Arguments,
                        IObjectCreationOperation creation => creation.Arguments,
                        _ => [],
                    }
                    where argument is { ArgumentKind: ArgumentKind.Explicit, Value.ConstantValue: { HasValue: true, Value: double and not 0d } }
                        && argument.Parameter is { } parameter && tolerances.Sdk.Tolerance(parameter)
                    from literal in Literals(argument.Value)
                    from holder in tolerances.Holders(found, analysis.ContainingSymbol).Take(count: 1)
                    select Diagnostic.Create(Descriptors.s_literalTolerance, literal.Syntax.GetLocation(), literal.Syntax, argument.Parameter?.Name, holder))
                    analysis.ReportDiagnostic(finding);
            }),
        ];
    }

    private static IEnumerable<IOperation> Literals(IOperation value)
        => Stripped(value) switch {
            ILiteralOperation literal => [literal],
            IUnaryOperation { OperatorKind: UnaryOperatorKind.Minus, Operand: var operand } negated when Stripped(operand) is ILiteralOperation => [negated],
            _ => [],
        };

    // --- [TABLES]

    private sealed record Tolerances(Host Host) {
        internal RhinoSdk Sdk { get; } = Host.Table(static held => new RhinoSdk(held));

        internal INamedTypeSymbol? Access { get; } = Host.Table(static held => new GrasshopperSdk(held)).DataAccess;

        internal ImmutableArray<ISymbol> Members
            => field.IsDefault
                ? field = [
                    .. from assembly in new[] { Sdk.Document?.ContainingAssembly, Access?.ContainingAssembly }.OfType<IAssemblySymbol>().Distinct<IAssemblySymbol>(SymbolEqualityComparer.Default)
                       from type in Reached<INamespaceOrTypeSymbol>([assembly.GlobalNamespace], static held => held.GetMembers().OfType<INamespaceOrTypeSymbol>(), SymbolEqualityComparer.Default)
                           .OfType<INamedTypeSymbol>()
                       where type.DeclaredAccessibility is Accessibility.Public
                       from method in type.GetMembers().OfType<IMethodSymbol>()
                       where method.DeclaredAccessibility is Accessibility.Public && method.Parameters.Any(Sdk.Tolerance)
                       select method,
                ]
                : field;

        internal IEnumerable<string> Holders(IOperation site, ISymbol container)
            => Chain(site.Parent, static held => held.Parent)
                .Select(static ISymbol? (held) => held switch {
                    IAnonymousFunctionOperation function => function.Symbol,
                    ILocalFunctionOperation function => function.Symbol,
                    _ => null,
                })
                .Append(container).OfType<IMethodSymbol>()
                .SelectMany(static function => function.Parameters.Select(static parameter => (parameter.Type, parameter.Name)))
                .Concat(Root(site).Descendants().OfType<IVariableDeclaratorOperation>()
                    .Where(declarator => declarator.Syntax.SpanStart < site.Syntax.SpanStart && Same(declarator.Symbol.Type, Sdk.Document))
                    .Select(static declarator => (declarator.Symbol.Type, declarator.Symbol.Name)))
                .SelectMany(held => Held(held.Type, held.Name));

        private IEnumerable<string> Held(ITypeSymbol type, string name)
            => Same(type, Sdk.Document) || (Access is { } access && (Same(type, access) || type.AllInterfaces.Any(face => Same(face, access))))
                ? [name]
                : Bases(type).SelectMany(static owner => owner.GetMembers()).OfType<IPropertySymbol>()
                    .Where(property => property is { IsStatic: false, DeclaredAccessibility: Accessibility.Public } && Same(property.Type, Sdk.Document))
                    .Select(property => $"{name}.{property.Name}").Take(count: 1);
    }
}

public sealed class RefusedArgumentRule() : RuleSource(Descriptors.s_refusedArgument) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        ImmutableArray<Contract> contracts = [
            .. from row in host.Listed("Arguments", token)
               where row.Length is 4
               let members = host.Members(row[0])
               let refusals = row[2].Split('|').Select(written => Refusal(written.Trim(), host)).ToImmutableArray()
               where !members.IsEmpty && refusals.All(static refusal => refusal is not null)
               select new Contract(members, row[1], [.. refusals.OfType<Func<IOperation, bool>>()], row[3]),
        ];
        return contracts.IsEmpty ? [] : [
            new Rule.Call([.. contracts.SelectMany(static contract => contract.Members)], (found, analysis) => {
                if (Target(found) is { } member)
                    foreach (Diagnostic finding in
                        from contract in contracts
                        where Among(member, contract.Members)
                        from argument in found switch {
                            IInvocationOperation call => call.Arguments,
                            IObjectCreationOperation creation => creation.Arguments,
                            _ => [],
                        }
                        where string.Equals(argument.Parameter?.Name, contract.Parameter, StringComparison.Ordinal) && contract.Refusals.Any(refuses => refuses(Stripped(argument.Value)))
                        let site = argument.ArgumentKind is ArgumentKind.Explicit ? argument.Value.Syntax : found.Syntax
                        select Diagnostic.Create(Descriptors.s_refusedArgument, site.GetLocation(), Label(member), site, contract.Parameter, contract.Effect))
                        analysis.ReportDiagnostic(finding);
            }),
        ];
    }

    private sealed record Contract(ImmutableArray<ISymbol> Members, string Parameter, ImmutableArray<Func<IOperation, bool>> Refusals, string Effect);

    private static Func<IOperation, bool>? Refusal(string written, Host host)
        => written switch {
            "default" => static value => value is IDefaultValueOperation or IObjectCreationOperation { Arguments.IsEmpty: true, Initializer: null, Type.IsValueType: true },
            "literal" => static value => value is ILiteralOperation or IUnaryOperation { Operand: ILiteralOperation },
            ['T', ':', ..] => host.Type(written) is { } type ? value => Derives(value.Type, type) : null,
            [_, ':', ..] => host.Members(written) is { IsEmpty: false } members ? value => Valued(value, members) : null,
            ['<', '=', .. var limit] => Number(limit) is { } held ? value => Constant(value) <= held : null,
            ['>', '=', .. var limit] => Number(limit) is { } held ? value => Constant(value) >= held : null,
            ['<', .. var limit] => Number(limit) is { } held ? value => Constant(value) < held : null,
            ['>', .. var limit] => Number(limit) is { } held ? value => Constant(value) > held : null,
            _ => null,
        };

    private static bool Valued(IOperation value, ImmutableArray<ISymbol> members)
        => (value is IMemberReferenceOperation { Member: var member } && Among(member, members))
        || (value.ConstantValue is { HasValue: true, Value: { } constant }
            && members.OfType<IFieldSymbol>().Any(field => field.HasConstantValue && Equals(field.ConstantValue, constant) && SymbolEqualityComparer.Default.Equals(field.Type, value.Type)));

    private static double? Constant(IOperation value)
        => value.ConstantValue is { HasValue: true, Value: IConvertible held } && held is not (string or char or bool) ? Convert.ToDouble(held, CultureInfo.InvariantCulture) : null;

    private static double? Number(string written) => double.TryParse(written, NumberStyles.Float, CultureInfo.InvariantCulture, out double held) ? held : null;
}

public sealed class StaleComponentIndexRule() : RuleSource(Descriptors.s_staleComponentIndex) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        INamedTypeSymbol? brep = host.Type("T:Rhino.Geometry.Brep");
        ImmutableArray<ISymbol> indexes = host.Members(
            "P:Rhino.Geometry.BrepFace.FaceIndex", "P:Rhino.Geometry.BrepEdge.EdgeIndex", "P:Rhino.Geometry.BrepVertex.VertexIndex", "P:Rhino.Geometry.BrepTrim.TrimIndex",
            "P:Rhino.Geometry.BrepLoop.LoopIndex");
        ImmutableArray<(ImmutableArray<ISymbol> Members, Func<IInvocationOperation, bool> Renumbers)> renumbering = [
            (host.Members(
                "O:Rhino.Geometry.Brep.MergeCoplanarFaces", "M:Rhino.Geometry.Brep.MergeCylindricalFaces(System.Int32,System.Int32,System.Double,System.Double)",
                "O:Rhino.Geometry.Brep.Compact", "O:Rhino.Geometry.Brep.PrepareForBooleans"), static _ => true),
            (host.Members("M:Rhino.Geometry.Brep.JoinEdges(System.Int32,System.Int32,System.Double,System.Boolean)", "M:Rhino.Geometry.Collections.BrepFaceList.SplitKinkyFaces(System.Double,System.Boolean)"),
                static call => call.Arguments is [.., { Value.ConstantValue: not { HasValue: true, Value: false } }]),
        ];
        IOperation Owner(IOperation receiver) => receiver is IPropertyReferenceOperation { Instance: { } owner } && !Same(receiver.Type, brep) ? owner : receiver;
        return brep is null || indexes.IsEmpty ? [] : [
            new Rule.Call([.. renumbering.SelectMany(static row => row.Members)], (found, analysis) => {
                if (found is IInvocationOperation { Instance: { } receiver } call && renumbering.Any(row => Among(call.TargetMethod, row.Members) && row.Renumbers(call))
                    && host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow && Documents.Identity(flow, Owner(receiver)) is { IsEmpty: false } owner)
                    foreach (IOperation read in Root(call).Descendants().Where(held => held is ILocalReferenceOperation && !Written(held) && held.Syntax.SpanStart > call.Syntax.Span.End
                        && flow.Origins(held) is [IPropertyReferenceOperation { Property: var index, Instance: { } component } origin] && Among(index, indexes)
                        && origin.Syntax.Span.End < call.Syntax.SpanStart
                        && Documents.Identity(flow, component) is { } part && part.Length > owner.Length && Documents.SameIdentity([.. part.Take(owner.Length)], owner)
                        && flow.Before(held, step => step.Syntax == call.Syntax).Nearest is { IsEmpty: false }))
                        analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_staleComponentIndex, read.Syntax.GetLocation(), read.Syntax, Label(call.TargetMethod), receiver.Syntax));
            }),
        ];
    }
}

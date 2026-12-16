using System.Collections.Immutable;
using System.Globalization;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers.Rhino;

// --- [COMPOSITION] ---------------------------------------------------------------------

public sealed class SingleFailureCodeRule() : RuleSource(Descriptors.s_singleFailureCode) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        ImmutableArray<ISymbol> collapses = host.Table(static held => new RhinoSdk(held)).Collapses;
        return collapses.IsEmpty ? [] : [
            new Rule.Operation([OperationKind.Binary], (operation, analysis) => {
                if (operation is IBinaryOperation {
                    OperatorKind: BinaryOperatorKind.ConditionalAnd or BinaryOperatorKind.ConditionalOr or BinaryOperatorKind.And or BinaryOperatorKind.Or,
                    OperatorMethod: null, LeftOperand: var left, RightOperand: var right,
                } joined
                    && Comparison(left) is ({ } first, var firstCode, var equal)
                    && Comparison(right) is ({ } second, var secondCode, var alsoEqual)
                    && firstCode != secondCode && equal == alsoEqual
                    && equal == (joined.OperatorKind is BinaryOperatorKind.ConditionalAnd or BinaryOperatorKind.And)
                    && SameValue(first, second) && Variable(first) is not null
                    && host.Flow(operation, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                    && flow.Origins(first) is [IInvocationOperation call, ..] origins && origins.SequenceEqual(flow.Origins(second))
                    && origins.All(origin => origin is IInvocationOperation candidate && Among(candidate.TargetMethod, collapses)))
                    analysis.ReportDiagnostic(Diagnostic.Create(
                        Descriptors.s_singleFailureCode, operation.Syntax.GetLocation(), call.TargetMethod.Name, operation.Syntax, equal ? "false" : "true"));
            }),
        ];
    }

    private static (IOperation? Tested, int Code, bool Equality) Comparison(IOperation operation)
        => Stripped(operation) switch {
            IBinaryOperation { OperatorMethod: null, OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals, LeftOperand: var left, RightOperand: var right } comparison
                when (left.ConstantValue.HasValue ? (left, right) : (right, left)) is ({ ConstantValue: { HasValue: true, Value: int code and (-1 or -2) } }, var tested)
                => (Stripped(tested), code, comparison.OperatorKind is BinaryOperatorKind.Equals),
            IIsPatternOperation { Value: var tested, Pattern: var pattern } when (
                pattern is INegatedPatternOperation negated ? negated.Pattern : pattern
            ) is IConstantPatternOperation { Value.ConstantValue: { HasValue: true, Value: int code and (-1 or -2) } }
                => (Stripped(tested), code, pattern is not INegatedPatternOperation),
            _ => default,
        };
}

public sealed class UnsetSentinelRule() : RuleSource(Descriptors.s_unsetSentinel) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        RhinoSdk sdk = host.Table(static held => new RhinoSdk(held));
        ImmutableHashSet<ISymbol> sentinels = [with(SymbolEqualityComparer.Default), .. sdk.Unsets, .. sdk.UnsetResults];
        ImmutableArray<ISymbol> tests = [
            .. Members(host.Compilation.GetSpecialType(SpecialType.System_Double), nameof(double.IsNaN), nameof(double.IsInfinity), "IsFinite")
                .Where(static method => method.Parameters is [{ Type.SpecialType: SpecialType.System_Double }]),
        ];
        ImmutableArray<ISymbol> validity = host.Members("M:Rhino.RhinoMath.IsValidDouble(System.Double)", "M:Rhino.RhinoMath.IsValidSingle(System.Single)");
        ISymbol? Unset(Flow flow, IOperation value) {
            ImmutableArray<IOperation> sources = flow.Origins(value);
            bool Subject(IOperation read)
                => (SameValue(Stripped(read), Stripped(value)) && flow.Definitions(Stripped(read)).SequenceEqual(flow.Definitions(Stripped(value))))
                    || (sources is [var source] && flow.Origins(read) is [var tested] && source.Syntax == tested.Syntax);
            bool Sentinel(IOperation other)
                => flow.Origins(other) is [var origin] && Among(Target(origin), sdk.Unsets) && Same(origin.Type, Stripped(value).Type);
            bool Valid(IOperation condition, bool outcome)
                => Stripped(condition) switch {
                    IInvocationOperation { Arguments: [var input] } call when outcome && Among(call.TargetMethod, validity)
                        => Subject(input.Value) && Same(input.Parameter?.Type, Stripped(value).Type),
                    IBinaryOperation { OperatorMethod: null, OperatorKind: var kind, LeftOperand: var left, RightOperand: var right }
                        when kind is BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals && outcome == (kind is BinaryOperatorKind.NotEquals)
                        => (Subject(left) && Sentinel(right)) || (Subject(right) && Sentinel(left)),
                    IIsPatternOperation { Value: var read, Pattern: var pattern } when Subject(read)
                        => outcome == (pattern is INegatedPatternOperation)
                            && (pattern is INegatedPatternOperation negated ? negated.Pattern : pattern)
                                is IConstantPatternOperation { Value: var literal } && Sentinel(literal),
                    _ => false,
                };
            return sources.Select(Target).OfType<ISymbol>().FirstOrDefault(member => sentinels.Contains(Declaration(member))) is { } unset
                && !flow.Guarded(value, Valid) ? unset : null;
        }

        return sentinels.IsEmpty ? [] : [
            new Rule.Operation([OperationKind.Binary, OperationKind.Unary], (operation, analysis) => {
                ImmutableArray<IOperation> operands = operation switch {
                    IBinaryOperation {
                        OperatorMethod: null,
                        OperatorKind: BinaryOperatorKind.Add or BinaryOperatorKind.Subtract or BinaryOperatorKind.Multiply or BinaryOperatorKind.Divide
                            or BinaryOperatorKind.Remainder or BinaryOperatorKind.LessThan or BinaryOperatorKind.LessThanOrEqual
                            or BinaryOperatorKind.GreaterThan or BinaryOperatorKind.GreaterThanOrEqual, LeftOperand: var left, RightOperand: var right,
                    } => [left, right],
                    IUnaryOperation { OperatorMethod: null, OperatorKind: UnaryOperatorKind.Plus or UnaryOperatorKind.Minus, Operand: var operand } => [operand],
                    _ => [],
                };
                foreach (Diagnostic finding in from value in operands
                    let flow = host.Flow(operation, analysis.GetControlFlowGraph(), analysis.CancellationToken)
                    from unset in Unset(flow, value) is { } member ? new[] { member } : []
                    select Diagnostic.Create(Descriptors.s_unsetSentinel, value.Syntax.GetLocation(), operation.Syntax, Label(unset), "an ordinary number"))
                    analysis.ReportDiagnostic(finding);
            }),
            new Rule.Call(tests, (found, analysis) => {
                if (found is IInvocationOperation { Arguments: [{ Value: var tested }] } call
                    && Unset(host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken), tested) is { } unset)
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_unsetSentinel, call.Syntax.GetLocation(), call.Syntax, Label(unset), "an ordinary number"));
            }),
        ];
    }
}

public sealed class UntestedResultRule() : RuleSource(Descriptors.s_untestedResult) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        RhinoSdk sdk = host.Table(static held => new RhinoSdk(held));
        ImmutableArray<(ImmutableArray<ISymbol> Members, Failure Failure)> families = [
            ([.. sdk.NullResults.OfType<IMethodSymbol>().Where(static method => method.ReturnNullableAnnotation is not NullableAnnotation.NotAnnotated)], Failure.Null),
            (sdk.EmptyResults, Failure.Empty),
            (sdk.MissingIndexes, Failure.Missing),
            (sdk.Collapses, Failure.Negative),
        ];
        INamedTypeSymbol? notNull = host.Type("T:System.Diagnostics.CodeAnalysis.NotNullAttribute");
        return from family in families
               where !family.Members.IsEmpty
               select new Rule.Call(family.Members, (found, analysis) => {
                   if (found is IInvocationOperation call && !Inside<INameOfOperation>(call)
                       && (family.Failure is not Failure.Null || call.TargetMethod.ReturnNullableAnnotation is NullableAnnotation.None
                           || call.SemanticModel?.GetNullableContext(call.Syntax.SpanStart).WarningsEnabled() is not true))
                       foreach (Diagnostic finding in
                           from use in Uses(call, family.Failure, notNull, () => host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken))
                           select Diagnostic.Create(Descriptors.s_untestedResult, use.Syntax.GetLocation(), Label(call.TargetMethod), use.Syntax, family.Failure switch {
                               Failure.Null => "null",
                               Failure.Empty => "an empty array",
                               Failure.Missing => "-1",
                               _ => "a negative count",
                           }))
                           analysis.ReportDiagnostic(finding);
               });
    }

    private enum Failure { Null, Empty, Missing, Negative }

    private static IEnumerable<IOperation> Uses(IInvocationOperation call, Failure failure, INamedTypeSymbol? notNull, Func<Flow> open)
        => Read(call, failure) is { } direct ? [direct]
            : Consumer(call) is IVariableInitializerOperation or ISimpleAssignmentOperation
                ? Uses(call, failure, notNull, open())
                : [];

    private static IEnumerable<IOperation> Uses(IInvocationOperation call, Failure failure, INamedTypeSymbol? notNull, Flow flow) {
        bool Protected(IOperation value) {
            bool SameResult(IOperation subject)
                => (SameValue(Stripped(subject), value) && flow.Definitions(Stripped(subject)).SequenceEqual(flow.Definitions(value)))
                || (flow.Origins(subject) is [var source] && source.Syntax == call.Syntax && flow.Origins(value) is [var result] && result.Syntax == call.Syntax);
            return flow.Guarded(value, (condition, outcome) => Tested(condition, outcome, failure, SameResult))
                || (failure is Failure.Null && notNull is not null
                    && flow.Before(value, held => held is IInvocationOperation guard
                        && guard.Arguments.Any(argument => argument.Parameter is { RefKind: RefKind.None } parameter
                            && Marked(parameter, notNull) is not null && SameResult(argument.Value))) is ({ IsEmpty: false }, false));
        }

        return from value in HostFlow.Copies(flow, call)
               where Variable(value) is not null
               from use in Read(value, failure) is { } read && !Protected(value) ? new[] { read } : []
               select use;
    }

    private static IOperation? Read(IOperation value, Failure failure)
        => (Consumer(value), failure) switch {
            (IMemberReferenceOperation { Instance: { } instance } member, Failure.Null) when Stripped(instance) == value => member,
            (IInvocationOperation { Instance: { } instance } call, Failure.Null) when Stripped(instance) == value => call,
            (IArrayElementReferenceOperation { ArrayReference: var array } element, Failure.Null or Failure.Empty)
                when Stripped(array) == value => element,
            (IForEachLoopOperation { Collection: var collection }, Failure.Null) when Stripped(collection) == value => collection,
            (IArrayElementReferenceOperation element, Failure.Missing or Failure.Negative)
                when element.Indices.Any(index => Stripped(index) == value) => element,
            (IArgumentOperation { Parent: IPropertyReferenceOperation { Property.IsIndexer: true } indexer }, Failure.Missing or Failure.Negative) => indexer,
            (IArrayCreationOperation array, Failure.Negative) when array.DimensionSizes.Any(size => Stripped(size) == value) => array,
            _ => null,
        };

    private static bool Tested(IOperation condition, bool outcome, Failure failure, Func<IOperation, bool> same) {
        bool Subject(IOperation tested)
            => failure is Failure.Empty
                ? Stripped(tested) is IPropertyReferenceOperation { Instance: { Type: IArrayTypeSymbol } array, Property.Name: nameof(Array.Length) or nameof(Array.LongLength) }
                    && same(array)
                : same(tested);

        return Stripped(condition) switch {
            IBinaryOperation { OperatorMethod: null, LeftOperand: var left, RightOperand: var right, OperatorKind: var comparison }
                => (Subject(left) && Holds(failure, comparison, right, outcome))
                    || (Subject(right) && Holds(failure, comparison switch {
                        BinaryOperatorKind.GreaterThan => BinaryOperatorKind.LessThan,
                        BinaryOperatorKind.GreaterThanOrEqual => BinaryOperatorKind.LessThanOrEqual,
                        BinaryOperatorKind.LessThan => BinaryOperatorKind.GreaterThan,
                        BinaryOperatorKind.LessThanOrEqual => BinaryOperatorKind.GreaterThanOrEqual,
                        _ => comparison,
                    }, left, outcome)),
            IIsPatternOperation { Value: var tested, Pattern: var pattern }
                => (Subject(tested) && Excludes(pattern, outcome, failure))
                    || (failure is Failure.Empty && same(tested) && Stripped(tested).Type is IArrayTypeSymbol && outcome
                        && pattern is IListPatternOperation { Patterns: var elements } && elements.Any(static element => element is not ISlicePatternOperation)),
            _ => false,
        };
    }

    private static bool Excludes(IPatternOperation pattern, bool outcome, Failure failure)
        => pattern switch {
            IConstantPatternOperation { Value: var value } => Holds(failure, BinaryOperatorKind.Equals, value, outcome),
            IRelationalPatternOperation { OperatorKind: var comparison, Value: var value } => Holds(failure, comparison, value, outcome),
            INegatedPatternOperation { Pattern: var negated } => Excludes(negated, !outcome, failure),
            IBinaryPatternOperation { OperatorKind: var joined, LeftPattern: var left, RightPattern: var right }
                => outcome == (joined is BinaryOperatorKind.And)
                    ? Excludes(left, outcome, failure) || Excludes(right, outcome, failure)
                    : Excludes(left, outcome, failure) && Excludes(right, outcome, failure),
            IDeclarationPatternOperation { MatchesNull: false } or IRecursivePatternOperation or ITypePatternOperation or IListPatternOperation
                => failure is Failure.Null && outcome,
            _ => false,
        };

    private static bool Holds(Failure failure, BinaryOperatorKind comparison, IOperation literal, bool outcome)
        => failure is Failure.Null
            ? Null(literal) && (comparison, outcome) is (BinaryOperatorKind.Equals, false) or (BinaryOperatorKind.NotEquals, true)
            : literal.ConstantValue is { HasValue: true, Value: IConvertible value } && value is int or long
                && (failure is Failure.Empty ? 0L : -1L) is var sentinel && value.ToInt64(CultureInfo.InvariantCulture) is var bound
                && (failure, comparison) switch {
                    (Failure.Negative, BinaryOperatorKind.GreaterThan) => outcome && bound >= -1,
                    (Failure.Negative, BinaryOperatorKind.GreaterThanOrEqual) => outcome && bound >= 0,
                    (Failure.Negative, BinaryOperatorKind.LessThan) => !outcome && bound >= 0,
                    (Failure.Negative, BinaryOperatorKind.LessThanOrEqual) => !outcome && bound >= -1,
                    (Failure.Negative, BinaryOperatorKind.Equals) => outcome && bound >= 0,
                    (Failure.Negative, BinaryOperatorKind.NotEquals) => !outcome && bound >= 0,
                    (_, BinaryOperatorKind.Equals) => outcome != (sentinel == bound),
                    (_, BinaryOperatorKind.NotEquals) => outcome != (sentinel != bound),
                    (_, BinaryOperatorKind.GreaterThan) => outcome != (sentinel > bound),
                    (_, BinaryOperatorKind.GreaterThanOrEqual) => outcome != (sentinel >= bound),
                    (_, BinaryOperatorKind.LessThan) => outcome != (sentinel < bound),
                    (_, BinaryOperatorKind.LessThanOrEqual) => outcome != (sentinel <= bound),
                    _ => false,
                };
}

public sealed class IgnoredArgumentRule() : RuleSource(Descriptors.s_ignoredArgument) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        RhinoSdk sdk = host.Table(static held => new RhinoSdk(held));
        ImmutableArray<ISymbol> inline = host.Members(
            "M:Rhino.Geometry.Mesh.Reduce(System.Int32,System.Boolean,System.Int32,System.Boolean,System.Threading.CancellationToken,System.IProgress{System.Double},System.String@,System.Boolean)");
        ImmutableArray<ISymbol> reduction = host.Members("M:Rhino.Geometry.Mesh.Reduce(Rhino.Geometry.ReduceMeshParameters,System.Boolean)");
        ImmutableArray<ISymbol> none = host.Members($"P:{typeof(CancellationToken).FullName}.{nameof(CancellationToken.None)}");
        ImmutableHashSet<ISymbol> rails = (
            from extended in sdk.RailSweeps.OfType<IMethodSymbol>()
            from ordinary in extended.ContainingType.GetMembers(extended.Name).OfType<IMethodSymbol>()
            where extended.Parameters.Length == ordinary.Parameters.Length + 2 && Same(extended.Parameters[2].Type, ordinary.Parameters[2].Type)
                && extended.Parameters.Skip(5).Select(static parameter => parameter.Type)
                    .SequenceEqual(ordinary.Parameters.Skip(3).Select(static parameter => parameter.Type), SymbolEqualityComparer.Default)
            from parameter in extended.Parameters.Skip(3).Take(2)
            select Declaration(parameter)).ToImmutableHashSet(SymbolEqualityComparer.Default);
        ILookup<ISymbol, ISymbol> requests = (
            from row in sdk.Requested
            from output in row.Outputs
            from flag in row.Requests
            select (Output: Declaration(output), Flag: flag)).ToLookup(static row => row.Output, static row => row.Flag, SymbolEqualityComparer.Default);

        ImmutableHashSet<ISymbol> producers = [
            with(SymbolEqualityComparer.Default),
            .. host.Members(
                "O:Rhino.Geometry.Mesh.Split", "O:Rhino.Geometry.Mesh.SelfSplit", "O:Rhino.Geometry.Mesh.CreateBooleanUnion",
                "O:Rhino.Geometry.Mesh.CreateBooleanDifference", "O:Rhino.Geometry.Mesh.CreateBooleanIntersection", "O:Rhino.Geometry.Mesh.CreateBooleanSplit"),
        ];

        ImmutableArray<IOperation> Values(Flow flow, IOperation site, IObjectCreationOperation creation, ISymbol property)
            => [
                .. flow.Before(site, candidate => candidate is ISimpleAssignmentOperation { Target: IPropertyReferenceOperation read } write
                    && Same(read.Property, property) && flow.Sets(write, creation)).Nearest.OfType<ISimpleAssignmentOperation>()
                    .SelectMany(write => flow.Origins(write.Value)),
            ];

        IEnumerable<IInvocationOperation> Scheduled(Flow flow, IInvocationOperation launch)
            => from argument in launch.Arguments
               where argument.Parameter?.Type.TypeKind is TypeKind.Delegate
               from task in flow.Origins(argument.Value).OfType<IAnonymousFunctionOperation>()
               from call in task.Body.Descendants(static child => child is not (IAnonymousFunctionOperation or ILocalFunctionOperation)).OfType<IInvocationOperation>()
               where producers.Contains(Declaration(call.TargetMethod))
               select call;

        bool Competes(Flow flow, IInvocationOperation site, IObjectCreationOperation storage, ISymbol request) {
            bool Writes(IOperation held)
                => held is IInvocationOperation launch && Among(launch.TargetMethod, sdk.Backgrounds)
                    && Scheduled(flow, launch).Any(call => call.Arguments.Any(argument =>
                        flow.Origins(argument.Value) is [var source] && source.Syntax == storage.Syntax));
            bool Joined(IOperation held) => held is IAwaitOperation wait && flow.Origins(wait.Operation) is [var task] && Writes(task);
            return Values(flow, site, storage, request).Any(static value => value.ConstantValue is { HasValue: true, Value: true })
                && flow.Before(site, held => held.Syntax == storage.Syntax || Writes(held) || Joined(held)).Nearest.Any(Writes);
        }

        INamedTypeSymbol? cancellation = host.Type(typeof(CancellationToken));
        bool Observed(IOperation value)
            => value switch {
                IDefaultValueOperation or { ConstantValue: { HasValue: true, Value: null } } => false,
                IObjectCreationOperation { Type: { } type, Arguments: [] or [{ Value.ConstantValue: { HasValue: true, Value: false } }] }
                    when Same(type, cancellation) => false,
                _ => !Among(Target(value), none),
            };

        return [
            new Rule.Call([.. producers, .. sdk.Backgrounds], (found, analysis) => {
                if (found is IInvocationOperation site && host.Flow(site, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow)
                    foreach (Diagnostic finding in
                        from call in producers.Contains(Declaration(site.TargetMethod)) ? [site] : Scheduled(flow, site)
                        from argument in call.Arguments
                        from row in sdk.Requested
                        from request in row.Requests
                        where request.ContainingType is { } owner && Derives(argument.Parameter?.Type, owner)
                            && flow.Origins(argument.Value) is [IObjectCreationOperation storage]
                            && !site.Syntax.Span.Contains(storage.Syntax.Span) && Competes(flow, site, storage, request)
                        group argument by call into shared
                        select Diagnostic.Create(Descriptors.s_ignoredArgument, shared.Key.Syntax.GetLocation(), Label(shared.Key.TargetMethod),
                            shared.First().Value.Syntax, "each concurrent operation has its own report storage"))
                        analysis.ReportDiagnostic(finding);
            }),
            new Rule.Call(inline, static (found, analysis) => {
                if (found is IInvocationOperation call && Argument(call, call.TargetMethod.Parameters.Length - 1) is {
                    ConstantValue: not { HasValue: true, Value: false },
                } threaded)
                    analysis.ReportDiagnostic(Diagnostic.Create(
                        Descriptors.s_ignoredArgument, threaded.Syntax.GetLocation(), Label(call.TargetMethod), threaded.Syntax, "the overload without inline observers is called"));
            }),
            new Rule.Call(reduction, (found, analysis) => {
                if (found is IInvocationOperation call
                    && Argument(call, 1) is { ConstantValue: { HasValue: true, Value: true } }
                    && Argument(call, 0) is { } options
                    && host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                    && flow.Origins(options) is [IObjectCreationOperation made])
                    foreach (IPropertySymbol observer in sdk.ReductionObservers.OfType<IPropertySymbol>())
                        if (flow.Before(call, candidate => candidate is ISimpleAssignmentOperation { Target: IPropertyReferenceOperation read } write
                                && Same(read.Property, observer) && flow.Sets(write, made)) is ({ IsEmpty: false } writes, false)
                            && writes.OfType<ISimpleAssignmentOperation>().FirstOrDefault(write => flow.Origins(write.Value) is { IsEmpty: false } values
                                && values.All(Observed)) is { Target: var dropped })
                            analysis.ReportDiagnostic(Diagnostic.Create(
                                Descriptors.s_ignoredArgument, call.Syntax.GetLocation(), Label(call.TargetMethod), dropped.Syntax, "threaded: false"));
            }),
            new Rule.Call([.. rails.Select(static parameter => parameter.ContainingSymbol).Distinct(SymbolEqualityComparer.Default)], (found, analysis) => {
                if (found is IInvocationOperation { Instance: { } sweeper } call
                    && call.Arguments.FirstOrDefault(argument => argument.Parameter is { } parameter && rails.Contains(Declaration(parameter))) is { } rail
                    && host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow && flow.Origins(sweeper) is [IObjectCreationOperation made]
                    && sdk.LegacySweeper is [var legacy]
                    && Values(flow, call, made, legacy).All(static value => value.ConstantValue is { HasValue: true, Value: false }))
                    analysis.ReportDiagnostic(Diagnostic.Create(
                        Descriptors.s_ignoredArgument, call.Syntax.GetLocation(), Label(call.TargetMethod), rail.Syntax, $"{legacy.Name} = true"));
            }),
            new Rule.Call([.. requests.Select(static row => row.Key)], (found, analysis) => {
                if (found is IPropertyReferenceOperation { Instance: { } options, Property: var output } read
                    && (Consumer(read) switch {
                        IMemberReferenceOperation { Instance: { } member } => Stripped(member) == read,
                        IInvocationOperation { Instance: { } receiver } => Stripped(receiver) == read,
                        IArrayElementReferenceOperation { ArrayReference: var array } => Stripped(array) == read,
                        IForEachLoopOperation { Collection: var collection } => Stripped(collection) == read,
                        _ => false,
                    })
                    && host.Flow(read, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow && flow.Origins(options) is [IObjectCreationOperation made]
                    && requests[Declaration(output)].FirstOrDefault() is { } request
                    && flow.Before(read, candidate => candidate is IInvocationOperation call
                        && producers.Contains(Declaration(call.TargetMethod))
                        && call.Arguments.Any(argument => Same(argument.Parameter?.Type, options.Type)
                            && flow.Origins(argument.Value) is [var source] && source.Syntax == made.Syntax)).Nearest is var operations
                    && operations.All(operation => Values(flow, operation, made, request).All(static value => value.ConstantValue is { HasValue: true, Value: false })))
                    analysis.ReportDiagnostic(Diagnostic.Create(
                        Descriptors.s_ignoredArgument, read.Syntax.GetLocation(), made.Syntax, read.Syntax,
                        operations.IsEmpty ? "the options are passed to a mesh operation with the report enabled" : $"{request.Name} = true"));
            }),
        ];
    }
}

public sealed class LiteralToleranceRule() : RuleSource(Descriptors.s_literalTolerance) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token)
        => [
            new Rule.Call(host.Members("O:Rhino.Geometry.Matrix.BackSolve", "O:Rhino.Geometry.Matrix.BackSolvePoints"), static (found, analysis) => {
                if (found is IInvocationOperation call
                    && call.Arguments.FirstOrDefault(static argument => argument.Parameter?.Ordinal is 0) is {
                        Parameter: { } tolerance, Value: { ConstantValue: { HasValue: true, Value: double value } } written,
                    } && !(value >= 0d))
                    analysis.ReportDiagnostic(Diagnostic.Create(
                        Descriptors.s_literalTolerance, written.Syntax.GetLocation(), written.Syntax, tolerance.Name, Label(call.TargetMethod)));
            }),
        ];
}

public sealed class RefusedArgumentRule() : RuleSource(Descriptors.s_refusedArgument) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        ILookup<ISymbol, (int Slot, Func<IOperation, bool> Refuses, string Effect)> contracts = (
            from row in host.Listed("Arguments", token)
            where row.Length is 4 && row[3].Length > 0
            let choices = row[2].Split('|').Select(choice => choice.Split('&')
                .Select(written => Refusal(written.Trim(), host)).ToImmutableArray()).ToImmutableArray()
            where choices.All(static choice => choice.All(static predicate => predicate is not null))
            let predicates = choices.Select(static choice => choice.OfType<Func<IOperation, bool>>().ToImmutableArray()).ToImmutableArray()
            from member in host.Members(row[0]).OfType<IMethodSymbol>()
            from parameter in member.Parameters
            where string.Equals(parameter.Name, row[1], StringComparison.Ordinal)
            select (Member: Declaration(member), Slot: parameter.Ordinal,
                Refuses: (Func<IOperation, bool>)(value => predicates.Any(choice => choice.All(predicate => predicate(value)))), Effect: row[3]))
            .ToLookup(static row => row.Member, static row => (row.Slot, row.Refuses, row.Effect), SymbolEqualityComparer.Default);
        return [
            new Rule.Call([.. contracts.Select(static row => row.Key)], (found, analysis) => {
                if (Target(found) is IMethodSymbol member)
                    foreach (Diagnostic finding in
                        from contract in contracts[Declaration(member)]
                        from argument in found.ChildOperations.OfType<IArgumentOperation>()
                        let parameter = argument.Parameter
                        where parameter?.Ordinal + (member.ReducedFrom is null ? 0 : 1) == contract.Slot && contract.Refuses(Stripped(argument.Value))
                        let site = argument.ArgumentKind is ArgumentKind.Explicit ? argument.Value.Syntax : found.Syntax
                        group site by (Site: site, Parameter: parameter?.Name, contract.Effect) into reports
                        select Diagnostic.Create(Descriptors.s_refusedArgument, reports.Key.Site.GetLocation(), Label(member),
                            reports.Key.Site, reports.Key.Parameter, reports.Key.Effect))
                        analysis.ReportDiagnostic(finding);
            }),
        ];
    }

    private static Func<IOperation, bool>? Refusal(string written, Host host)
        => written switch {
            "default" => static value => value is IDefaultValueOperation or IObjectCreationOperation { Constructor.IsImplicitlyDeclared: true, Arguments.IsEmpty: true, Initializer: null, Type.IsValueType: true },
            "literal" => static value => value is ILiteralOperation or IUnaryOperation { Operand: ILiteralOperation },
            ['T', ':', ..] => host.Type(written) is { } type
                ? value => Derives(value.Type, type) || value.Type?.AllInterfaces.Any(face => Same(face, type)) is true
                : null,
            [_, ':', ..] => host.Members(written) is { IsEmpty: false } members ? value =>
                Among(Target(value), members) || (value.ConstantValue is { HasValue: true, Value: { } constant }
                    && members.OfType<IFieldSymbol>().Any(field =>
                        field.HasConstantValue && Equals(field.ConstantValue, constant) && Same(field.Type, value.Type)))
                : null,
            [('<' or '>') and var direction, ..] when double.TryParse(written[(written[1..].StartsWith("=", StringComparison.Ordinal) ? 2 : 1)..],
                NumberStyles.Float, CultureInfo.InvariantCulture, out double bound)
                => value => value.ConstantValue is { HasValue: true, Value: IConvertible numeric } && numeric is not (string or char or bool)
                    && numeric.ToDouble(CultureInfo.InvariantCulture) is var number && !double.IsNaN(number)
                    && (direction == '<' ? number.CompareTo(bound) : bound.CompareTo(number)) < (written[1] == '=' ? 1 : 0),
            _ => null,
        };
}

public sealed class StaleComponentIndexRule() : RuleSource(Descriptors.s_staleComponentIndex) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        INamedTypeSymbol? brep = host.Type("T:Rhino.Geometry.Brep");
        ImmutableArray<ISymbol> indexes = host.Members(
            "P:Rhino.Geometry.BrepFace.FaceIndex", "P:Rhino.Geometry.BrepEdge.EdgeIndex", "P:Rhino.Geometry.BrepVertex.VertexIndex",
            "P:Rhino.Geometry.BrepTrim.TrimIndex", "P:Rhino.Geometry.BrepLoop.LoopIndex");
        ImmutableHashSet<ISymbol> merges = [
            with(SymbolEqualityComparer.Default),
            .. host.Members("O:Rhino.Geometry.Brep.MergeCoplanarFaces", "O:Rhino.Geometry.Brep.MergeCylindricalFaces"),
        ];
        ImmutableHashSet<ISymbol> topology = [
            with(SymbolEqualityComparer.Default),
            .. host.Members("O:Rhino.Geometry.Brep.Compact", "O:Rhino.Geometry.Brep.PrepareForBooleans"),
            .. merges,
        ];
        ImmutableDictionary<ISymbol, int> optional = (
            from row in new[] {
                (Member: "M:Rhino.Geometry.Brep.JoinEdges(System.Int32,System.Int32,System.Double,System.Boolean)", Compact: 3),
                (Member: "M:Rhino.Geometry.Collections.BrepFaceList.SplitKinkyFaces(System.Double,System.Boolean)", Compact: 1),
            }
            from member in host.Members(row.Member)
            select (member, row.Compact)).ToImmutableDictionary(static row => row.member, static row => row.Compact, SymbolEqualityComparer.Default);

        return brep is null || indexes.IsEmpty ? [] : [
            new Rule.Call(indexes, (found, analysis) => {
                if (found is IPropertyReferenceOperation {
                    Instance: IPropertyReferenceOperation { Instance: IPropertyReferenceOperation { Instance: { } original } collection },
                    Property: var index,
                } before
                    && Same(original.Type, brep)
                    && host.Flow(before, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                    && Documents.Identity(flow, original) is { IsEmpty: false } owner)
                    foreach (Diagnostic finding in
                        from value in HostFlow.Copies(flow, before)
                        let consumer = Consumer(value)
                        from use in consumer is IArgumentOperation { Parent: IPropertyReferenceOperation {
                            Property.IsIndexer: true, Instance: IPropertyReferenceOperation { Instance: { } current } list,
                        } read }
                            && Same(list.Property, collection.Property)
                            && Documents.SameIdentity(owner, Documents.Identity(flow, current))
                            && flow.Origins(value) is [var held] && held.Syntax == before.Syntax
                                ? new[] { (Read: read, Owner: current) }
                                : []
                        let edits = flow.Before(use.Read, candidate => candidate is IInvocationOperation { Instance: { } instance } edit
                            && (topology.Contains(Declaration(edit.TargetMethod))
                                || (optional.TryGetValue(Declaration(edit.TargetMethod), out int compact)
                                    && Argument(edit, compact) is { ConstantValue: not { HasValue: true, Value: false } }))
                            && Documents.SameIdentity(owner, Documents.Identity(flow, (
                                Same(instance.Type, brep) ? instance : (instance as IPropertyReferenceOperation)?.Instance
                            ) ?? instance))).Nearest
                        from edit in edits.OfType<IInvocationOperation>().Where(edit =>
                            edit.Syntax.SpanStart > before.Syntax.Span.End
                            && (!merges.Contains(Declaration(edit.TargetMethod))
                                || !flow.Guarded(use.Read, (condition, outcome) => !outcome && flow.Origins(condition).Any(origin => origin.Syntax == edit.Syntax)))).Take(1)
                        select Diagnostic.Create(
                            Descriptors.s_staleComponentIndex, value.Syntax.GetLocation(), value.Syntax, Label(edit.TargetMethod), use.Owner.Syntax))
                        analysis.ReportDiagnostic(finding);
            }),
        ];
    }
}

using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Rhino.RhinoCommon;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class UnsetSentinelRule() : CompilationStartAnalyzer(Descriptors.UnsetSentinel) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        ImmutableArray<ISymbol> unsetValues = [
            .. host.Members("F:Rhino.RhinoMath.UnsetValue", "F:Rhino.RhinoMath.UnsetSingle", "F:Rhino.RhinoMath.UnsetIntIndex"),
            .. host.Type("T:Rhino.Geometry.Point3d")?.ContainingNamespace.GetTypeMembers().Where(static type => type.TypeKind is TypeKind.Struct)
                .SelectMany(static type => type.GetMembers("Unset").Where(member => member.IsStatic && IsSame(type, MemberType(member)))) ?? [],
        ];
        ImmutableHashSet<ISymbol> sentinels = [
            with(SymbolEqualityComparer.Default),
            .. unsetValues,
            .. host.Members(
                "P:Rhino.Geometry.Interval.Min", "P:Rhino.Geometry.Interval.Max", "O:Rhino.Geometry.Interval.ParameterAt", "M:Rhino.Geometry.Interval.NormalizedParameterAt(System.Double)",
                "M:Rhino.Geometry.Vector3d.VectorAngle(Rhino.Geometry.Vector3d,Rhino.Geometry.Vector3d)",
                "M:Rhino.Geometry.Vector3d.VectorAngle(Rhino.Geometry.Vector3d,Rhino.Geometry.Vector3d,Rhino.Geometry.Plane)",
                "M:Rhino.Geometry.Arc.ClosestParameter(Rhino.Geometry.Point3d)", "P:Rhino.Geometry.Box.Area", "P:Rhino.Geometry.Box.Volume"),
        ];
        return sentinels.IsEmpty ? [] : BuildActions(host, host.Table(static start => new RhinoCommonSymbols(start)), unsetValues, sentinels);
    }

    private static IEnumerable<AnalyzerAction> BuildActions(
        CompilationStart host, RhinoCommonSymbols sdk, ImmutableArray<ISymbol> unsetValues, ImmutableHashSet<ISymbol> sentinels) {
        ImmutableArray<ISymbol> tests = [
            .. FloatTests(host.Compilation, SpecialType.System_Double),
            .. FloatTests(host.Compilation, SpecialType.System_Single),
        ];
        ImmutableArray<ISymbol> validityTests = host.Members("M:Rhino.RhinoMath.IsValidDouble(System.Double)", "M:Rhino.RhinoMath.IsValidSingle(System.Single)");
        ImmutableArray<ISymbol> validityProperties = host.Members("P:Rhino.Geometry.Interval.IsValid", "P:Rhino.Geometry.Box.IsValid", "P:Rhino.Geometry.Point3d.IsValid");
        ImmutableArray<ISymbol> unsetPoints = [
            .. unsetValues,
            .. host.Members(
                "M:Rhino.Geometry.Brep.ClosestPoint(Rhino.Geometry.Point3d)", "M:Rhino.Geometry.Mesh.ClosestPoint(Rhino.Geometry.Point3d)",
                "M:Rhino.Geometry.SubD.ClosestPoint(Rhino.Geometry.Point3d)", "M:Rhino.Geometry.Curve.PointAtLength(System.Double)",
                "M:Rhino.Geometry.Curve.PointAtNormalizedLength(System.Double)", "M:Rhino.Geometry.Arc.ClosestPoint(Rhino.Geometry.Point3d)",
                "M:Rhino.Geometry.Circle.ClosestPoint(Rhino.Geometry.Point3d)"),
        ];
        ImmutableArray<ISymbol> pointDistances = host.Members("M:Rhino.Geometry.Point3d.DistanceTo(Rhino.Geometry.Point3d)", "M:Rhino.Geometry.Point3d.DistanceToSquared(Rhino.Geometry.Point3d)");
        ImmutableArray<ISymbol> projections = host.Members($"O:{typeof(Enumerable).FullName}.{nameof(Enumerable.Select)}");

        bool IsUnset(DataFlow flow, IOperation operand, IOperation value)
            => flow.ReachingDefinitions(operand) is [var origin] && IsOneOf(TargetSymbol(origin), unsetValues) && IsSame(origin.Type, SkipConversions(value).Type);

        bool DiffersFromUnset(DataFlow flow, IOperation condition, bool outcome, IOperation value)
            => DataFlow.Compared(condition, sdk.Equalities) is (var left, var right, var equal) && outcome != equal
            && ((IsSameRead(flow, value, left) && IsUnset(flow, right, value)) || (IsSameRead(flow, value, right) && IsUnset(flow, left, value)));

        ISymbol? UnsetMember(DataFlow flow, IOperation value) {
            ImmutableArray<IOperation> sources = flow.ReachingDefinitions(value);

            bool ProvesValid(IOperation condition, bool outcome)
                => SkipConversions(condition) switch {
                    IInvocationOperation { Arguments: [var input] } call when IsOneOf(call.TargetMethod, validityTests)
                        => outcome && IsSameRead(flow, value, input.Value) && IsSame(input.Parameter?.Type, SkipConversions(value).Type),
                    IPropertyReferenceOperation { Property: var validity, Instance: { } tested } when IsOneOf(validity, validityProperties)
                        => outcome && sources is [IPropertyReferenceOperation { Instance: { } measured }] && flow.SameOrigin(tested, measured, static _ => true),
                    IConstantPatternOperation { Value: var constant } pattern
                        => !outcome && MatchedValue(pattern) is { } tested && IsSameRead(flow, value, tested) && IsUnset(flow, constant, value),
                    _ => DiffersFromUnset(flow, condition, outcome, value),
                };

            bool IsBuiltFromSetValues(IOperation source)
                => source is IPropertyReferenceOperation { Instance: { } owner }
                && flow.ReachingDefinitions(owner) is [IObjectCreationOperation { Arguments: { IsEmpty: false } arguments }]
                && arguments.All(argument => UnsetMember(flow, argument.Value) is null);

            return sources.Where(source => !IsBuiltFromSetValues(source)).Select(TargetSymbol).OfType<ISymbol>()
                .FirstOrDefault(member => sentinels.Contains(OriginalDeclaration(member))) is { } unset && !flow.Guarded(value, ProvesValid) ? unset : null;
        }

        ISymbol? UnsetPoint(DataFlow flow, IOperation distance, IOperation compared, IOperation point) {
            bool ProvesPlaced(IOperation condition, bool outcome)
                => SkipConversions(condition) is IPropertyReferenceOperation { Property: var validity, Instance: { } tested }
                    ? outcome && IsOneOf(validity, validityProperties) && IsSameRead(flow, point, tested)
                    : DiffersFromUnset(flow, condition, outcome, point);
            return flow.ReachingDefinitions(point) is { IsEmpty: false } origins && origins.All(origin => IsOneOf(TargetSymbol(origin), unsetPoints))
                && !flow.Guarded(distance, ProvesPlaced) && !flow.Guarded(compared, ProvesPlaced) ? TargetSymbol(origins[0]) : null;
        }

        IEnumerable<IOperation> SequenceElements(DataFlow flow, IOperation predicate)
            => ExplicitParent(predicate) is IDelegateCreationOperation creation && ExplicitParent(creation) is IArgumentOperation { Parent: IInvocationOperation call }
                && Receiver(call) is { } sequence
                ? flow.ReachingDefinitions(sequence).SelectMany(origin => ProjectedElements(origin, projections))
                : [];

        IEnumerable<IOperation> TestedValues(DataFlow flow, IOperation test)
            => test switch {
                IInvocationOperation { Arguments: [{ Value: var tested }] }
                    when FirstAncestor<IAnonymousFunctionOperation>(test, static _ => true) is { Symbol.Parameters: [var element] } predicate
                        && IsSame(Variable(SkipConversions(tested)), element) => SequenceElements(flow, predicate),
                IInvocationOperation { Arguments: [{ Value: var tested }] } => [tested],
                IMethodReferenceOperation => SequenceElements(flow, test),
                _ => [],
            };

        Diagnostic? DistanceFinding(DataFlow flow, IInvocationOperation distance, IOperation value, IOperation? point)
            => point is not null && UnsetPoint(flow, distance, value, point) is { } member
                ? Diagnostic.Create(Descriptors.UnsetSentinel, value.Syntax.GetLocation(), distance.Syntax, DisplayName(member), "a point at distance zero")
                : null;

        IEnumerable<Diagnostic> DistanceFindings(DataFlow flow, IOperation operation, IOperation value)
            => operation is IBinaryOperation { OperatorKind: var kind } && IsOrdering(kind)
                ? flow.ReachingDefinitions(value).OfType<IInvocationOperation>().Where(distance => IsOneOf(distance.TargetMethod, pointDistances))
                    .SelectMany(distance => (Diagnostic?[])[
                        DistanceFinding(flow, distance, value, distance.Instance),
                        DistanceFinding(flow, distance, value, Argument(distance, 0)),
                    ]).OfType<Diagnostic>()
                : [];

        IEnumerable<Diagnostic> OperandFindings(DataFlow flow, IOperation operation, IOperation value)
            => (UnsetMember(flow, value) is { } member
                ? [Diagnostic.Create(Descriptors.UnsetSentinel, value.Syntax.GetLocation(), operation.Syntax, DisplayName(member), "an ordinary number")]
                : Enumerable.Empty<Diagnostic>()).Concat(DistanceFindings(flow, operation, value));

        return [
            new AnalyzerAction.Operation([OperationKind.Binary, OperationKind.CompoundAssignment, OperationKind.Unary], (operation, analysis)
                => EligibleOperands(operation) is { IsEmpty: false } operands
                    && host.Flow(operation, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                    ? operands.SelectMany(value => OperandFindings(flow, operation, value))
                    : []),
            new AnalyzerAction.MemberReference(tests, (test, analysis)
                => host.Flow(test, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                    && TestedValues(flow, test).Select(value => UnsetMember(flow, value)).OfType<ISymbol>().FirstOrDefault() is { } unset
                    ? [Diagnostic.Create(Descriptors.UnsetSentinel, test.Syntax.GetLocation(), test.Syntax, DisplayName(unset), "an ordinary number")]
                    : []),
        ];
    }

    private static IEnumerable<IMethodSymbol> FloatTests(Compilation compilation, SpecialType special)
        => GetMethods(compilation.GetSpecialType(special), nameof(double.IsNaN), nameof(double.IsInfinity), "IsFinite")
            .Where(method => method.Parameters is [{ Type.SpecialType: var parameter }] && parameter == special);

    private static bool IsSameRead(DataFlow flow, IOperation value, IOperation read)
        => flow.SameOrigin(value, read, static _ => true)
        || (IsSameValue(SkipConversions(read), SkipConversions(value)) && flow.Definitions(SkipConversions(read)).SequenceEqual(flow.Definitions(SkipConversions(value))));

    private static IEnumerable<IOperation> ProjectedElements(IOperation origin, ImmutableArray<ISymbol> projections)
        => origin is IInvocationOperation map && IsOneOf(map.TargetMethod, projections) && Argument(map, 1) is { } selector
            && Lambda(selector) is { } projection && SingleOperation(projection.Body) is { } projected
            ? [projected]
            : RhinoCommonSymbols.InitializedElements(origin);

    private static ImmutableArray<IOperation> EligibleOperands(IOperation operation)
        => operation switch {
            { Type.SpecialType: SpecialType.System_String } => [],
            IBinaryOperation { OperatorMethod: null, OperatorKind: var kind, LeftOperand: var left, RightOperand: var right } when IsOrdering(kind) || IsArithmetic(kind)
                => EligiblePair(left, right),
            ICompoundAssignmentOperation { OperatorMethod: null, OperatorKind: var kind, Target: var target, Value: var value } when IsArithmetic(kind)
                => EligiblePair(target, value),
            IUnaryOperation { OperatorMethod: null, OperatorKind: UnaryOperatorKind.Plus or UnaryOperatorKind.Minus, Operand: var operand } when IsEligible(operand) => [operand],
            _ => [],
        };

    private static ImmutableArray<IOperation> EligiblePair(IOperation first, IOperation second)
        => (IsEligible(first), IsEligible(second)) switch {
            (true, true) => [first, second],
            (true, false) => [first],
            (false, true) => [second],
            (false, false) => [],
        };

    private static bool IsEligible(IOperation operand)
        => SkipConversions(operand) is not (ILiteralOperation or IBinaryOperation or IUnaryOperation)
        && SkipConversions(operand).Type?.SpecialType is SpecialType.System_Double or SpecialType.System_Single or SpecialType.System_Int32;

    private static bool IsOrdering(BinaryOperatorKind kind)
        => kind is BinaryOperatorKind.LessThan or BinaryOperatorKind.LessThanOrEqual or BinaryOperatorKind.GreaterThan or BinaryOperatorKind.GreaterThanOrEqual;

    private static bool IsArithmetic(BinaryOperatorKind kind)
        => kind is BinaryOperatorKind.Add or BinaryOperatorKind.Subtract or BinaryOperatorKind.Multiply or BinaryOperatorKind.Divide or BinaryOperatorKind.Remainder;
}

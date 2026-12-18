using System.Collections.Concurrent;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.FlowAnalysis;
using Microsoft.CodeAnalysis.Operations;
using Taraz.Rhino.RhinoCommon;

namespace Taraz.Rhino.Grasshopper;

// --- [MODELS] --------------------------------------------------------------------------

file sealed record ParameterLayout(ImmutableArray<(ImmutableArray<ISymbol> Accesses, ITypeSymbol? Item)> Slots, bool IsComplete) {
    internal static readonly ParameterLayout s_unknown = new([], IsComplete: false);
}

file sealed record ParameterSegment((int Start, bool IsExact) Position, ParameterLayout Layout) {
    internal int End => Position.Start + Layout.Slots.Length;

    internal (int Start, bool IsExact) NextPosition => Layout.IsComplete ? (End, Position.IsExact) : (Position.Start, false);

    internal bool MayShift(int slot) => Position.IsExact ? !Layout.IsComplete && End <= slot : Position.Start <= slot;
}

// --- [SERVICES] ------------------------------------------------------------------------

file sealed class ParameterLayouts(CompilationStart host, GrasshopperSymbols sdk) {
    private readonly ConcurrentDictionary<IParameterSymbol, Lazy<ParameterLayout>> _layouts = new(SymbolEqualityComparer.Default);

    private readonly INamedTypeSymbol? _access = host.Type("T:Grasshopper2.Parameters.Access");

    private readonly INamedTypeSymbol? _typedParameter = host.Type("T:Grasshopper2.Parameters.Parameter`1");

    private readonly ImmutableArray<ISymbol> _treeAccess = host.Members("F:Grasshopper2.Parameters.Access.Tree");

    private readonly ImmutableArray<ISymbol> _topologicalAdders = host.Members("M:Grasshopper2.Components.InputAdder.AddTopological(System.String,System.String,System.String)");

    private readonly ImmutableArray<ISymbol> _fluentSetters = host.Members("O:Grasshopper2.Parameters.Parameter`1.Set");

    private readonly ImmutableArray<ISymbol> _accessOverrides = host.Members("O:Grasshopper2.Parameters.AbstractParameter.OverrideAccess");

    internal ParameterLayout LayoutOf(IParameterSymbol adder, CancellationToken token) => _layouts.GetOrAdd(adder, entry => new Lazy<ParameterLayout>(() => Compute(entry, [], token))).Value;

    private ParameterLayout Compute(IParameterSymbol adder, ImmutableArray<ISymbol> callers, CancellationToken token)
        => !IsOneOf(adder, callers) && adder.ContainingSymbol.DeclaringSyntaxReferences.FirstOrDefault()?.GetSyntax(token) is { } syntax
            && host.Operation(syntax, token) is IMethodBodyOperation { Parent: null } body
                ? Read(adder, body, callers.Add(adder), token)
                : ParameterLayout.s_unknown;

    private ParameterLayout Read(IParameterSymbol adder, IMethodBodyOperation body, ImmutableArray<ISymbol> callers, CancellationToken token) {
        DataFlow flow = host.Flow(body, ControlFlowGraph.Create(body, token), token);
        ITypeSymbol? regularAdder = sdk.RegularAdders.OfType<IPropertySymbol>().FirstOrDefault(property => IsSame(property.ContainingType, adder.Type))?.Type;
        bool IsAdderType(ITypeSymbol? type) => IsSame(type, adder.Type) || (regularAdder is not null && IsSame(type, regularAdder));

        ImmutableArray<(IOperation Operation, ImmutableArray<IOperation> Adders)> steps = [
            .. from value in body.Descendants()
               where IsAdderType(value.Type)
               let user = ExplicitParent(value)
               where user is not (IVariableInitializerOperation or IPropertyReferenceOperation)
               group value by (user is IArgumentOperation { Parent: { } call } ? call : user) ?? value into step
               orderby step.Key.Syntax.Span.End
               select (step.Key, step.ToImmutableArray()),
        ];
        ImmutableArray<(IInvocationOperation Call, ImmutableArray<IOperation> Parameters)> additions = [
            .. from call in steps.Select(static step => step.Operation).OfType<IInvocationOperation>()
               where IsAdderType(call.TargetMethod.ContainingType) && call.TargetMethod is { MethodKind: MethodKind.Ordinary, IsStatic: false }
               select (call, call.Arguments.Where(argument => IsSame(argument.Parameter?.Type, sdk.Parameter)).SelectMany(argument => Origins(argument.Value)).ToImmutableArray()),
        ];
        ImmutableArray<(ImmutableHashSet<SyntaxNode> Parameters, IOperation Variability)> assignments = [
            .. from assignment in body.Descendants().OfType<ISimpleAssignmentOperation>()
               where IsOneOf(TargetSymbol(assignment.Target), sdk.AccessVariability)
               let parameters = (assignment.Target as IPropertyReferenceOperation)?.Instance switch {
                   null => [],
                   IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ImplicitReceiver }
                       => [.. Iterate(assignment.Parent, static ancestor => ancestor.Parent).OfType<IObjectCreationOperation>().Take(1)],
                   var parameter => Origins(parameter),
               }
               select (parameters.Select(static parameter => parameter.Syntax).ToImmutableHashSet(), assignment.Value),
        ];
        ImmutableHashSet<SyntaxNode> added = [
            .. additions.Select(static addition => addition.Call.Syntax),
            .. additions.SelectMany(static addition => addition.Parameters).Select(static parameter => parameter.Syntax),
        ];
        if (steps.Any(static step => IsInside<IAnonymousFunctionOperation>(step.Operation) || IsInside<ILocalFunctionOperation>(step.Operation))
            || body.Descendants().Any(part => IsOneOf(TargetSymbol(part), _accessOverrides))
            || assignments.Any(assignment => assignment.Parameters.IsEmpty || !assignment.Parameters.IsSubsetOf(added)))
            return ParameterLayout.s_unknown;

        ImmutableDictionary<SyntaxNode, (ImmutableArray<ISymbol> Accesses, ITypeSymbol? Item)> slots = additions.ToImmutableDictionary(
            static addition => addition.Call.Syntax, addition => (Accesses(addition.Call, addition.Parameters), Item(addition.Call)));
        ImmutableHashSet<IOperation> operations = [.. steps.Select(static step => step.Operation)];
        ImmutableDictionary<IOperation, ParameterSegment> segments = steps.Aggregate(
            ImmutableDictionary<IOperation, ParameterSegment>.Empty,
            (earlier, step) => earlier.Add(step.Operation, new(Position(step.Operation, earlier), Layout(step.Operation, step.Adders))));

        return new([
            .. from index in Enumerable.Range(0, segments.Values.Select(static segment => segment.End).DefaultIfEmpty(0).Max())
               let candidates = segments.Values.Any(segment => segment.MayShift(index)) ? [] : segments.Values
                   .Where(segment => segment.Position.Start <= index && index < segment.End).Select(segment => segment.Layout.Slots[index - segment.Position.Start]).ToImmutableArray()
               select candidates is [var first, ..]
                   ? (candidates.All(slot => slot.Accesses.SequenceEqual(first.Accesses, SymbolEqualityComparer.Default)) ? first.Accesses : [],
                       candidates.All(slot => SymbolEqualityComparer.Default.Equals(slot.Item, first.Item)) ? first.Item : null)
                   : ([], null),
        ], Position(body, segments).IsExact);

        ImmutableArray<IOperation> Origins(IOperation value)
            => flow.ReachingDefinitions(value, step => step is IInvocationOperation { Instance: { } parameter, TargetMethod: var method } && IsOneOf(method, _fluentSetters) ? parameter : null);

        ImmutableArray<ISymbol> Accesses(IInvocationOperation call, ImmutableArray<IOperation> parameters) {
            ImmutableArray<IArgumentOperation> arguments = parameters is [IObjectCreationOperation creation] && InAssemblyOf(creation.Constructor, sdk.Parameter) ? creation.Arguments : call.Arguments;
            ImmutableArray<ISymbol> declared = IsOneOf(call.TargetMethod, _topologicalAdders) ? _treeAccess
                : arguments.FirstOrDefault(argument => IsSame(argument.Parameter?.Type, _access))?.Value.ConstantValue is { HasValue: true, Value: { } value }
                    ? [.. sdk.Reads.Select(static row => row.Access).Where(access => access is IFieldSymbol { ConstantValue: { } constant } && constant.Equals(value))]
                    : [];
            return assignments.RemoveAll(assignment => !assignment.Parameters.Contains(call.Syntax) && !parameters.Any(parameter => assignment.Parameters.Contains(parameter.Syntax))) switch {
                [] => declared,
                [(_, { ConstantValue: { HasValue: true, Value: { } variability } })]
                    when sdk.VariabilityAccesses.FirstOrDefault(row => row.Value.Equals(variability)).Accesses is { IsDefault: false } accesses => accesses.IsEmpty ? declared : accesses,
                _ => [],
            };
        }

        ITypeSymbol? Item(IInvocationOperation call)
            => BaseTypesAndSelf((call.Arguments.FirstOrDefault(argument => IsSame(argument.Parameter?.Type, sdk.Parameter))?.Value is { } parameter ? SkipConversions(parameter) : call).Type)
                .OfType<INamedTypeSymbol>().FirstOrDefault(type => IsSame(type, _typedParameter))?.TypeArguments[0];

        ParameterLayout Layout(IOperation operation, ImmutableArray<IOperation> adders)
            => operation switch {
                _ when !adders.All(value => flow.ReachingDefinitions(
                        value, step => step is IPropertyReferenceOperation { Instance: { } owner, Property: var property } && IsOneOf(property, sdk.RegularAdders) ? owner : null)
                    is { IsEmpty: false } origins && origins.All(origin => IsSame(Variable(origin), adder))) => ParameterLayout.s_unknown,
                IInvocationOperation call when slots.TryGetValue(call.Syntax, out (ImmutableArray<ISymbol> Accesses, ITypeSymbol? Item) slot) => new([slot], IsComplete: true),
                IInvocationOperation { IsVirtual: false, Arguments: var arguments }
                    when arguments.RemoveAll(argument => !IsAdderType(argument.Value.Type)) is [{ Parameter.OriginalDefinition: { } forwarded }] => Compute(forwarded, callers, token),
                _ => ParameterLayout.s_unknown,
            };

        (int Start, bool IsExact) Position(IOperation site, ImmutableDictionary<IOperation, ParameterSegment> earlier) {
            (ImmutableArray<IOperation> nearest, bool isFromEntry) = flow.Before(site, operations.Contains);
            ImmutableHashSet<(int Start, bool IsExact)> positions = [
                .. nearest.Select(operation => earlier.GetValueOrDefault(operation)?.NextPosition ?? (0, false)),
                .. Enumerable.Repeat((0, true), isFromEntry ? 1 : 0),
            ];
            return positions is { Count: 1 } ? positions.Single() : (positions.Select(static position => position.Start).DefaultIfEmpty(0).Min(), false);
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class MutatedInputRule() : CompilationStartAnalyzer(Descriptors.MutatedInput) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        GrasshopperSymbols grasshopper = host.Table(static host => new GrasshopperSymbols(host));
        RhinoCommonSymbols rhino = host.Table(static host => new RhinoCommonSymbols(host));
        if (grasshopper.DataAccess is null || rhino.Geometry is not { } geometry) return [];

        ImmutableArray<ISymbol> reads = [.. grasshopper.Reads.SelectMany(static row => row.Members), .. host.Members("O:Grasshopper2.Components.IDataAccess.GetItem")];
        ImmutableArray<ISymbol> morphs = host.Members("O:Grasshopper2.Types.Shapes.Deform.ToMorph");
        INamedTypeSymbol? morph = host.Type("T:Rhino.Geometry.SpaceMorph");
        ImmutableArray<ISymbol> copyingLists = host.Members("T:Rhino.Geometry.Collections.BrepCurveList", "T:Rhino.Geometry.Collections.BrepSurfaceList");
        ImmutableArray<ISymbol> directBrepLists = host.Members("T:Rhino.Geometry.Collections.BrepEdgeList", "T:Rhino.Geometry.Collections.BrepTrimList");
        ImmutableArray<ISymbol> elements = host.Members("P:Rhino.Geometry.Collections.BrepFaceList.Item(System.Int32)",
            "P:Rhino.Geometry.Collections.BrepLoopList.Item(System.Int32)", "P:Rhino.Geometry.Collections.BrepVertexList.Item(System.Int32)");
        ImmutableArray<ISymbol> directBrepElements = host.Members(
            "P:Rhino.Geometry.Collections.BrepEdgeList.Item(System.Int32)", "P:Rhino.Geometry.Collections.BrepTrimList.Item(System.Int32)");
        ImmutableArray<ISymbol> directBrepMethods = host.Members(
            "O:Rhino.Geometry.BrepTrim.SetTolerances", "O:Rhino.Geometry.BrepTrim.SetTrimCurve", "O:Rhino.Geometry.BrepEdge.SetEdgeCurve");
        ImmutableArray<ISymbol> directBrepEdits = [.. directBrepMethods, .. host.Members("P:Rhino.Geometry.BrepTrim.TrimType", "P:Rhino.Geometry.BrepTrim.IsoStatus")];
        ImmutableArray<ISymbol> views = [
            .. host.Members([
                "O:Grasshopper2.Data.IPear.Item", "O:Grasshopper2.Data.Pear`1.Item", "P:Grasshopper2.Data.ITwig.Item(System.Int32)", "P:Grasshopper2.Data.Twig`1.Item(System.Int32)",
                .. from twig in ImmutableArray.Create("ITwig", "Twig`1")
                   from view in ImmutableArray.Create("Items", "NonNullItems", "Pears", "NonNullPears")
                   select $"P:Grasshopper2.Data.{twig}.{view}",
                .. from tree in ImmutableArray.Create("ITree", "Tree`1")
                   from view in ImmutableArray.Create("Twigs", "Items", "Pears", "AllTwigs", "AllItems", "NonNullItems", "AllPears", "NonNullPears")
                   select $"P:Grasshopper2.Data.{tree}.{view}",
                "O:Grasshopper2.Data.ITwig.ItemAt", "O:Grasshopper2.Data.ITwig.ToPearArray", "O:Grasshopper2.Data.Twig`1.ItemAt",
                "O:Grasshopper2.Data.Twig`1.ToItemArray", "O:Grasshopper2.Data.Twig`1.ToPearArray",
            ]),
            .. from accessor in host.Members(
                   "T:Grasshopper2.Data.ITwigAccessor", "T:Grasshopper2.Data.ITwigAccessor`1",
                   "T:Grasshopper2.Data.IItemAccessor", "T:Grasshopper2.Data.IItemAccessor`1",
                   "T:Grasshopper2.Data.IPearAccessor", "T:Grasshopper2.Data.IPearAccessor`1").OfType<INamedTypeSymbol>()
               from indexer in accessor.GetMembers(WellKnownMemberNames.Indexer)
               select indexer,
        ];

        return [
            new AnalyzerAction.MemberReference([.. rhino.GeometryEdits, .. rhino.ComponentEdits, .. directBrepMethods], (operation, analysis)
                => operation is IInvocationOperation { Instance: { } receiver } ? Mutation(operation, receiver, analysis) : []),
            new AnalyzerAction.Operation([OperationKind.PropertyReference], (operation, analysis)
                => operation is IPropertyReferenceOperation { Instance: { } receiver, Property: var property } && InAssemblyOf(property, geometry) && IsWrite(operation)
                    && (InheritsFrom(receiver.Type, geometry) || IsOneOf(property.ContainingType, rhino.Components) || (morph is not null && InheritsFrom(receiver.Type, morph)))
                        ? Mutation(operation, receiver, analysis)
                        : []),
        ];

        IEnumerable<Diagnostic> Mutation(IOperation operation, IOperation receiver, OperationAnalysisContext analysis) {
            DataFlow flow = host.Flow(operation, analysis.GetControlFlowGraph(), analysis.CancellationToken);
            bool editsBrepDirect = IsOneOf(TargetSymbol(operation), directBrepEdits);
            return flow.ReachingDefinitions(receiver, step => Container(step, flow, editsBrepDirect)).Select(origin => origin switch {
                IArgumentOperation { Parameter.RefKind: RefKind.Out, Parent: IInvocationOperation { TargetMethod: var read } } when HasContract(read, reads) => read,
                IInvocationOperation { TargetMethod: var conversion } when IsOneOf(conversion, morphs) => conversion,
                _ => null,
            }).OfType<IMethodSymbol>().Take(1).Select(source => Diagnostic.Create(Descriptors.MutatedInput, NameLocation(operation), TargetSymbol(operation) switch {
                IPropertySymbol { IsIndexer: true } indexer => indexer.ContainingType.Name,
                var member => member?.Name,
            }, source.Name));
        }

        IOperation? Container(IOperation value, DataFlow flow, bool editsBrepDirect)
            => value switch {
                IVariableDeclaratorOperation { Parent: IForEachLoopOperation { Collection: var items } }
                    when !IsOneOf(SkipConversions(items).Type, copyingLists) && (editsBrepDirect || !IsOneOf(SkipConversions(items).Type, directBrepLists)) => items,
                IArrayElementReferenceOperation { ArrayReference: var items } when flow.Before(value, step => step is ISimpleAssignmentOperation { Target: var target }
                    && target != value && OperationShape.Equivalent(target, value)) is var (assignments, isFromEntry)
                    => isFromEntry ? items : assignments is [ISimpleAssignmentOperation { Value: var element }] ? element : null,
                IPropertyReferenceOperation { Instance: { } items, Property: var property }
                    when IsOneOf(property.Type, rhino.Components) || IsOneOf(property, elements)
                        || (editsBrepDirect && IsOneOf(property, directBrepElements)) || HasContract(property, views) => items,
                IInvocationOperation { Instance: { } items, TargetMethod: var method } when HasContract(method, views) => items,
                _ => null,
            };

        static bool HasContract(ISymbol member, ImmutableArray<ISymbol> contracts) => OverriddenOrImplementedMembers(member).Any(contract => IsOneOf(contract, contracts));
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class MismatchedAccessRule() : CompilationStartAnalyzer(Descriptors.MismatchedAccess, Descriptors.MismatchedItem) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        GrasshopperSymbols sdk = host.Table(static host => new GrasshopperSymbols(host));
        if (sdk.DataAccess is null || (sdk.Reads.IsEmpty && sdk.Writes.IsEmpty)) return [];

        ParameterLayouts layouts = new(host, sdk);
        ImmutableArray<ISymbol> accessTests = host.Members("O:Grasshopper2.Components.IDataAccess.AccessIn", "O:Grasshopper2.Components.IDataAccess.AccessOut");
        return [
            Rule(sdk.InputDeclarations, sdk.Reads, accessTests.FirstOrDefault()),
            Rule(sdk.OutputDeclarations, sdk.Writes, accessTests.LastOrDefault()),
        ];

        AnalyzerAction Rule(ImmutableArray<ISymbol> declarations, ImmutableArray<(ISymbol Access, ISymbol Preferred, ImmutableArray<ISymbol> Members)> rows, ISymbol? accessTest) {
            ILookup<ISymbol, ISymbol> accesses = rows.SelectMany(static row => row.Members.Select(member => (Member: member, row.Access)))
                .ToLookup(static row => row.Member, static row => row.Access, SymbolEqualityComparer.Default);
            return new AnalyzerAction.MemberReference([.. accesses.Select(static group => group.Key)], (operation, analysis)
                => operation is IInvocationOperation { Instance: { } receiver } call && Argument(call, 0) is { ConstantValue: { HasValue: true, Value: int and >= 0 and var index } }
                    && analysis.ContainingSymbol is IMethodSymbol method && OverriddenMembersAndSelf(method).Any(member => IsOneOf(member, sdk.Processes))
                    && method.Parameters.FirstOrDefault(parameter => IsSame(parameter.Type, sdk.DataAccess)) is { } dataAccess
                    && OverriddenOrImplementedMembers(call.TargetMethod).Select(OriginalDeclaration).FirstOrDefault(accesses.Contains) is { } member
                    && BaseTypesAndSelf(method.ContainingType).SelectMany(type => declarations.SelectMany(declaration => type.GetMembers(declaration.Name))).OfType<IMethodSymbol>()
                        .FirstOrDefault(declared => OverriddenMembersAndSelf(declared).Any(overridden => IsOneOf(overridden, declarations))) is { Parameters: [var adder] }
                    && layouts.LayoutOf(adder.OriginalDefinition, analysis.CancellationToken).Slots.ElementAtOrDefault(index) is { Accesses.IsDefault: false } slot
                    && Mismatch(call, member, index, slot) is { } mismatch
                    && host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken).ReachingDefinitions(receiver) is { IsEmpty: false } origins
                    && origins.All(origin => IsSame(Variable(origin), dataAccess))
                        ? [mismatch]
                        : []);

            Diagnostic? Mismatch(IInvocationOperation call, ISymbol member, int index, (ImmutableArray<ISymbol> Accesses, ITypeSymbol? Item) slot)
                => slot.Accesses.FirstOrDefault(access => !accesses[member].Contains(access, SymbolEqualityComparer.Default)) switch {
                    { } when Root(call).Descendants().Any(part => IsOneOf(TargetSymbol(part), accessTests)) => null,
                    { } access when (slot.Accesses.Length is 1 ? rows.FirstOrDefault(row => IsSame(row.Access, access)).Preferred : accessTest) is { } preferred
                        => Diagnostic.Create(Descriptors.MismatchedAccess, NameLocation(call), call.TargetMethod.Name, index, access.Name, preferred.Name),
                    null when IsSame(member, sdk.Reads.FirstOrDefault().Preferred) && call.TargetMethod.TypeArguments is [var type] && slot.Item is { } item && !CanRead(item, type)
                        => Diagnostic.Create(Descriptors.MismatchedItem, NameLocation(call), type.ToDisplayString(s_displayFormat), index, item.ToDisplayString(s_displayFormat)),
                    _ => null,
                };
        }

        bool CanRead(ITypeSymbol item, ITypeSymbol type)
            => !IsClosed(item) || !IsClosed(type) || (item.IsValueType, type.IsValueType) switch {
                (true, true) => SymbolEqualityComparer.Default.Equals(UnwrapNullable(item), UnwrapNullable(type))
                    || (item.SpecialType is SpecialType.System_Int32 && type.TypeKind is TypeKind.Enum),
                (true, false) => UnwrapNullable(item) is var value
                    && (type.SpecialType is SpecialType.System_Object or SpecialType.System_ValueType
                        || (value.TypeKind is TypeKind.Enum && type.SpecialType is SpecialType.System_Enum)
                        || value.AllInterfaces.Any(contract => SymbolEqualityComparer.Default.Equals(contract, type))),
                (false, true) => item is { TypeKind: TypeKind.Interface } or { SpecialType: SpecialType.System_Object or SpecialType.System_ValueType or SpecialType.System_Enum },
                (false, false) => host.Compilation.ClassifyCommonConversion(item, type) is not { IsIdentity: false, IsReference: false },
            };

        static ITypeSymbol UnwrapNullable(ITypeSymbol type)
            => type is INamedTypeSymbol { OriginalDefinition.SpecialType: SpecialType.System_Nullable_T, TypeArguments: [var value] } ? value : type;

        static bool IsClosed(ITypeSymbol type)
            => type switch {
                INamedTypeSymbol { TypeKind: not (TypeKind.Error or TypeKind.Dynamic) } named => named.TypeArguments.All(IsClosed),
                IArrayTypeSymbol array => IsClosed(array.ElementType),
                _ => false,
            };
    }
}

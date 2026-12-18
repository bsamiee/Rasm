using System.Collections.Concurrent;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.FlowAnalysis;
using Microsoft.CodeAnalysis.Operations;
using Taraz.Rhino.RhinoCommon;

namespace Taraz.Rhino.Grasshopper;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class MutatedInputRule() : CompilationStartAnalyzer(Descriptors.MutatedInput) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        GrasshopperSymbols grasshopper = host.Table(static held => new GrasshopperSymbols(held));
        RhinoCommonSymbols rhino = host.Table(static held => new RhinoCommonSymbols(held));
        if (grasshopper.DataAccess is null || rhino.Geometry is not { } geometry)
            return [];

        ImmutableArray<ISymbol> reads = [.. grasshopper.Reads.SelectMany(static row => row.Members), .. host.Members("O:Grasshopper2.Components.IDataAccess.GetItem")];
        ImmutableArray<ISymbol> morphs = host.Members("O:Grasshopper2.Types.Shapes.Deform.ToMorph");
        INamedTypeSymbol? morph = host.Type("T:Rhino.Geometry.SpaceMorph");
        ImmutableArray<ISymbol> copied = host.Members("T:Rhino.Geometry.Collections.BrepCurveList", "T:Rhino.Geometry.Collections.BrepSurfaceList",
            "T:Rhino.Geometry.Collections.BrepEdgeList", "T:Rhino.Geometry.Collections.BrepTrimList");
        ImmutableArray<ISymbol> elements = host.Members("P:Rhino.Geometry.Collections.BrepFaceList.Item(System.Int32)",
            "P:Rhino.Geometry.Collections.BrepLoopList.Item(System.Int32)", "P:Rhino.Geometry.Collections.BrepVertexList.Item(System.Int32)");
        ImmutableArray<ISymbol> views = host.Members([
            "O:Grasshopper2.Data.IPear.Item", "O:Grasshopper2.Data.Pear`1.Item", "P:Grasshopper2.Data.ITwig.Item(System.Int32)", "P:Grasshopper2.Data.Twig`1.Item(System.Int32)",
            "P:Grasshopper2.Data.Twig`1.Items", "P:Grasshopper2.Data.Twig`1.NonNullItems", "P:Grasshopper2.Data.Twig`1.Pears", "P:Grasshopper2.Data.Twig`1.NonNullPears",
            .. from tree in ImmutableArray.Create("ITree", "Tree`1")
               from view in ImmutableArray.Create("Twigs", "Items", "Pears", "AllTwigs", "AllItems", "NonNullItems", "AllPears", "NonNullPears")
               select $"P:Grasshopper2.Data.{tree}.{view}",
            "O:Grasshopper2.Data.ITwig.ItemAt", "O:Grasshopper2.Data.ITwig.ToPearArray", "O:Grasshopper2.Data.Twig`1.ItemAt",
            "O:Grasshopper2.Data.Twig`1.ToItemArray", "O:Grasshopper2.Data.Twig`1.ToPearArray",
        ]);
        void Report(IOperation operation, IOperation receiver, string edited, OperationAnalysisContext analysis) {
            DataFlow flow = host.Flow(operation, analysis.GetControlFlowGraph(), analysis.CancellationToken);
            IOperation? Forward(IOperation held)
                => held switch {
                    IVariableDeclaratorOperation { Parent: IForEachLoopOperation { Collection: var items } } when !IsOneOf(SkipConversions(items).Type, copied) => items,
                    IArrayElementReferenceOperation { ArrayReference: var items } => flow.Before(held, stored => stored is ISimpleAssignmentOperation { Target: var target }
                            && target != held && OperationShape.Equivalent(target, held)) switch {
                                (_, true) => items,
                                ([ISimpleAssignmentOperation { Value: var value }], _) => value,
                                _ => null,
                            },
                    IPropertyReferenceOperation { Instance: { } items, Property: var property }
                        when IsOneOf(property.Type, rhino.Components) || IsOneOf(property, elements) || OverriddenOrImplementedMembers(property).Any(member => IsOneOf(member, views)) => items,
                    IInvocationOperation { Instance: { } items, TargetMethod: var method } when OverriddenOrImplementedMembers(method).Any(member => IsOneOf(member, views)) => items,
                    _ => null,
                };

            IMethodSymbol? source = flow.ReachingDefinitions(receiver, Forward).Select(origin => origin switch {
                IArgumentOperation { Parameter.RefKind: RefKind.Out, Parent: IInvocationOperation { TargetMethod: var read } }
                    when OverriddenOrImplementedMembers(read).Any(member => IsOneOf(member, reads)) => read,
                IInvocationOperation { TargetMethod: var made } when IsOneOf(made, morphs) => made,
                _ => null,
            }).FirstOrDefault(static method => method is not null);
            if (source is not null)
                analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.MutatedInput, NameLocation(operation), edited, source.Name));
        }

        return [
            new AnalyzerAction.MemberReference([.. rhino.GeometryEdits, .. rhino.ComponentEdits], (found, analysis) => {
                if (found is IInvocationOperation { Instance: { } receiver } call)
                    Report(call, receiver, call.TargetMethod.Name, analysis);
            }),
            new AnalyzerAction.Operation([OperationKind.PropertyReference], (found, analysis) => {
                if (found is IPropertyReferenceOperation { Instance: { } receiver, Property: var property }
                    && InAssemblyOf(property, geometry) && IsWrite(found)
                    && (InheritsFrom(receiver.Type, geometry) || IsOneOf(property.ContainingType, rhino.Components) || (morph is not null && InheritsFrom(receiver.Type, morph))))
                    Report(found, receiver, property.IsIndexer ? property.ContainingType.Name : property.Name, analysis);
            }),
        ];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class MismatchedAccessRule() : CompilationStartAnalyzer(Descriptors.MismatchedAccess, Descriptors.MismatchedItem) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        GrasshopperSymbols sdk = host.Table(static held => new GrasshopperSymbols(held));
        if (sdk is not { DataAccess: { } data, Reads: [{ Access.ContainingType: { } accessType }, ..] })
            return [];

        ImmutableArray<ISymbol> topological = host.Members("M:Grasshopper2.Components.InputAdder.AddTopological(System.String,System.String,System.String)");
        ImmutableArray<ISymbol> tree = host.Members("F:Grasshopper2.Parameters.Access.Tree");
        INamedTypeSymbol? typed = host.Type("T:Grasshopper2.Parameters.Parameter`1");
        ImmutableArray<ISymbol> fluent = host.Members("O:Grasshopper2.Parameters.Parameter`1.Set");
        ImmutableArray<ISymbol> overrides = host.Members("O:Grasshopper2.Parameters.AbstractParameter.OverrideAccess");
        ImmutableArray<ISymbol> queries = host.Members("O:Grasshopper2.Components.IDataAccess.AccessIn", "O:Grasshopper2.Components.IDataAccess.AccessOut");
        ConcurrentDictionary<IParameterSymbol, Layout> layouts = new(SymbolEqualityComparer.Default);

        Layout Declared(IParameterSymbol adder, ImmutableArray<ISymbol> callers, CancellationToken cancel)
            => IsOneOf(adder, callers) || adder.ContainingSymbol.DeclaringSyntaxReferences.FirstOrDefault()?.GetSyntax(cancel) is not { } syntax
                || host.Operation(syntax, cancel) is not IMethodBodyOperation { Parent: null } body
                ? Layout.s_open
                : layouts.GetOrAdd(adder, held => Read(held, body, callers.Add(held), cancel));

        Layout Read(IParameterSymbol adder, IMethodBodyOperation body, ImmutableArray<ISymbol> callers, CancellationToken cancel) {
            DataFlow flow = host.Flow(body, ControlFlowGraph.Create(body, cancel), cancel);
            ImmutableArray<IOperation> Origins(IOperation value)
                => flow.ReachingDefinitions(value, held => held is IInvocationOperation { Instance: { } set, TargetMethod: var method } && IsOneOf(method, fluent) ? set : null);
            bool Received(IOperation value) => flow.ReachingDefinitions(value) is { IsEmpty: false } origins && origins.All(origin => IsSame(Variable(origin), adder));

            ImmutableArray<(IOperation Step, ImmutableArray<IOperation> Adders)> steps = [
                .. body.Descendants().Where(held => IsSame(held.Type, adder.Type)).Select(static held => (Held: held, User: ExplicitParent(held)))
                    .Where(static use => use.User is not (IVariableInitializerOperation or IPropertyReferenceOperation))
                    .GroupBy(static use => (use.User is IArgumentOperation { Parent: { } call } ? call : use.User) ?? use.Held, static use => use.Held)
                    .OrderBy(static group => group.Key.Syntax.Span.End).Select(static group => (group.Key, group.ToImmutableArray())),
            ];
            ImmutableDictionary<SyntaxNode, IInvocationOperation> added = steps.Select(static step => step.Step).OfType<IInvocationOperation>()
                .Where(call => IsSame(call.TargetMethod.ContainingType, adder.Type) && call.TargetMethod is { MethodKind: MethodKind.Ordinary, IsStatic: false })
                .SelectMany(call => call.Arguments.Where(argument => IsSame(argument.Parameter?.Type, sdk.Parameter)).SelectMany(argument => Origins(argument.Value)).Prepend(call)
                    .Select(made => (made.Syntax, Call: call)))
                .GroupBy(static made => made.Syntax).ToImmutableDictionary(static group => group.Key, static group => group.First().Call);
            ImmutableArray<(ImmutableArray<IOperation> Origins, IOperation Value)> varied = [
                .. from assignment in body.Descendants().OfType<ISimpleAssignmentOperation>()
                   where assignment.Target is IPropertyReferenceOperation && IsOneOf(TargetSymbol(assignment.Target), sdk.Variability)
                   let holder = (assignment.Target as IPropertyReferenceOperation)?.Instance
                   select (holder is IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ImplicitReceiver }
                       ? [.. Iterate(assignment.Parent, static held => held.Parent).OfType<IObjectCreationOperation>().Take(1)]
                       : holder is null ? [] : Origins(holder), assignment.Value),
            ];
            if (steps.Any(static step => IsInside<IAnonymousFunctionOperation>(step.Step) || IsInside<ILocalFunctionOperation>(step.Step))
                || body.Descendants().Any(held => IsOneOf(TargetSymbol(held), overrides))
                || varied.Any(write => write.Origins.IsEmpty || write.Origins.Any(origin => !added.ContainsKey(origin.Syntax))))
                return Layout.s_open;

            ImmutableArray<ISymbol> Admitted(IInvocationOperation call) {
                IObjectCreationOperation? made = call.Arguments.Where(argument => IsSame(argument.Parameter?.Type, sdk.Parameter))
                    .SelectMany(argument => Origins(argument.Value)).ToImmutableArray() is [IObjectCreationOperation creation] && InAssemblyOf(creation.Constructor, sdk.Parameter)
                    ? creation : null;
                ImmutableArray<ISymbol> declared = IsOneOf(call.TargetMethod, topological) ? tree
                    : (made?.Arguments ?? call.Arguments).FirstOrDefault(argument => IsSame(argument.Parameter?.Type, accessType))?.Value.ConstantValue is { HasValue: true, Value: { } mode }
                        ? [.. sdk.Reads.Select(static read => read.Access).Where(access => access is IFieldSymbol { ConstantValue: { } value } && value.Equals(mode))]
                        : [];
                return varied.RemoveAll(write => !write.Origins.Any(origin => added[origin.Syntax] == call)) switch {
                    [] => declared,
                    [(_, { ConstantValue: { HasValue: true, Value: { } variability } })]
                        => sdk.Variabilities.Where(mode => mode.Value.Equals(variability)).Select(static mode => mode.Accesses).FirstOrDefault() switch {
                            { IsDefault: true } => [],
                            { IsEmpty: true } => declared,
                            var admitted => admitted,
                        },
                    _ => [],
                };
            }

            ITypeSymbol? Item(IInvocationOperation call)
                => BaseTypesAndSelf((call.Arguments.FirstOrDefault(argument => IsSame(argument.Parameter?.Type, sdk.Parameter))?.Value is { } given ? SkipConversions(given) : call).Type)
                    .OfType<INamedTypeSymbol>().FirstOrDefault(held => IsSame(held, typed))?.TypeArguments[0];

            Layout Segment(IOperation step, ImmutableArray<IOperation> adders)
                => step is not IInvocationOperation call || !adders.All(Received) ? Layout.s_open
                    : added.ContainsKey(call.Syntax) ? new([(Admitted(call), Item(call))], Closed: true)
                    : call is { IsVirtual: false, Arguments: var given }
                        && given.RemoveAll(argument => !IsSame(argument.Value.Type, adder.Type)) is [{ Parameter.OriginalDefinition: var forwarded }]
                        ? Declared(forwarded, callers, cancel)
                    : Layout.s_open;

            ImmutableHashSet<IOperation> known = [.. steps.Select(static step => step.Step)];
            (int Least, bool Exact) Start(IOperation site, ImmutableDictionary<IOperation, (int Least, bool Exact, Layout Segment)> placed) {
                (ImmutableArray<IOperation> nearest, bool fromEntry) = flow.Before(site, known.Contains);
                ImmutableArray<(int End, bool Exact)> arriving = [
                    .. nearest.Select(prior => placed.TryGetValue(prior, out (int Least, bool Exact, Layout Segment) before)
                        ? (before.Segment.Closed ? before.Least + before.Segment.Slots.Length : before.Least, before.Exact && before.Segment.Closed)
                        : (0, false)),
                    .. fromEntry ? [(0, true)] : ImmutableArray<(int, bool)>.Empty,
                ];
                int least = arriving.Select(static row => row.End).DefaultIfEmpty(0).Min();
                return (least, !arriving.IsEmpty && arriving.All(row => row.Exact && row.End == least));
            }

            ImmutableDictionary<IOperation, (int Least, bool Exact, Layout Segment)> placed = steps.Aggregate(
                ImmutableDictionary<IOperation, (int Least, bool Exact, Layout Segment)>.Empty,
                (before, step) => Start(step.Step, before) is var (least, exact) ? before.Add(step.Step, (least, exact, Segment(step.Step, step.Adders))) : before);
            return new([
                .. Enumerable.Range(0, placed.Values.Select(static held => held.Least + held.Segment.Slots.Length).DefaultIfEmpty(0).Max()).Select(slot
                    => !placed.Values.Any(held => held.Exact ? !held.Segment.Closed && held.Least + held.Segment.Slots.Length <= slot : held.Least <= slot)
                        && placed.Values.Where(held => held.Least <= slot && slot < held.Least + held.Segment.Slots.Length)
                            .Select(held => held.Segment.Slots[slot - held.Least]).ToImmutableArray() is [var first, ..] covering
                            ? (covering.All(held => held.Admitted.SequenceEqual(first.Admitted, SymbolEqualityComparer.Default)) ? first.Admitted : [],
                                covering.All(held => SymbolEqualityComparer.Default.Equals(held.Item, first.Item)) ? first.Item : null)
                            : ([], null)),
            ], Start(body, placed).Exact);
        }

        AnalyzerAction Side(ImmutableArray<ISymbol> declarations, ImmutableArray<(ISymbol Access, ISymbol Fitted, ImmutableArray<ISymbol> Members)> rows, ISymbol? query) {
            ILookup<ISymbol, ISymbol> accepted = rows.SelectMany(static row => row.Members.Select(member => (Member: member, row.Access)))
                .ToLookup(static row => row.Member, static row => row.Access, SymbolEqualityComparer.Default);
            return new AnalyzerAction.MemberReference([.. accepted.Select(static group => group.Key)], (found, analysis) => {
                if (found is not IInvocationOperation { Instance: { } receiver } call || Argument(call, 0) is not { ConstantValue: { HasValue: true, Value: int and >= 0 and var index } }
                    || analysis.ContainingSymbol is not IMethodSymbol method || !OverriddenMembersAndSelf(method).Any(held => IsOneOf(held, sdk.Processes))
                    || method.Parameters.FirstOrDefault(parameter => IsSame(parameter.Type, data)) is not { } input
                    || OverriddenOrImplementedMembers(call.TargetMethod).Select(OriginalDeclaration).FirstOrDefault(accepted.Contains) is not { } used
                    || BaseTypesAndSelf(method.ContainingType).SelectMany(type => declarations.SelectMany(declaration => type.GetMembers(declaration.Name))).OfType<IMethodSymbol>()
                        .FirstOrDefault(held => OverriddenMembersAndSelf(held).Any(member => IsOneOf(member, declarations))) is not { Parameters: [var adder] })
                    return;

                (ImmutableArray<ISymbol> admitted, ITypeSymbol? item) = Declared(adder.OriginalDefinition, [], analysis.CancellationToken).Slots.ElementAtOrDefault(index);
                ISymbol? refused = admitted.IsDefault ? null : admitted.FirstOrDefault(access => !accepted[used].Contains(access, SymbolEqualityComparer.Default));
                Diagnostic? finding = refused is not null
                    ? !Root(call).Descendants().Any(held => IsOneOf(TargetSymbol(held), queries))
                        && (admitted.Length is 1 ? rows.FirstOrDefault(row => IsSame(row.Access, refused)).Fitted : query) is { } fitted
                        ? Diagnostic.Create(Descriptors.MismatchedAccess, NameLocation(call), call.TargetMethod.Name, index, refused.Name, fitted.Name) : null
                    : IsSame(used, sdk.Reads[0].Fitted) && call.TargetMethod.TypeArguments is [var read] && item is not null && Unreadable(item, read)
                        ? Diagnostic.Create(Descriptors.MismatchedItem, NameLocation(call), read.ToDisplayString(s_displayFormat), index, item.ToDisplayString(s_displayFormat)) : null;
                if (finding is not null
                    && host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken).ReachingDefinitions(receiver) is { IsEmpty: false } origins
                    && origins.All(origin => IsSame(Variable(origin), input)))
                    analysis.ReportDiagnostic(finding);
            });
        }

        bool Unreadable(ITypeSymbol held, ITypeSymbol read)
            => Closed(held) && Closed(read) && (held.IsValueType, read.IsValueType) switch {
                (true, true) => !SymbolEqualityComparer.Default.Equals(held, Value(read)) && !(held.SpecialType is SpecialType.System_Int32 && read.TypeKind is TypeKind.Enum),
                (false, true) => held is { TypeKind: not TypeKind.Interface, SpecialType: not (SpecialType.System_Object or SpecialType.System_ValueType or SpecialType.System_Enum) },
                (false, false) => host.Compilation.ClassifyCommonConversion(held, read) is { IsIdentity: false, IsReference: false },
                _ => false,
            };
        static bool Closed(ITypeSymbol type)
            => type switch {
                INamedTypeSymbol { TypeKind: not (TypeKind.Error or TypeKind.Dynamic) } named => named.TypeArguments.All(Closed),
                IArrayTypeSymbol array => Closed(array.ElementType),
                _ => false,
            };
        static ITypeSymbol Value(ITypeSymbol type) => type is INamedTypeSymbol { OriginalDefinition.SpecialType: SpecialType.System_Nullable_T, TypeArguments: [var value] } ? value : type;

        return [
            Side(sdk.InputDeclarations, sdk.Reads, queries.FirstOrDefault()),
            Side(sdk.OutputDeclarations, sdk.Writes, queries.LastOrDefault()),
        ];
    }

    private sealed record Layout(ImmutableArray<(ImmutableArray<ISymbol> Admitted, ITypeSymbol? Item)> Slots, bool Closed) {
        internal static readonly Layout s_open = new([], Closed: false);
    }
}

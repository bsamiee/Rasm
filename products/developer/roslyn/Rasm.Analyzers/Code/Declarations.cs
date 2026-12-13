using System.Collections.Concurrent;
using System.Collections.Immutable;
using System.Text.RegularExpressions;
using Analyzer.Utilities;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Rasm.Analyzers.Code;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class SingleReaderAnalyzer() : RasmAnalyzer(Descriptors.SingleReader, Descriptors.ForwardingProperty, Descriptors.FoldedMember) {
    private readonly record struct Tally(IOperation Read, ISymbol Reader, int Count);

    private static readonly ImmutableArray<string> s_sets = ["System.Collections.Generic.HashSet`1", "System.Collections.Frozen.FrozenSet`1", "System.Collections.Immutable.ImmutableHashSet`1"];

    private static readonly Regex s_word = new("[A-Z]?[a-z0-9]+|[A-Z]+(?![a-z])", RegexOptions.CultureInvariant, TimeSpan.FromSeconds(1));

    protected override GeneratedCodeAnalysisFlags GeneratedCode => GeneratedCodeAnalysisFlags.Analyze;

    protected override void Start(CompilationStartAnalysisContext start) {
        WellKnownTypeProvider types = WellKnownTypeProvider.GetOrCreate(start.Compilation);
        ImmutableArray<INamedTypeSymbol> cells = Cells(start.Compilation);
        ImmutableArray<INamedTypeSymbol> sets = [.. s_sets.Select(types.GetOrCreateTypeByMetadataName).OfType<INamedTypeSymbol>()];
        ImmutableArray<IMethodSymbol> contains = [
            .. sets.SelectMany(static set => Members(set, "Contains")),
            .. Members(types.GetOrCreateTypeByMetadataName("System.Collections.Generic.ICollection`1"), "Contains"),
            .. Members(types.GetOrCreateTypeByMetadataName("System.Collections.Generic.IReadOnlySet`1"), "Contains"),
            .. Declared(start.Compilation, "T:System.Linq.Enumerable", "T:System.MemoryExtensions").OfType<INamedTypeSymbol>()
                .SelectMany(static owner => Members(owner, "Contains")).Where(static method => method.Parameters.Length is 2),
        ];
        ImmutableArray<IMethodSymbol> factories = [
            .. Members(types.GetOrCreateTypeByMetadataName("System.Collections.Frozen.FrozenSet"), "ToFrozenSet"),
            .. Members(types.GetOrCreateTypeByMetadataName("System.Collections.Immutable.ImmutableHashSet"), "ToImmutableHashSet"),
            .. Members(types.GetOrCreateTypeByMetadataName("System.Linq.Enumerable"), "ToHashSet", "ToArray"),
        ];
        static bool Candidate(ISymbol symbol) =>
            symbol is { DeclaredAccessibility: Accessibility.Private, IsImplicitlyDeclared: false, ContainingType.IsExtension: false } && symbol.GetAttributes().IsEmpty && symbol switch {
                IFieldSymbol field => field.IsConst || field is { IsStatic: true, IsReadOnly: true },
                IPropertySymbol property => property is { IsIndexer: false, SetMethod: null, IsVirtual: false, IsAbstract: false, IsOverride: false, ReturnsByRef: false, ReturnsByRefReadonly: false }
                    && (property.IsStatic || !property.ContainingType.IsValueType),
                IMethodSymbol method => method is { MethodKind: MethodKind.Ordinary, IsExtern: false, IsVirtual: false, IsAbstract: false, IsOverride: false, IsExtensionMethod: false, IsPartialDefinition: false, PartialDefinitionPart: null, ReturnsByRef: false, ReturnsByRefReadonly: false }
                    && method.GetReturnTypeAttributes().IsEmpty && method.Parameters.All(static parameter => parameter is { RefKind: RefKind.None, IsParams: false, HasExplicitDefaultValue: false } && parameter.GetAttributes().IsEmpty)
                    && (method.IsStatic || !method.ContainingType.IsValueType),
                _ => false,
            };
        static bool Shaped(SyntaxNode syntax) =>
            syntax switch {
                VariableDeclaratorSyntax { Initializer: not null } or MethodDeclarationSyntax { ExpressionBody: not null } or MethodDeclarationSyntax { Body: not null } or PropertyDeclarationSyntax { ExpressionBody: not null } => true,
                PropertyDeclarationSyntax { AccessorList.Accessors: { Count: 1 } accessors } => accessors[0] is { RawKind: (int)SyntaxKind.GetAccessorDeclaration } and ({ ExpressionBody: not null } or { Body: not null }),
                _ => false,
            };
        ImmutableArray<IOperation> Elements(IOperation value) =>
            Stripped(Chain(value, held => Stripped(held) is IInvocationOperation { Instance: null, Arguments: { IsEmpty: false } arguments, TargetMethod: { } method } && Among(method, factories)
                && arguments[0].Value is { Syntax.Parent: MemberAccessExpressionSyntax } source
                && arguments.Skip(1).All(static argument => argument.Value.ConstantValue is { HasValue: true, Value: null }) ? source : null).Last()) switch {
                    ICollectionExpressionOperation collection => collection.Elements,
                    IArrayCreationOperation { Initializer: { } initializer } => initializer.ElementValues,
                    IObjectCreationOperation { Arguments.IsEmpty: true, Initializer: { } initializer } when initializer.Initializers.All(static added => added is IInvocationOperation { Arguments.Length: 1 }) =>
                        [.. initializer.Initializers.OfType<IInvocationOperation>().Select(static added => added.Arguments[0].Value)],
                    _ => [],
                };
        bool Listed(IFieldSymbol field, IOperation value) =>
            !field.IsConst && Elements(value) is { IsEmpty: false } elements && elements.All(static element => element.ConstantValue.HasValue)
            && (Stripped(value).Type is IArrayTypeSymbol || Among(Stripped(value).Type, sets));
        static bool Literal(IFieldSymbol field, IOperation value) =>
            value is ILiteralOperation or IUnaryOperation { Operand: ILiteralOperation } or IFieldReferenceOperation { Field.IsConst: true } && SymbolEqualityComparer.Default.Equals(value.Type, field.Type);
        static ImmutableHashSet<string> Words(string name) => [with(StringComparer.Ordinal), .. s_word.Matches(name).Cast<Match>().Select(static word => word.Value.ToUpperInvariant())];
        static string? Naming(IOperation read, ImmutableHashSet<ISymbol> candidates) =>
            Consumer(read) switch {
                IArgumentOperation { ArgumentKind: ArgumentKind.Explicit, Parameter: { } parameter } when !candidates.Contains(parameter.ContainingSymbol.OriginalDefinition) => parameter.Name,
                IVariableInitializerOperation { Parent: IVariableDeclaratorOperation declarator } => declarator.Symbol.Name,
                IFieldInitializerOperation { InitializedFields: { Length: 1 } fields } => fields[0].Name,
                IPropertyInitializerOperation { InitializedProperties: { Length: 1 } properties } => properties[0].Name,
                ISimpleAssignmentOperation { Target: IMemberReferenceOperation target, Parent: IObjectOrCollectionInitializerOperation or IAnonymousObjectCreationOperation } assignment when Stripped(assignment.Value) == read =>
                    target.Member.Name,
                _ => null,
            };
        bool Contained(IOperation read) =>
            Consumer(read) switch {
                IInvocationOperation { TargetMethod: { } method, Instance: not null, Arguments.Length: 1 } => Among(method, contains),
                IArgumentOperation { Parameter.Ordinal: 0, Parent: IInvocationOperation { TargetMethod: { } method, Arguments.Length: 2 } } => Among(method, contains),
                _ => false,
            };
        static bool Targeted(IOperation value) =>
            Stripped(value) switch {
                ICollectionExpressionOperation or IDefaultValueOperation or IAnonymousFunctionOperation or IDelegateCreationOperation or IThrowOperation
                    or ILiteralOperation { ConstantValue: { HasValue: true, Value: null } } or IObjectCreationOperation { Syntax: ImplicitObjectCreationExpressionSyntax }
                    or IConditionalOperation { WhenFalse: null } => true,
                IConditionalOperation { WhenTrue: var chosen, WhenFalse: { } otherwise } => Targeted(chosen) || Targeted(otherwise),
                ISwitchExpressionOperation switched => switched.Arms.Any(static arm => Targeted(arm.Value)),
                _ => false,
            };
        static bool Pure(IOperation value) =>
            !value.DescendantsAndSelf().Any(static held => held is IInvocationOperation or IObjectCreationOperation or ITypeParameterObjectCreationOperation or IAnonymousObjectCreationOperation
                or IArrayCreationOperation or ICollectionExpressionOperation or IAssignmentOperation or IIncrementOrDecrementOperation or IAwaitOperation or IAnonymousFunctionOperation
                or IDelegateCreationOperation or IThrowOperation or IDynamicInvocationOperation or IDynamicMemberReferenceOperation or IDynamicIndexerAccessOperation
                or IArrayElementReferenceOperation
                or IPropertyReferenceOperation or IEventReferenceOperation or IFieldReferenceOperation { ConstantValue.HasValue: false }
                or IConversionOperation { OperatorMethod: not null } or IConversionOperation { IsImplicit: false, IsTryCast: false }
                or IUnaryOperation { OperatorMethod: not null } or IUnaryOperation { IsChecked: true }
                or IBinaryOperation { OperatorMethod: not null } or IBinaryOperation { IsChecked: true }
                or IBinaryOperation { OperatorKind: BinaryOperatorKind.Divide or BinaryOperatorKind.Remainder });
        static bool Deferred(SyntaxNode node, SyntaxNode root) =>
            node.AncestorsAndSelf().TakeWhile(held => held != root).Any(static held => held.Parent switch {
                ConditionalExpressionSyntax conditional => conditional.Condition != held,
                BinaryExpressionSyntax binary => binary.Right == held && binary.Kind() is SyntaxKind.LogicalAndExpression or SyntaxKind.LogicalOrExpression or SyntaxKind.CoalesceExpression,
                ConditionalAccessExpressionSyntax access => access.WhenNotNull == held,
                IfStatementSyntax branch => branch.Condition != held,
                CommonForEachStatementSyntax each => each.Expression != held,
                SwitchExpressionArmSyntax or AnonymousFunctionExpressionSyntax or QueryExpressionSyntax or ForStatementSyntax or WhileStatementSyntax or DoStatementSyntax
                    or SwitchSectionSyntax or CatchClauseSyntax or LocalFunctionStatementSyntax => true,
                _ => false,
            });
        static bool Unsafe(SyntaxNode node) =>
            node.AncestorsAndSelf().Any(static held => held is UnsafeStatementSyntax || (held is MemberDeclarationSyntax member && member.Modifiers.Any(SyntaxKind.UnsafeKeyword)));
        static bool Grouped(IOperation reference) =>
            Ancestor<ISymbolInitializerOperation>(reference, static _ => true) is { } initializer
            && initializer.Descendants().OfType<IMethodReferenceOperation>().Select(static group => group.Method.OriginalDefinition).Distinct(SymbolEqualityComparer.Default).Skip(1).Any();
        static string Named(ISymbol symbol) =>
            symbol is IMethodSymbol { MethodKind: MethodKind.Constructor or MethodKind.StaticConstructor } constructor ? constructor.ContainingType.Name : Member(symbol).Name;
        static bool Once(IOperation read) =>
            !Inside<IAnonymousFunctionOperation>(read) && Ancestor<ISymbolInitializerOperation>(read, static _ => true) switch {
                IFieldInitializerOperation initializer => initializer.InitializedFields.All(static field => field.IsStatic),
                IPropertyInitializerOperation initializer => initializer.InitializedProperties.All(static property => property.IsStatic),
                _ => false,
            };
        static bool Free(SyntaxNode moved, ImmutableHashSet<string> bound, ImmutableHashSet<string> local) =>
            !Referenced(moved).Any(used => !bound.Contains(used.Identifier.ValueText) && local.Contains(used.Identifier.ValueText));
        bool closed = Marked(start.Compilation.Assembly, types.GetOrCreateTypeByMetadataName(typeof(InternalsVisibleToAttribute).FullName)) is null;
        bool Hidden(ISymbol symbol) =>
            Containers(symbol).TakeWhile(static held => held is not INamespaceSymbol).Any(held => held.DeclaredAccessibility is Accessibility.Private
                || (closed && held.DeclaredAccessibility is Accessibility.Internal or Accessibility.ProtectedAndInternal));
        INamedTypeSymbol? captioned = types.GetOrCreateTypeByMetadataName("System.Runtime.CompilerServices.CallerArgumentExpressionAttribute");
        bool Folding(ISymbol symbol) =>
            symbol is { IsImplicitlyDeclared: false, IsVirtual: false, IsAbstract: false, IsOverride: false, ContainingType: { IsExtension: false, IsAnonymousType: false, TypeKind: not TypeKind.Enum } owner } && symbol.GetAttributes().IsEmpty
            && Hidden(symbol)
            && !owner.AllInterfaces.SelectMany(static face => face.GetMembers()).Any(member => Same(owner.FindImplementationForInterfaceMember(member), symbol))
            && symbol switch {
                IFieldSymbol field => field.IsConst || field is { IsStatic: true, IsReadOnly: true },
                IPropertySymbol property => property is { IsIndexer: false, IsPartialDefinition: false, PartialDefinitionPart: null, ExplicitInterfaceImplementations.IsEmpty: true }
                    && !owner.GetMembers().OfType<IFieldSymbol>().Any(field => Same(field.AssociatedSymbol, property)),
                IMethodSymbol method => method is { MethodKind: MethodKind.Ordinary, IsAsync: false, IsPartialDefinition: false, PartialDefinitionPart: null, ExplicitInterfaceImplementations.IsEmpty: true }
                    && method.Parameters.All(static parameter => parameter.RefKind is RefKind.None && parameter.GetAttributes().IsEmpty)
                    && !Same(method, start.Compilation.GetEntryPoint(start.CancellationToken)),
                _ => false,
            };
        ConcurrentDictionary<ISymbol, IOperation> values = new(SymbolEqualityComparer.Default);
        ConcurrentDictionary<ISymbol, Tally> reads = new(SymbolEqualityComparer.Default);
        ConcurrentDictionary<ISymbol, Tally> assembled = new(SymbolEqualityComparer.Default);
        ConcurrentDictionary<ISymbol, byte> pinned = new(SymbolEqualityComparer.Default);
        ConcurrentDictionary<IPropertySymbol, IOperation> forwards = new(SymbolEqualityComparer.Default);
        ConcurrentBag<(IPropertyReferenceOperation Read, INamedTypeSymbol Reader)> uses = [];
        start.RegisterOperationBlockAction(block => {
            ISymbol owner = Member(block.OwningSymbol);
            if (block.IsGeneratedCode || block.OperationBlocks is not { Length: 1 } blocks) return;
            if (owner.DeclaredAccessibility is not Accessibility.Private && block.OwningSymbol is not IMethodSymbol { MethodKind: MethodKind.PropertySet }) values[owner] = blocks[0];
            if (Expressed(blocks[0]) is not { } value) return;
            if (block.OwningSymbol is IMethodSymbol { MethodKind: MethodKind.PropertyGet } && owner is IPropertySymbol property && Forwarding(property, value, cells, block.CancellationToken)) forwards[property] = value;
            else if (Candidate(owner) && owner.DeclaringSyntaxReferences is { Length: 1 } declared && Shaped(declared[0].GetSyntax(block.CancellationToken))) values[owner] = value;
        });
        start.RegisterOperationAction(
            analysis => {
                if (analysis.Operation is INameOfOperation name) {
                    SymbolInfo info = analysis.Operation.SemanticModel!.GetSymbolInfo(name.Argument.Syntax, analysis.CancellationToken);
                    foreach (ISymbol symbol in info.Symbol is { } found ? [found] : info.CandidateSymbols)
                        pinned.TryAdd(symbol.OriginalDefinition, 0);
                    return;
                }
                if (Target(analysis.Operation) is not { } referenced) return;
                ISymbol target = (referenced is IMethodSymbol { ReducedFrom: { } reduced } ? reduced : referenced).OriginalDefinition;
                if (analysis.IsGeneratedCode) {
                    pinned.TryAdd(Member(target), 0);
                    return;
                }
                ISymbol reader = Member(Enclosing(analysis.ContainingSymbol));
                if (analysis.Operation is IPropertyReferenceOperation read && Hidden(read.Property) && analysis.ContainingSymbol.ContainingType is { } containing) uses.Add((read, containing));
                if (Candidate(target)) reads.AddOrUpdate(target, new Tally(analysis.Operation, reader, 1), static (_, held) => held with { Count = held.Count + 1 });
                else if (target.DeclaredAccessibility is not Accessibility.Private && Sourced(target)) assembled.AddOrUpdate(Member(target), new Tally(analysis.Operation, reader, 1), static (_, held) => held with { Count = held.Count + 1 });
            },
            OperationKind.FieldReference,
            OperationKind.PropertyReference,
            OperationKind.Invocation,
            OperationKind.MethodReference,
            OperationKind.NameOf);
        Complete(start, (_, end) => {
            ImmutableHashSet<ISymbol> candidates = ImmutableHashSet.CreateRange(SymbolEqualityComparer.Default,
                values.Keys.Where(member => reads.TryGetValue(member, out Tally read) && read.Count is 1));
            bool Passed(IOperation value, IOperation? instance, ImmutableArray<IArgumentOperation> arguments) {
                ILookup<ISymbol?, IOperation> used = value.DescendantsAndSelf()
                    .Where(static held => held is IParameterReferenceOperation or IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance })
                    .ToLookup(Variable, SymbolEqualityComparer.Default);
                bool Kept(IOperation passed, ISymbol? parameter) =>
                    !used[parameter].Any(Written) && (passed.ConstantValue.HasValue
                        || (passed.Syntax is IdentifierNameSyntax && Variable(passed) is { } held and not IParameterSymbol { RefKind: not RefKind.None } && !Root(passed).DescendantsAndSelf().Any(use => Same(Variable(use), held) && Written(use)))
                        || (used[parameter].Take(2).ToImmutableArray() is { Length: 1 } uses && !Deferred(uses[0].Syntax, value.Syntax) && Pure(passed) && Pure(value)));
                return (instance is null or IInstanceReferenceOperation || Kept(instance, parameter: null))
                    && ((instance is null or IInstanceReferenceOperation && arguments.All(static argument => argument.Value.Syntax is IdentifierNameSyntax name && string.Equals(name.Identifier.ValueText, argument.Parameter?.Name, StringComparison.Ordinal)))
                        || !(from call in value.DescendantsAndSelf().OfType<IInvocationOperation>()
                             from supplied in call.Arguments
                             where supplied.ArgumentKind is ArgumentKind.DefaultValue
                             from mark in supplied.Parameter?.GetAttributes() ?? []
                             where Same(mark.AttributeClass, captioned) && mark.ConstructorArguments.Length is 1
                             from shown in call.Arguments
                             where string.Equals(shown.Parameter?.Name, mark.ConstructorArguments[0].Value as string, StringComparison.Ordinal)
                             from held in shown.Value.DescendantsAndSelf()
                             where held is IInstanceReferenceOperation { IsImplicit: true } or IParameterReferenceOperation { Parameter.ContainingSymbol: IMethodSymbol { MethodKind: not (MethodKind.AnonymousFunction or MethodKind.LocalFunction) } }
                             select held).Any())
                    && arguments.All(argument => argument is { ArgumentKind: ArgumentKind.Explicit, Parameter: { } parameter, Value: var passed } && passed is not IConversionOperation { IsImplicit: true } && Kept(passed, parameter));
            }
            bool Substituted(IOperation value, ImmutableHashSet<string> local, ImmutableArray<IParameterSymbol> parameters, ImmutableArray<IArgumentOperation> arguments) {
                SyntaxNode body = value.Syntax;
                ImmutableHashSet<string> names = [with(StringComparer.Ordinal), .. parameters.Select(static parameter => parameter.Name)];
                ImmutableHashSet<string> passed = [with(StringComparer.Ordinal), .. arguments.SelectMany(static argument => Referenced(argument.Syntax)).Select(static name => name.Identifier.ValueText)];
                return value is not IConversionOperation { IsImplicit: true } && !Targeted(value) && Free(body, names, local)
                    && body.SyntaxTree.GetLineSpan(body.Span, end.CancellationToken) is var lines && lines.StartLinePosition.Line == lines.EndLinePosition.Line
                    && !value.DescendantsAndSelf().OfType<INameOfOperation>().Any()
                    && !Bound(body).Any(name => names.Contains(name) || local.Contains(name) || passed.Contains(name))
                    && Passed(value, instance: null, arguments);
            }
            bool Inlined(ISymbol member, IOperation value, IOperation read, ISymbol reader) {
                bool Kept(IOperation named) =>
                    Words(member.Name).IsSubsetOf(value.Syntax.DescendantTokens().Where(static token => token.IsKind(SyntaxKind.IdentifierToken)).Select(static token => token.ValueText)
                        .Prepend(Naming(named, candidates)).OfType<string>().SelectMany(static text => Words(text)));
                return read.Syntax.SyntaxTree == value.Syntax.SyntaxTree && Same(reader.ContainingType, member.ContainingType) && !Inside<IAttributeOperation>(read)
                    && (!Unsafe(value.Syntax) || Unsafe(read.Syntax)) && read.Syntax.FirstAncestorOrSelf<MemberDeclarationSyntax>() is { } site
                    && (read switch { IMemberReferenceOperation reference => reference.Instance, IInvocationOperation call => call.Instance, _ => null }) is null or IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance }
                    && ImmutableHashSet.CreateRange(StringComparer.Ordinal, Bound(site).Append("value")) is var local
                    && (member, read) switch {
                        (IFieldSymbol field, _) when Listed(field, value) => Contained(read) && Free(value.Syntax, [with(StringComparer.Ordinal)], local),
                        (IFieldSymbol field, _) => Literal(field, value) && Naming(read, candidates) is { } name && Words(field.Name).IsSubsetOf(Words(name)) && Free(value.Syntax, [with(StringComparer.Ordinal)], local),
                        (IPropertySymbol, IPropertyReferenceOperation) => Kept(read) && Substituted(value, local, [], []),
                        (IMethodSymbol { IsAsync: true } method, IInvocationOperation call) => Consumer(call) is IAwaitOperation awaited && Stripped(value) is IAwaitOperation
                            && Kept(awaited) && Substituted(value, local, method.Parameters, call.Arguments),
                        (IMethodSymbol method, IInvocationOperation call) => Kept(read) && Substituted(value, local, method.Parameters, call.Arguments),
                        (IMethodSymbol { IsAsync: false, TypeParameters.IsEmpty: true } method, IMethodReferenceOperation { Parent: IDelegateCreationOperation creation } group) when !Grouped(group) =>
                            Kept(creation) && Substituted(value, local, method.Parameters, []),
                        _ => false,
                    };
            }
            ISymbol? Reader(ISymbol member) =>
                (candidates.Contains(member) ? reads : assembled).TryGetValue(member, out Tally read) && read.Count is 1 ? read.Reader : null;
            bool Cyclic(ISymbol member) =>
                ControlFlow.Trace<ISymbol, bool>([member], current => Reader(current) switch {
                    { } next when Same(next, member) => ([], [true]),
                    { } next => ([next], []),
                    null => ([], []),
                }, depthFirst: true, end.CancellationToken).Any();
            ImmutableArray<(ISymbol Member, Diagnostic Found)> single = [
                .. from pair in reads
                   where pair.Value.Count is 1 && !pinned.ContainsKey(pair.Key) && values.TryGetValue(pair.Key, out IOperation? value) && !Cyclic(pair.Key)
                       && Inlined(pair.Key, value, pair.Value.Read, pair.Value.Reader)
                   select (pair.Key, Diagnostic.Create(Descriptors.SingleReader, pair.Key.Locations[0], [pair.Value.Read.Syntax.GetLocation()], pair.Key.Name, Named(pair.Value.Reader))),
            ];
            bool Public(ISymbol symbol, INamedTypeSymbol owner) {
                end.CancellationToken.ThrowIfCancellationRequested();
                return symbol switch {
                    _ when symbol is ITypeParameterSymbol or IDynamicTypeSymbol || SymbolEqualityComparer.Default.Equals(symbol, owner) => true,
                    IArrayTypeSymbol array => Public(array.ElementType, owner),
                    IErrorTypeSymbol or { DeclaredAccessibility: not Accessibility.Public } or IPropertySymbol { GetMethod: null } => false,
                    { ContainingType: { } containing } when !Public(containing, owner) => false,
                    INamedTypeSymbol type => type.TypeArguments.All(argument => Public(argument, owner)),
                    IMethodSymbol method => method.TypeArguments.All(argument => Public(argument, owner)),
                    IPropertySymbol { GetMethod: { } getter } => Public(getter, owner),
                    _ => true,
                };
            }
            IEqualityComparer<IPropertySymbol> properties = SymbolEqualityComparer.Default;
            ILookup<IPropertySymbol, (IPropertyReferenceOperation Read, INamedTypeSymbol Reader)> observed = uses.ToLookup(static held => held.Read.Property.OriginalDefinition, properties);
            bool Readable(IPropertySymbol property, IOperation value) {
                ImmutableArray<IMemberReferenceOperation> members = [.. value.DescendantsAndSelf().OfType<IMemberReferenceOperation>()];
                ImmutableArray<IParameterReferenceOperation> parameters = [.. value.DescendantsAndSelf().OfType<IParameterReferenceOperation>()
                    .Where(static read => read.Parameter.ContainingSymbol is IMethodSymbol { MethodKind: MethodKind.Constructor })];
                return (property.DeclaredAccessibility is not Accessibility.Private && parameters.IsEmpty && members.All(member => Public(member.Member, property.ContainingType)))
                    || (Hidden(property) && !pinned.ContainsKey(property.OriginalDefinition) && observed[property.OriginalDefinition].ToImmutableArray() is { IsEmpty: false } held && held.All(use => {
                        end.CancellationToken.ThrowIfCancellationRequested();
                        bool Bound(ISymbol symbol, SyntaxNode syntax) =>
                            syntax is ExpressionSyntax expression && use.Read.SemanticModel!.GetSpeculativeSymbolInfo(use.Read.Syntax.SpanStart, expression, SpeculativeBindingOption.BindAsExpression) is var binding
                            && (SymbolEqualityComparer.Default.Equals(binding.Symbol, symbol)
                                || (symbol is IMethodSymbol && binding.CandidateReason is CandidateReason.MemberGroup && binding.CandidateSymbols.Contains(symbol, SymbolEqualityComparer.Default)));
                        bool own = SymbolEqualityComparer.Default.Equals(use.Reader, property.ContainingType)
                            && use.Read.Instance is null or IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance };
                        return parameters.All(parameter => own && Bound(parameter.Parameter, parameter.Syntax)) && members.All(member =>
                            end.Compilation.IsSymbolAccessibleWithin(member.Member, use.Reader, member.Instance?.Type)
                            && (member is not IPropertyReferenceOperation getter || (getter.Property.GetMethod is { } method
                                && end.Compilation.IsSymbolAccessibleWithin(method, use.Reader, getter.Instance?.Type)))
                            && (!own || member.Instance is not (null or IInstanceReferenceOperation) || Bound(member.Member, member.Syntax)));
                    }));
            }
            ImmutableArray<(ISymbol Member, Diagnostic Found)> forwarded = [
                .. from pair in forwards
                   where Readable(pair.Key, pair.Value)
                   select ((ISymbol)pair.Key, Diagnostic.Create(Descriptors.ForwardingProperty, pair.Key.Locations[0], pair.Key.Name, pair.Value.Syntax)),
            ];
            ImmutableHashSet<ISymbol> reported = [with(SymbolEqualityComparer.Default), .. single.Select(static held => held.Member), .. forwarded.Select(static held => held.Member)];
            bool Accessible(IOperation body, ISymbol member, INamedTypeSymbol within) =>
                body.DescendantsAndSelf().SelectMany(static held => new[] { Target(held), Variable(held), held.Type }).OfType<ISymbol>()
                    .All(used => (used is not IParameterSymbol { ContainingSymbol: IMethodSymbol { MethodKind: MethodKind.Constructor } } || Same(within, member.ContainingType))
                        && (used.ContainingSymbol is not INamedTypeSymbol || end.Compilation.IsSymbolAccessibleWithin(used, within)));
            return [
                .. single.Select(static held => held.Found),
                .. forwarded.Select(static held => held.Found),
                .. from pair in assembled
                   let member = pair.Key
                   let site = pair.Value.Read
                   let reader = pair.Value.Reader
                   let instance = site switch { IInvocationOperation call => call.Instance, IMemberReferenceOperation reference => reference.Instance, _ => null }
                   let arguments = site is IInvocationOperation invoked ? invoked.Arguments : []
                   where pair.Value.Count is 1 && Folding(member) && !pinned.ContainsKey(member) && !reported.Contains(member) && reader.ContainingType is not null
                       && member.DeclaringSyntaxReferences.Length is 1 && values.TryGetValue(member, out IOperation? body) && !Cyclic(member)
                       && (member is not IFieldSymbol { IsConst: false } || Once(site) || (body is IFieldInitializerOperation { Value.ConstantValue.HasValue: true }))
                       && ((arguments.IsEmpty && instance is null or IInstanceReferenceOperation) || Passed(body, instance, arguments))
                       && Accessible(body, member, reader.ContainingType)
                   select Diagnostic.Create(Descriptors.FoldedMember, member.Locations[0], [site.Syntax.GetLocation()], $"{member.ContainingType.Name}.{member.Name}", $"{reader.ContainingType.Name}.{Named(reader)}"),
            ];
        });
    }

    // --- [BODIES]

    private static IOperation? Expressed(IOperation block) =>
        block switch {
            IFieldInitializerOperation { Value: var value } => value,
            IMethodBodyOperation { BlockBody: { } body } => Expressed(body),
            IMethodBodyOperation { BlockBody: null, ExpressionBody: { } body } => Expressed(body),
            IBlockOperation { Operations: { Length: 1 } held } when held[0] is IReturnOperation { ReturnedValue: { } value } => value,
            IBlockOperation { Operations: { IsEmpty: false } held } when held[0] is IExpressionStatementOperation { Operation: var value } && held.Skip(1).All(static rest => rest.IsImplicit) => value,
            _ => null,
        };

    // --- [SCOPES]

    private static IEnumerable<string> Bound(SyntaxNode node) =>
        node.DescendantNodesAndSelf().Select(static declared => declared switch {
            ParameterSyntax parameter => parameter.Identifier,
            VariableDeclaratorSyntax variable => variable.Identifier,
            SingleVariableDesignationSyntax designation => designation.Identifier,
            LocalFunctionStatementSyntax local => local.Identifier,
            ForEachStatementSyntax each => each.Identifier,
            CatchDeclarationSyntax caught => caught.Identifier,
            FromClauseSyntax range => range.Identifier,
            LetClauseSyntax range => range.Identifier,
            JoinClauseSyntax range => range.Identifier,
            JoinIntoClauseSyntax range => range.Identifier,
            QueryContinuationSyntax range => range.Identifier,
            TypeParameterSyntax parameter => parameter.Identifier,
            _ => default,
        }).Where(static token => !token.IsKind(SyntaxKind.None)).Select(static token => token.ValueText);

    private static IEnumerable<IdentifierNameSyntax> Referenced(SyntaxNode node) {
        ImmutableHashSet<string> own = [with(StringComparer.Ordinal), .. Bound(node)];
        return node.DescendantNodesAndSelf().OfType<IdentifierNameSyntax>().Where(used => !own.Contains(used.Identifier.ValueText)
            && used.Parent switch { MemberAccessExpressionSyntax access => access.Name != used, MemberBindingExpressionSyntax or NameColonSyntax or NameEqualsSyntax => false, _ => true });
    }

    // --- [FORWARDS]

    private static ImmutableArray<INamedTypeSymbol> Cells(Compilation compilation) => [
        .. Declared(compilation, "T:System.Lazy`1", "T:System.Threading.ThreadLocal`1", "T:System.Threading.AsyncLocal`1", "T:System.Runtime.CompilerServices.StrongBox`1",
            "T:System.Threading.Channels.Channel`1", "T:System.Threading.Channels.Channel`2", "T:LanguageExt.Atom`1", "T:LanguageExt.Atom`2", "T:LanguageExt.AtomHashMap`2",
            "T:LanguageExt.AtomHashMap`3", "T:LanguageExt.AtomSeq`1", "T:LanguageExt.AtomQue`1", "T:LanguageExt.Ref`1", "T:LanguageExt.VersionHashMap`2",
            "T:LanguageExt.VersionHashMap`3", "T:LanguageExt.VersionHashMap`6").OfType<INamedTypeSymbol>(),
    ];

    private static bool Forwarding(IPropertySymbol property, IOperation returned, ImmutableArray<INamedTypeSymbol> cells, CancellationToken token) {
        bool Rooted(IOperation value) =>
            Chain(value, held => {
                token.ThrowIfCancellationRequested();
                return held switch {
                    IConditionalAccessInstanceOperation conditional => Ancestor<IConditionalAccessOperation>(conditional, outer => outer.Operation.Syntax == conditional.Syntax)?.Operation,
                    IMemberReferenceOperation { Instance: { } instance and not IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance } } => instance,
                    _ => null,
                };
            }).Last() switch {
                IMemberReferenceOperation { Instance: null } member => member.Member.IsStatic && (!Same(member.Member.ContainingType, property.ContainingType) || !Among(member.Type, cells)),
                IMemberReferenceOperation { Instance: IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance } } member => !Among(member.Type, cells),
                IParameterReferenceOperation parameter => parameter.Parameter.ContainingSymbol is IMethodSymbol { MethodKind: MethodKind.Constructor } constructor
                    && Same(constructor.ContainingType, property.ContainingType) && !Among(parameter.Type, cells),
                _ => false,
            };
        bool Parameter(IOperation value, int ordinal) => value is IParameterReferenceOperation parameter
            && Same(Member(parameter.Parameter.ContainingSymbol), property) && parameter.Parameter.Ordinal == ordinal;
        bool Indexed(ImmutableArray<IArgumentOperation> arguments) => arguments.Length == property.Parameters.Length
            && arguments.All(argument => argument is { ArgumentKind: ArgumentKind.Explicit, Parameter: { } parameter } && Parameter(argument.Value, parameter.Ordinal));
        return property is { SetMethod: null, IsVirtual: false, IsAbstract: false, IsOverride: false, IsExtern: false, IsPartialDefinition: false, PartialDefinitionPart: null, ReturnsByRef: false, ReturnsByRefReadonly: false }
            && property.GetAttributes().IsEmpty && property.GetMethod is { } getter && getter.GetAttributes().IsEmpty && getter.GetReturnTypeAttributes().IsEmpty
            && !property.DeclaringSyntaxReferences.Any(declared => declared.GetSyntax(token) is BasePropertyDeclarationSyntax syntax && syntax.Modifiers.Any(SyntaxKind.NewKeyword))
            && !property.ContainingType.AllInterfaces.SelectMany(static face => face.GetMembers()).OfType<IPropertySymbol>()
                .Any(member => Same(property.ContainingType.FindImplementationForInterfaceMember(member), property))
            && Chain(returned is IDelegateCreationOperation { IsImplicit: true } creation ? creation.Target : returned, static held => (held as IConditionalAccessOperation)?.WhenNotNull)
                .ToImmutableArray() is var chain && chain.OfType<IConditionalAccessOperation>().All(access => Rooted(access.Operation))
            && chain.Last() switch {
                IPropertyReferenceOperation { Instance: { } instance, Property.IsIndexer: true } indexer => Rooted(instance) && Indexed(indexer.Arguments),
                IArrayElementReferenceOperation element => Rooted(element.ArrayReference) && element.Indices.Length == property.Parameters.Length
                    && element.Indices.Select(Parameter).All(static same => same),
                IMemberReferenceOperation member when member is IFieldReferenceOperation or IPropertyReferenceOperation or IMethodReferenceOperation => member.Instance is { } instance
                    ? Rooted(instance) : member.Member.IsStatic && !Same(member.Member.ContainingType, property.ContainingType),
                _ => false,
            };
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ValueFactoryOverloadAnalyzer() : RasmAnalyzer(Descriptors.ValueFactoryOverload) {
    protected override void Start(CompilationStartAnalysisContext start) =>
        start.RegisterSymbolAction(static analysis => {
            INamedTypeSymbol type = (INamedTypeSymbol)analysis.Symbol;
            ImmutableArray<ImmutableArray<IMethodSymbol>> sets = [.. type.GetMembers().OfType<IMethodSymbol>()
                .Where(static method => !method.TypeParameters.IsEmpty && !method.IsImplicitlyDeclared && !method.IsOverride && method.ExplicitInterfaceImplementations.IsEmpty)
                .GroupBy(static method => method.Name, StringComparer.Ordinal).Select(static named => named.ToImmutableArray()).Where(static named => named.Length > 1)];
            ImmutableHashSet<ISymbol> implementations = sets.IsEmpty ? [] : type.AllInterfaces.SelectMany(static face => face.GetMembers())
                .Select(type.FindImplementationForInterfaceMember).OfType<ISymbol>().ToImmutableHashSet(SymbolEqualityComparer.Default);
            foreach ((IMethodSymbol value, IParameterSymbol held, IParameterSymbol made, IMethodSymbol factory) in
                     from set in sets.Select(named => named.RemoveAll(implementations.Contains)).Where(static named => named.Length > 1)
                     from value in set
                     from pair in Pairs(value, set).Take(1)
                     select (value, pair.Held, pair.Made, pair.Factory)) {
                analysis.CancellationToken.ThrowIfCancellationRequested();
                analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.ValueFactoryOverload, value.Locations[0], [factory.Locations[0]], Label(value), held.Name, made.Name));
            }
        }, SymbolKind.NamedType);

    private static bool Delegates(IParameterSymbol parameter, ITypeParameterSymbol held) =>
        parameter.Type is INamedTypeSymbol { DelegateInvokeMethod: { } invoke }
        && (Mentions(invoke.ReturnType, held) || invoke.Parameters.Any(argument => Mentions(argument.Type, held)));

    private static IEnumerable<(IParameterSymbol Held, IParameterSymbol Made, IMethodSymbol Factory)> Pairs(IMethodSymbol value, ImmutableArray<IMethodSymbol> set) =>
        from held in value.Parameters
        where held.Type is ITypeParameterSymbol { TypeParameterKind: TypeParameterKind.Method } type
            && value.Parameters.Any(other => !SymbolEqualityComparer.Default.Equals(other, held) && Delegates(other, type))
        from factory in set
        where held.Ordinal < factory.Parameters.Length
            && factory.Parameters[held.Ordinal].Type is INamedTypeSymbol { DelegateInvokeMethod: { Parameters.IsEmpty: true, ReturnType: ITypeParameterSymbol { TypeParameterKind: TypeParameterKind.Method } made } }
            && made.Ordinal == ((ITypeParameterSymbol)held.Type).Ordinal
            && factory.Parameters.Any(other => other.Ordinal != held.Ordinal && Delegates(other, made))
        select (held, factory.Parameters[held.Ordinal], factory);
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class DefaultComparisonAnalyzer() : RasmAnalyzer(Descriptors.DefaultComparison) {
    protected override void Start(CompilationStartAnalysisContext start) {
        WellKnownTypeProvider types = WellKnownTypeProvider.GetOrCreate(start.Compilation);
        INamespaceSymbol? numerics = types.GetOrCreateTypeByMetadataName("System.Numerics.INumberBase`1")?.ContainingNamespace;
        INamedTypeSymbol root = start.Compilation.GetSpecialType(SpecialType.System_Object);
        ImmutableArray<IMethodSymbol> comparisons = [
            .. Members(root, nameof(Equals), nameof(ReferenceEquals)),
            .. Members(types.GetOrCreateTypeByMetadataName("System.Collections.Generic.EqualityComparer`1"), nameof(Equals)),
            .. Members(types.GetOrCreateTypeByMetadataName("System.Collections.Generic.Comparer`1"), "Compare"),
            .. Members(types.GetOrCreateTypeByMetadataName("System.IEquatable`1"), nameof(Equals)),
        ];
        bool Generic(IOperation value) =>
            Stripped(value).Type is ITypeParameterSymbol parameter && !parameter.ConstraintTypes.Any(constraint => SymbolEqualityComparer.Default.Equals(constraint.ContainingNamespace, numerics));
        static bool Absent(IOperation value) =>
            Stripped(value) switch {
                IDefaultValueOperation => true,
                IConversionOperation { Operand: var operand } => Absent(operand),
                ITypeParameterObjectCreationOperation { Type: ITypeParameterSymbol { HasValueTypeConstraint: true } } => true,
                ILocalReferenceOperation { Local: var local, SemanticModel: { } model } => local.DeclaringSyntaxReferences.Select(declared => model.GetOperation(declared.GetSyntax()))
                    .OfType<IVariableDeclaratorOperation>().Any(static declarator => declarator.Initializer?.Value is { } initial && Absent(initial)),
                _ => false,
            };
        bool Called(IMethodSymbol method) => Among(method, comparisons) || Overridden(method).Any(held => Among(held, comparisons)) || comparisons.Any(held => Implements(method, held));
        Report<IOperation>(start, [OperationKind.Binary, OperationKind.Invocation], (operation, _) =>
            operation switch {
                IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals, LeftOperand: var left, RightOperand: var right }
                    when (Generic(left) && Absent(right)) || (Generic(right) && Absent(left)) => true,
                IInvocationOperation call when Called(call.TargetMethod) && call.Arguments.Any(argument => Absent(argument.Value))
                    && (call.TargetMethod.ContainingType is { TypeArguments: [var compared] } && compared is ITypeParameterSymbol
                        || (call.Instance is { } instance && Generic(instance)) || call.Arguments.Any(argument => Generic(argument.Value))) => true,
                _ => false,
            }
                ? [Diagnostic.Create(Descriptors.DefaultComparison, operation.Syntax.GetLocation(), operation.Syntax)]
                : []);
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class FuncEquivalentDelegateAnalyzer() : RasmAnalyzer(Descriptors.FuncEquivalentDelegate) {
    protected override void Start(CompilationStartAnalysisContext start) {
        INamedTypeSymbol? arguments = start.Compilation.GetTypeByMetadataName("System.EventArgs");
        INamedTypeSymbol root = start.Compilation.GetSpecialType(SpecialType.System_Object);
        start.RegisterSymbolAction(analysis =>
            (analysis.Symbol is INamedTypeSymbol { TypeKind: TypeKind.Delegate, DelegateInvokeMethod: { } invoke } type && Sourced(type) && type.GetAttributes().IsEmpty
            && invoke is { ReturnsByRef: false, ReturnsByRefReadonly: false, ReturnType: not (IPointerTypeSymbol or IFunctionPointerTypeSymbol), Parameters.Length: <= 16 }
            && invoke.Parameters.All(static parameter => parameter is { RefKind: RefKind.None, IsParams: false, HasExplicitDefaultValue: false, ScopedKind: ScopedKind.None, Type: not (IPointerTypeSymbol or IFunctionPointerTypeSymbol) }
                && parameter.GetAttributes().IsEmpty)
            && !(invoke is { ReturnsVoid: true, Parameters: [var sender, var payload] } && Same(sender.Type, root) && arguments is not null && Derives(payload.Type, arguments))
            && invoke.Parameters.Select(static parameter => parameter.Type).Distinct(SymbolEqualityComparer.Default).Count() == invoke.Parameters.Length
                ? [Diagnostic.Create(Descriptors.FuncEquivalentDelegate, type.Locations.FirstOrDefault(), type.Name)]
                : Enumerable.Empty<Diagnostic>()).ToList().ForEach(analysis.ReportDiagnostic), SymbolKind.NamedType);
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class MutableMemberAnalyzer() : RasmAnalyzer(Descriptors.MutableMember) {
    protected override void Start(CompilationStartAnalysisContext start) {
        INamedTypeSymbol? collection = start.Compilation.GetTypeByMetadataName("System.Collections.ICollection");
        INamedTypeSymbol? immutable = start.Compilation.GetTypeByMetadataName("System.Collections.Immutable.IImmutableList`1");
        static bool Owner(INamedTypeSymbol type) => type is { TypeKind: TypeKind.Class or TypeKind.Struct, IsRefLikeType: false };
        bool Collection(ITypeSymbol type) =>
            (type is INamedTypeSymbol { OriginalDefinition.SpecialType: SpecialType.System_Nullable_T, TypeArguments: [var held] } ? held : type) is var stored
            && collection is not null && stored.AllInterfaces.Any(held => Same(held, collection)) && !SymbolEqualityComparer.Default.Equals(stored.ContainingNamespace, immutable?.ContainingNamespace);
        bool Changing(ISymbol member) =>
            member switch {
                IPropertySymbol { IsStatic: false, IsOverride: false, ExplicitInterfaceImplementations.IsEmpty: true, SetMethod: { IsInitOnly: false } setter, ContainingType: var type } property =>
                    Owner(type) && Sourced(property) && !property.IsImplicitlyDeclared
                    && !(setter.DeclaredAccessibility is Accessibility.Private && type.TypeKind is TypeKind.Class)
                    && !(setter.DeclaredAccessibility is Accessibility.Internal && type.TypeKind is TypeKind.Class && (type.BaseType is { SpecialType: not SpecialType.System_Object } || !type.Interfaces.IsEmpty))
                    && !(Exposed(property) && Collection(property.Type)),
                IFieldSymbol { IsStatic: false, IsReadOnly: false, IsConst: false, IsImplicitlyDeclared: false, ContainingType: var type } field when Owner(type) && !Exposed(field) =>
                    field.IsRequired ? field.DeclaringSyntaxReferences.All(static held => held.GetSyntax() is VariableDeclaratorSyntax { Parent: VariableDeclarationSyntax { Variables.Count: 1 } })
                    : type.IsRecord || field.DeclaredAccessibility is not Accessibility.Private,
                INamedTypeSymbol { IsRecord: true, IsValueType: true, IsReadOnly: false } record => record.InstanceConstructors.Any(static constructor => constructor.Parameters.Any()
                    && constructor.DeclaringSyntaxReferences.Any(static held => held.GetSyntax() is RecordDeclarationSyntax)),
                _ => false,
            };
        start.RegisterSymbolAction(analysis =>
            (Changing(analysis.Symbol)
                ? [Diagnostic.Create(Descriptors.MutableMember, analysis.Symbol.Locations.FirstOrDefault(), analysis.Symbol is INamedTypeSymbol record ? record.Name : analysis.Symbol.ContainingType.Name)]
                : Enumerable.Empty<Diagnostic>()).ToList().ForEach(analysis.ReportDiagnostic), SymbolKind.Property, SymbolKind.Field, SymbolKind.NamedType);
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class MutableStaticAnalyzer() : RasmAnalyzer(Descriptors.MutableStatic) {
    protected override void Start(CompilationStartAnalysisContext start) =>
        start.RegisterSymbolAction(analysis =>
            (analysis.Symbol switch {
                IFieldSymbol { IsStatic: true, IsReadOnly: false, IsConst: false, IsImplicitlyDeclared: false } field => !Exposed(field),
                IEventSymbol { IsStatic: true, AddMethod.IsImplicitlyDeclared: true } => true,
                IPropertySymbol { IsStatic: true, IsAbstract: false, SetMethod.IsInitOnly: false } => true,
                _ => false,
            } && Sourced(analysis.Symbol)
                ? [Diagnostic.Create(Descriptors.MutableStatic, analysis.Symbol.Locations.FirstOrDefault(), analysis.Symbol.Name)]
                : Enumerable.Empty<Diagnostic>()).ToList().ForEach(analysis.ReportDiagnostic), SymbolKind.Field, SymbolKind.Event, SymbolKind.Property);
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class SameNameEnumMappingAnalyzer() : RasmAnalyzer(Descriptors.SameNameEnumMapping) {
    private static readonly Regex s_head = new(@"^[@\p{L}\p{Nl}\p{Mn}\p{Mc}\p{Nd}\p{Pc}\p{Cf}.]+", RegexOptions.CultureInvariant, TimeSpan.FromSeconds(1));

    protected override void Start(CompilationStartAnalysisContext start) {
        INamedTypeSymbol enumeration = start.Compilation.GetSpecialType(SpecialType.System_Enum);
        INamedTypeSymbol text = start.Compilation.GetSpecialType(SpecialType.System_String);
        WellKnownTypeProvider types = WellKnownTypeProvider.GetOrCreate(start.Compilation);
        ImmutableArray<IMethodSymbol> names = Members(enumeration, "GetName");
        ImmutableArray<IMethodSymbol> parses = Members(enumeration, "Parse", "TryParse");
        ImmutableArray<IMethodSymbol> listings = Members(enumeration, "GetValues", "GetValuesAsUnderlyingType");
        ImmutableArray<IMethodSymbol> printed = [.. Members(enumeration, nameof(ToString)), .. Members(start.Compilation.GetSpecialType(SpecialType.System_Object), nameof(ToString))];
        ImmutableArray<IMethodSymbol> converted = Members(types.GetOrCreateTypeByMetadataName("System.Convert"), nameof(ToString));
        ImmutableArray<IMethodSymbol> formats = Members(text, "Format");
        ImmutableArray<IMethodSymbol> equalities = Members(text, nameof(Equals));
        ImmutableArray<IMethodSymbol> transforms = [.. Members(text, "ToUpperInvariant", "ToLowerInvariant", "ToUpper", "ToLower", "Trim"), .. Members(types.GetOrCreateTypeByMetadataName("System.MemoryExtensions"), "AsSpan", "AsMemory")];
        static bool Shown(IInvocationOperation call) =>
            call.Arguments is [] || (call.Arguments is [var format] && format.Value.ConstantValue is { HasValue: true, Value: "G" or "g" or "F" or "f" });
        static bool Typed(IOperation value) => Stripped(value).Type is { TypeKind: TypeKind.Enum } or { SpecialType: SpecialType.System_Enum };
        bool Member(IOperation value) =>
            Stripped(value) switch {
                INameOfOperation => true,
                IInvocationOperation call when Among(call.TargetMethod, names) => true,
                IInvocationOperation { Instance: { } receiver } call when Among(call.TargetMethod, printed) => Typed(receiver) && Shown(call),
                IInvocationOperation { Arguments: [var only] } call when Among(call.TargetMethod, converted) => Typed(only.Value),
                IInvocationOperation { Arguments: [var format, var shown] } call when Among(call.TargetMethod, formats) =>
                    format.Value.ConstantValue is { HasValue: true, Value: "{0}" or "{0:G}" or "{0:g}" or "{0:F}" or "{0:f}" } && Typed(shown.Value),
                IInterpolatedStringOperation { Parts: [IInterpolationOperation { Expression: var shown }] } => Typed(shown),
                _ => false,
            };
        bool Named(IOperation value) =>
            Member(value) || Stripped(value) switch {
                IInvocationOperation call when Among(call.TargetMethod, transforms) && Receiver(call) is { } held => Named(held),
                ICoalesceOperation { Value: var left } => Named(left),
                ILocalReferenceOperation { Local: var local, SemanticModel: { } model } => local.DeclaringSyntaxReferences.Select(declared => model.GetOperation(declared.GetSyntax()))
                    .OfType<IVariableDeclaratorOperation>().Any(declarator => declarator.Initializer?.Value is { } initial && Named(initial)),
                _ => false,
            };
        bool Any(IOperation value) => Member(value) || (Stripped(value) is IInvocationOperation call && Among(call.TargetMethod, printed) && Shown(call));
        bool Equated(IOperation? body) =>
            body switch {
                IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals, LeftOperand: var left, RightOperand: var right } => Any(left) && Any(right),
                IInvocationOperation { Instance: { } left, Arguments: [var right] } call when call.TargetMethod.Name is nameof(Equals) => Any(left) && Any(right.Value),
                IInvocationOperation { Arguments: [var left, var right, ..] } call when Among(call.TargetMethod, equalities) => Any(left.Value) && Any(right.Value),
                _ => false,
            };
        static bool Paired(ISwitchExpressionArmOperation arm) =>
            arm is { Guard: null, Pattern: IConstantPatternOperation { Value: var tested } } && Stripped(tested) is IFieldReferenceOperation { Field: { ContainingType.TypeKind: TypeKind.Enum } from }
            && Stripped(arm.Value) is IFieldReferenceOperation { Field: { ContainingType.TypeKind: TypeKind.Enum } to }
            && string.Equals(from.Name, to.Name, StringComparison.Ordinal) && !Same(from.ContainingType, to.ContainingType);
        Report<IOperation>(start, [OperationKind.SwitchExpression, OperationKind.Invocation], (operation, _) =>
            operation switch {
                ISwitchExpressionOperation switched =>
                    (switched.Arms.Where(static arm => arm.Pattern is not IDiscardPatternOperation).ToImmutableArray() is { Length: >= 2 } named && named.All(Paired))
                    || (Named(switched.Value) && switched.Arms.Any(static arm => arm.Pattern is IConstantPatternOperation { Value.ConstantValue: { HasValue: true, Value: string } })),
                IInvocationOperation call when Among(call.TargetMethod, parses) => call.Arguments.Any(argument => Named(argument.Value)),
                IInvocationOperation call => Receiver(call) is { } receiver && Stripped(receiver) is IInvocationOperation listed && Among(listed.TargetMethod, listings)
                    && call.Arguments.Any(argument => Lambda(argument.Value) is { } function && Equated(Sole(function.Body))),
                _ => false,
            }
                ? [Diagnostic.Create(Descriptors.SameNameEnumMapping, operation.Syntax.GetLocation(), s_head.Match(operation.Syntax.ToString()).Value)]
                : []);
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class SelfNestingStateAnalyzer() : RasmAnalyzer(Descriptors.SelfNestingState) {
    protected override void Start(CompilationStartAnalysisContext start) {
        static ISymbol? Held(IOperation value) => Variable(Stripped(value)) ?? (Stripped(value) as IMemberReferenceOperation)?.Member;
        static IEnumerable<IOperation> Scope(IOperation operation) =>
            Chain(operation.Parent, static held => held.Parent).TakeWhile(static held => held is not (IAnonymousFunctionOperation or ILocalFunctionOperation or IMethodBodyBaseOperation));
        static bool Tested(ILoopOperation loop, ISymbol state) =>
            loop.Descendants().Any(held => held switch {
                IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals, LeftOperand: var left, RightOperand: var right } =>
                    Held(left) is not null && Held(right) is not null && (Same(Held(left), state) || Same(Held(right), state)),
                IInvocationOperation { TargetMethod.Name: nameof(Equals) } call => (call.Instance is { } instance && Same(Held(instance), state)) || call.Arguments.Any(argument => Same(Held(argument.Value), state)),
                _ => false,
            });
        static bool Wrapped(IOperation creation, ISymbol state) =>
            creation.ChildOperations.OfType<IArgumentOperation>().Any(argument => Same(Held(argument.Value), state)
                || (Stripped(argument.Value) is ICollectionExpressionOperation { Elements: var elements } && elements.Any(element => Same(Held(element), state))));
        static ISymbol? State(IOperation creation, IEnumerable<IOperation> scope) =>
            Consumer(creation) switch {
                ISimpleAssignmentOperation { Target: var target } => Held(target),
                IVariableInitializerOperation { Parent: IVariableDeclaratorOperation { Symbol: var next } } =>
                    scope.OfType<ILoopOperation>().SelectMany(static loop => loop.Descendants().OfType<ISimpleAssignmentOperation>())
                        .Where(assignment => Same(Held(assignment.Value), next)).Select(assignment => Held(assignment.Target)).FirstOrDefault(static held => held is not null),
                _ => null,
            };
        Report<IOperation>(start, [OperationKind.ObjectCreation, OperationKind.TypeParameterObjectCreation], (creation, _) =>
            Scope(creation).ToImmutableArray() is var scope && State(creation, scope) is { } state && Wrapped(creation, state)
            && scope.OfType<ILoopOperation>().Any(loop => loop.LoopKind is not LoopKind.ForEach && Tested(loop, state))
                ? [Diagnostic.Create(Descriptors.SelfNestingState, creation.Syntax.GetLocation(), state.Name)]
                : []);
    }
}

using System.Collections.Concurrent;
using System.Collections.Immutable;
using System.Collections.ObjectModel;
using System.Runtime.CompilerServices;
using System.Text;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers.Code;

// --- [OPERATIONS] ----------------------------------------------------------------------

file static class Drops {
    internal static bool Unused(IInvocationOperation call)
        => Discarded(call) && (Ancestor<ISimpleAssignmentOperation>(call, static _ => true)?.Target
            is not IParameterReferenceOperation { Parameter: { Name: "_" } parameter }
            || References(call, parameter).All(Written));
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public sealed class CoalescedStreamRule() : RuleSource(Descriptors.s_coalescedStream) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        INamedTypeSymbol? pooled = host.Type("T:Microsoft.IO.RecyclableMemoryStream");
        INamedTypeSymbol? index = host.Type("T:System.Index");
        ImmutableArray<ISymbol> buffers = host.Members("M:Microsoft.IO.RecyclableMemoryStream.GetBuffer");
        IMethodSymbol? sequence = host.Members("M:Microsoft.IO.RecyclableMemoryStream.GetReadOnlySequence").OfType<IMethodSymbol>().FirstOrDefault();
        IMethodSymbol? copied = host.Members("O:System.Buffers.BuffersExtensions.ToArray").OfType<IMethodSymbol>().FirstOrDefault();
        Runtime runtime = host.Table(static held => new Runtime(held));
        ImmutableArray<ISymbol> hashes = host.Members(
            "O:System.IO.Hashing.XxHash32.HashToUInt32", "O:System.IO.Hashing.XxHash64.HashToUInt64", "O:System.IO.Hashing.XxHash3.HashToUInt64",
            "O:System.IO.Hashing.XxHash128.HashToUInt128", "O:System.IO.Hashing.Crc32.HashToUInt32", "O:System.IO.Hashing.Crc64.HashToUInt64");
        string? Replacement(IInvocationOperation buffer, ISymbol stream)
            => buffer.Parent switch {
                var slice when slice switch {
                    IImplicitIndexerReferenceOperation indexed => indexed.Argument,
                    IArrayElementReferenceOperation { Indices: [var argument] } => argument,
                    _ => null,
                } is IRangeOperation range && (range.LeftOperand is null || Stripped(range.LeftOperand).ConstantValue.Value is 0
                        || (range.LeftOperand is IConversionOperation { OperatorMethod.ContainingType: var owner, Operand.ConstantValue.Value: 0 } && Same(owner, index)))
                    && range.RightOperand is { } end && LengthOf(end, stream, pooled, index) => "copy into the final array once",
                _ => Ancestor<IInvocationOperation>(buffer, call => Among(call.TargetMethod, runtime.Spans)) is { Arguments.Length: 3 } span
                    && Receiver(span) is { } array && Stripped(array) == buffer
                    && Argument(span, ordinal: 1)?.ConstantValue.Value is 0
                    && Argument(span, ordinal: 2) is { } length && LengthOf(length, stream, pooled, index)
                    && Ancestor<IArgumentOperation>(span, static _ => true) is { Parent: IInvocationOperation hash, Parameter.Ordinal: 0 } input
                    && Among(hash.TargetMethod, hashes)
                    && Chain(span.Parent, static parent => parent.Parent).TakeWhile(parent => parent != input)
                        .All(static parent => parent is IConversionOperation { IsImplicit: true } or IParenthesizedOperation)
                        ? "hash each segment"
                        : null,
            };
        return buffers.IsEmpty || sequence is null ? [] : [
            new Rule.Call(buffers, (operation, analysis) => {
                if (operation is IInvocationOperation { Instance: { } instance, SemanticModel: { } model } buffer && StableStream(instance) is { } stream
                    && !Quoted(buffer, host) && Replacement(buffer, stream) is { } replacement)
                    analysis.ReportDiagnostic(Descriptors.s_coalescedStream.With(
                        buffer.Syntax.GetLocation(), model,
                        buffer.Parent is IImplicitIndexerReferenceOperation or IArrayElementReferenceOperation && copied is not null
                            ? [Edits.Replace(buffer.Parent.Syntax, $"{instance}.{sequence}().{copied}()")]
                            : [],
                        analysis.CancellationToken, replacement));
            }),
        ];
    }

    private static bool LengthOf(IOperation operation, ISymbol stream, INamedTypeSymbol? pooled, INamedTypeSymbol? index)
        => Chain(operation, held => held switch {
            IConversionOperation { OperatorMethod: null, Type.SpecialType: SpecialType.System_Int32 } conversion => conversion.Operand,
            IConversionOperation { IsImplicit: true, OperatorMethod: { } member } conversion when Same(member.ContainingType, index) => conversion.Operand,
            IParenthesizedOperation parens => parens.Operand,
            _ => null,
        }).Last() is IPropertyReferenceOperation { Property.Name: nameof(Stream.Length), Instance: { } receiver } end
            && Same(end.Property.ContainingType, pooled) && Same(StableStream(receiver), stream);

    private static ISymbol? StableStream(IOperation instance)
        => Stripped(instance) switch {
            ILocalReferenceOperation { Local.RefKind: RefKind.None } local => local.Local,
            IParameterReferenceOperation { Parameter.RefKind: RefKind.None } parameter => parameter.Parameter,
            IFieldReferenceOperation {
                Field: { IsReadOnly: true, RefKind: RefKind.None } field,
                Instance: null or IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance },
            } => field,
            _ => null,
        };
}

public sealed class DroppedOutcomeRule() : RuleSource(Descriptors.s_droppedOutcome) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        Generated generated = host.Table(static held => new Generated(held));
        bool Outcome(IMethodSymbol method)
            => method.ReturnType.SpecialType is SpecialType.System_Boolean || method.ReturnType.AllInterfaces.Any(face => Same(face, generated.ValidationError));
        return [
            new Rule.Operation([OperationKind.Invocation], (found, analysis) => {
                if (found is IInvocationOperation { TargetMethod: var method } call && Outcome(method) && Drops.Unused(call)
                    && call.Arguments.Any(static argument => argument.Parameter?.RefKind is RefKind.Out) && !host.Defined(method, analysis.CancellationToken)
                    && host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                    && call.Arguments.Where(static argument => argument.Parameter?.RefKind is RefKind.Out
                        && argument.Value is IDeclarationExpressionOperation { Expression: ILocalReferenceOperation } or ILocalReferenceOperation)
                        .SelectMany(argument => flow.Reads(argument)).Any(read => !Checked(read, flow)))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_droppedOutcome, call.Syntax.GetLocation(), method.Name));
            }),
        ];
    }

    private static bool Checked(IOperation read, Flow flow)
        => Variable(read) is { } variable
        && (Consumer(read) switch {
            IConditionalAccessOperation { Operation: var held } => Stripped(held) == read,
            ICoalesceOperation { Value: var held } => Stripped(held) == read,
            ISwitchExpressionOperation { Value: var held } => Stripped(held) == read,
            var test => test is not null && Same(Subject(test, holds: null), variable),
        } || flow.Guarded(read, (condition, holds) => Same(Subject(condition, holds), variable)));

    private static ISymbol? Subject(IOperation test, bool? holds)
        => Stripped(test) switch {
            IIsPatternOperation { Value: var value, Pattern: var pattern } when Excludes(pattern, holds) => Variable(Stripped(value)),
            IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals, LeftOperand: var left, RightOperand: var right } comparison
                when holds is null || holds == (comparison.OperatorKind is BinaryOperatorKind.NotEquals)
                => Defaulted(right) ? Variable(Stripped(left)) : Defaulted(left) ? Variable(Stripped(right)) : null,
            _ => null,
        };

    private static bool Excludes(IPatternOperation pattern, bool? matches)
        => pattern switch {
            INegatedPatternOperation negated => Excludes(negated.Pattern, !matches),
            IConstantPatternOperation constant => matches is null || matches != Defaulted(constant.Value),
            IDeclarationPatternOperation { MatchesNull: true } or IDiscardPatternOperation => false,
            IRecursivePatternOperation or IDeclarationPatternOperation or ITypePatternOperation => matches is not false,
            _ => matches is null,
        };

    private static bool Defaulted(IOperation operand)
        => Null(operand) || Stripped(operand) is IDefaultValueOperation
        || operand.ConstantValue is { HasValue: true, Value: false or '\0' or 0 or 0U or 0L or 0UL or 0F or 0D or 0M or (byte)0 or (sbyte)0 or (short)0 or (ushort)0 };
}

public sealed class MissingAccessorTargetRule() : RuleSource(Descriptors.s_missingAccessorTarget) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        Runtime runtime = host.Table(static held => new Runtime(held));
        INamedTypeSymbol? accessor = runtime.Accessor;
        INamedTypeSymbol? stated = runtime.AccessorType;
        ISymbol? named = accessor?.GetMembers("Name").FirstOrDefault();
        IFieldSymbol? Item(string name) => runtime.AccessorKind?.GetMembers(name).OfType<IFieldSymbol>().FirstOrDefault();
        (IFieldSymbol? made, IFieldSymbol? method, IFieldSymbol? shared, IFieldSymbol? field, IFieldSymbol? global)
            = (Item("Constructor"), Item("Method"), Item("StaticMethod"), Item("Field"), Item("StaticField"));
        ImmutableArray<(IFieldSymbol? Kind, string Shown)> kinds = [
            (made, "constructor"), (method, "instance method"), (shared, "static method"), (field, "instance field"), (global, "static field"),
        ];
        INamedTypeSymbol? reference = accessor is null ? null : host.Whole.GetTypeByMetadataName(typeof(ReferenceAssemblyAttribute).FullName);
        INamedTypeSymbol? Spelled(string name)
            => name.Split([','], count: 2) is [var type, var assembly] && !type.Contains('[')
                && AssemblyIdentity.TryParseDisplayName(assembly.Trim(), out AssemblyIdentity? identity)
                && host.Whole.SourceModule.ReferencedAssemblySymbols.FirstOrDefault(held
                    => string.Equals(held.Identity.Name, identity.Name, StringComparison.OrdinalIgnoreCase)) is { } owner
                    ? owner.GetTypeByMetadataName(type.Trim())
                    : null;
        INamedTypeSymbol? Target(ITypeSymbol type, ImmutableArray<AttributeData> marks)
            => marks.FirstOrDefault(mark => Same(mark.AttributeClass, stated)) is { } mark
                ? mark.ConstructorArguments is [{ Value: string name }] ? Spelled(name) : null
                : type is INamedTypeSymbol { TypeKind: not TypeKind.Error } local && Sourced(local) ? local
                : type is INamedTypeSymbol { TypeKind: not TypeKind.Error } held && held.OriginalDefinition.GetDocumentationCommentId() is { } id
                    ? DocumentationCommentId.GetFirstSymbolForDeclarationId(id, host.Whole) as INamedTypeSymbol
                    : null;
        bool MatchesSignature(ITypeSymbol declared, ITypeSymbol written, ImmutableArray<AttributeData> marks)
            => marks.Any(mark => Same(mark.AttributeClass, stated)) || Open(declared) || Open(written)
            || string.Equals(DocumentationCommentId.CreateReferenceId(declared), DocumentationCommentId.CreateReferenceId(written), StringComparison.Ordinal);
        bool Matched(ImmutableArray<IParameterSymbol> declared, ImmutableArray<IParameterSymbol> written)
            => declared.Length == written.Length
            && declared.Zip(written, (held, given) => (held.RefKind is RefKind.None) == (given.RefKind is RefKind.None)
                && MatchesSignature(held.Type, given.Type, given.GetAttributes())).All(static same => same);
        bool Declares(INamedTypeSymbol type, IFieldSymbol kind, string name, IMethodSymbol accessing)
            => Same(kind, made) ? type.InstanceConstructors.Any(found => Matched(found.Parameters, accessing.Parameters))
                : Same(kind, method) || Same(kind, shared) ? Members(type, name).Any(found => found.IsStatic == Same(kind, shared)
                    && found.Arity == accessing.Arity && (found.RefKind is RefKind.None) == (accessing.RefKind is RefKind.None)
                && Matched(found.Parameters, accessing.Parameters.RemoveAt(0)) && MatchesSignature(found.ReturnType, accessing.ReturnType, accessing.GetReturnTypeAttributes()))
                : type.GetMembers(name).Any(found => found.IsStatic == Same(kind, global) && found switch {
                    IFieldSymbol held => MatchesSignature(held.Type, accessing.ReturnType, accessing.GetReturnTypeAttributes()),
                    IEventSymbol raised => MatchesSignature(raised.Type, accessing.ReturnType, accessing.GetReturnTypeAttributes()),
                    _ => false,
                });
        return accessor is null ? [] : [
            new Rule.Symbol([SymbolKind.Method], (symbol, analysis) => {
                if (symbol is IMethodSymbol { IsExtern: true } accessing && Marked(accessing, accessor) is { ConstructorArguments: [{ Value: var value }] } mark
                    && kinds.FirstOrDefault(row => row.Kind is { } held && Equals(held.ConstantValue, value)) is { Kind: { } kind } row
                    && (Same(kind, made) ? Target(accessing.ReturnType, accessing.GetReturnTypeAttributes())
                        : accessing.Parameters is [var first, ..] ? Target(first.Type, first.GetAttributes()) : null) is { } type
                    && (Sourced(type) || Marked(type.ContainingAssembly, reference) is null)
                        && (mark.Option(named).Value as string ?? accessing.Name) is var name && !Declares(type, kind, name, accessing))
                    analysis.ReportDiagnostic(Diagnostic.Create(
                        Descriptors.s_missingAccessorTarget, accessing.Locations[0], accessing.Name, row.Shown, Same(kind, made) ? type.Name : name,
                        type.ToDisplayString(s_shown), $"{type.ContainingAssembly.Identity.Name} {type.ContainingAssembly.Identity.Version}"));
            }),
        ];
    }

    private static bool Open(ITypeSymbol type)
        => type switch {
            ITypeParameterSymbol => true,
            IArrayTypeSymbol { ElementType: var element } => Open(element),
            IPointerTypeSymbol { PointedAtType: var pointed } => Open(pointed),
            INamedTypeSymbol { TypeArguments: var arguments } => arguments.Any(Open),
            _ => false,
        };
}

public sealed class DroppedStructEditRule() : RuleSource(Descriptors.s_droppedStructEdit) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        Runtime runtime = host.Table(static held => new Runtime(held));
        ConcurrentDictionary<ITypeSymbol, bool> owned = new(SymbolEqualityComparer.Default);
        ConcurrentDictionary<IMethodSymbol, bool> mutating = new(SymbolEqualityComparer.Default);
        static bool ReceiverWrite(IOperation operation)
            => operation is IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance }
            && Chain(operation, static held => held.Parent is IMemberReferenceOperation member && member.Instance == held ? member : null)
                .Any(static held => Written(held) || (held.Parent is IInvocationOperation { TargetMethod.IsReadOnly: false } call && call.Instance == held));
        bool Mutates(IMethodSymbol method, CancellationToken cancellation)
            => method.DeclaringSyntaxReferences.IsEmpty || method.IsExtern || method.DeclaringSyntaxReferences.Any(reference =>
                host.Compilation.GetSemanticModel(reference.SyntaxTree).GetOperation(reference.GetSyntax(cancellation), cancellation)
                    ?.DescendantsAndSelf().Any(ReceiverWrite) is not false);
        return [
            new Rule.Operation([OperationKind.Invocation], (found, analysis) => {
                if (found is IInvocationOperation {
                        TargetMethod: { IsStatic: false, IsReadOnly: false, ContainingType: { TypeKind: TypeKind.Struct, IsReadOnly: false } owner } method,
                        Instance: { } instance,
                    } call
                    && Drops.Unused(call) && !call.Arguments.Any(static argument => argument.Parameter?.RefKind is RefKind.Out)
                    && !Contracts(method).Any(contract => Among(contract, runtime.Releases))
                    && Copied(Stripped(instance), analysis.ContainingSymbol)
                    && owned.GetOrAdd(owner, Owns)
                    && mutating.GetOrAdd(method.OriginalDefinition, held => Mutates(held, analysis.CancellationToken)))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_droppedStructEdit, call.Syntax.GetLocation(), method.Name, instance.Syntax));
            }),
        ];
    }

    private static bool Copied(IOperation instance, ISymbol container)
        => instance switch {
            IPropertyReferenceOperation { Property.ReturnsByRef: false } => true,
            IInvocationOperation { TargetMethod.ReturnsByRef: false } => true,
            IFieldReferenceOperation { Field: { IsReadOnly: true } field }
                => !(container is IMethodSymbol { MethodKind: MethodKind.Constructor or MethodKind.StaticConstructor } or IMethodSymbol { IsInitOnly: true }
                    && Same(container.ContainingType, field.ContainingType)),
            IParameterReferenceOperation { Parameter.RefKind: RefKind.In or RefKind.RefReadOnlyParameter } => true,
            ILocalReferenceOperation { Local: { IsForEach: true, RefKind: RefKind.None } or { RefKind: RefKind.RefReadOnly } } => true,
            IFieldReferenceOperation { Instance: { } receiver } => Copied(receiver, container),
            _ => false,
        };

    private static bool Owns(ITypeSymbol type)
        => type.IsUnmanagedType && type.GetMembers().OfType<IFieldSymbol>().Where(static field => !field.IsStatic).All(static field => field.Type switch {
            IPointerTypeSymbol or IFunctionPointerTypeSymbol => false,
            { SpecialType: SpecialType.System_IntPtr or SpecialType.System_UIntPtr } => false,
            { SpecialType: not SpecialType.None } => true,
            { TypeKind: TypeKind.Struct } nested => Owns(nested),
            _ => true,
        });
}

public sealed class TrySiblingRule() : RuleSource(Descriptors.s_trySibling, Descriptors.s_trySiblingAcross) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        Across across = new();
        INamedTypeSymbol? binary = host.Type("T:System.Buffers.Binary.BinaryPrimitives");
        INamedTypeSymbol? enumeration = host.Type(typeof(Enum));
        INamedTypeSymbol? parsable = host.Type("T:System.IParsable`1");
        INamedTypeSymbol? half = host.Type("T:System.Half");
        Runtime runtime = host.Table(static held => new Runtime(held));
        ImmutableArray<ISymbol> selecting = host.Members($"O:{typeof(Enumerable).FullName}.{nameof(Enumerable.Select)}");
        ImmutableArray<INamedTypeSymbol> indexed = [
            .. new[] {
                typeof(Dictionary<,>), typeof(IDictionary<,>), typeof(IReadOnlyDictionary<,>), typeof(SortedDictionary<,>), typeof(SortedList<,>),
                typeof(ReadOnlyDictionary<,>), typeof(ConcurrentDictionary<,>), typeof(ImmutableDictionary<,>), typeof(IImmutableDictionary<,>),
                typeof(ImmutableSortedDictionary<,>),
            }.Select(host.Type).OfType<INamedTypeSymbol>(),
            .. host.Members("T:System.Collections.Frozen.FrozenDictionary`2").OfType<INamedTypeSymbol>(),
            .. host.Table(static held => new LanguageExtTypes(held)).Maps,
        ];
        ImmutableArray<IMethodSymbol> membership = [.. indexed.SelectMany(static type => Members(type, nameof(IDictionary<,>.ContainsKey)))];
        ImmutableArray<IMethodSymbol> removals = [
            .. indexed.SelectMany(static type => Members(type, nameof(IDictionary<,>.Remove), nameof(ConcurrentDictionary<,>.TryRemove), nameof(Dictionary<,>.Clear)))
                .Where(static method => method.ReturnsVoid || method.ReturnType.SpecialType is SpecialType.System_Boolean),
            .. Members(host.Type(typeof(ICollection<>)), nameof(ICollection<>.Clear)),
        ];
        ImmutableArray<IPropertySymbol> keys = [.. indexed.SelectMany(static type => type.GetMembers(nameof(IDictionary<,>.Keys))).OfType<IPropertySymbol>()];
        ConcurrentDictionary<IMethodSymbol, IMethodSymbol?> siblings = new(SymbolEqualityComparer.Default);
        ConcurrentDictionary<IMethodSymbol, IMethodSymbol?> refusals = new(SymbolEqualityComparer.Default);
        IMethodSymbol? Throwing(IOperation operation)
            => operation switch {
                IInvocationOperation { TargetMethod: { ReturnsVoid: false, MethodKind: MethodKind.Ordinary } called } => called.ReducedFrom ?? called,
                IPropertyReferenceOperation { Property: { IsIndexer: true, GetMethod: { } getter }, Instance: not null } read
                    when !Written(read) && Among(getter.ContainingType, indexed) => getter,
                _ => null,
            };
        bool Parsed(IMethodSymbol method)
            => method.Name is nameof(int.Parse) && (Same(method.ContainingType, enumeration) || method.ContainingType.AllInterfaces.Any(face => Same(face, parsable)));
        int Width(ITypeSymbol result)
            => result.SpecialType switch {
                SpecialType.System_Byte or SpecialType.System_SByte => sizeof(byte),
                SpecialType.System_Int16 or SpecialType.System_UInt16 or SpecialType.System_Char => sizeof(short),
                SpecialType.System_Int32 or SpecialType.System_UInt32 or SpecialType.System_Single => sizeof(int),
                SpecialType.System_Int64 or SpecialType.System_UInt64 or SpecialType.System_Double => sizeof(long),
                _ when Same(result, half) => sizeof(short),
                _ when Among(result, runtime.Wide) => 2 * sizeof(long),
                _ => 0,
            };
        bool Short(IInvocationOperation read, IMethodSymbol method, Flow flow)
            => read.Arguments is [var source] && Width(method.ReturnType) is > 0 and var width && Stripped(source.Value) switch {
                IUtf8StringOperation literal => Encoding.UTF8.GetByteCount(literal.Value) < width,
                IArrayCreationOperation { DimensionSizes: [{ ConstantValue: { HasValue: true, Value: int length } }] } => length < width,
                ICollectionExpressionOperation literal when literal.Elements.All(static item => item is not ISpreadOperation) => literal.Elements.Length < width,
                var supplied => Incoming(supplied, flow) && !(Stable(supplied) && flow.Guarded(read, (condition, holds)
                    => condition is IBinaryOperation { LeftOperand: var left, RightOperand: var right, OperatorKind: var test }
                    && (AtLeast(left, right, supplied, test, holds, width) || AtLeast(right, left, supplied, Reversed(test), holds, width)))),
            };
        bool Checked(IPropertyReferenceOperation read, IOperation receiver, IOperation key, IMethodSymbol sibling, Flow flow) {
            bool Tests(IOperation held)
                => Stripped(held) is IInvocationOperation { Instance: { } map, TargetMethod: var test } call
                && Same(test.ContainingType, read.Property.ContainingType) && (Same(test, sibling) || Among(test, membership))
                && Argument(call, ordinal: 0) is { } tested && SameOperand(receiver, map) && SameOperand(key, tested);
            bool Removes(IOperation held)
                => held is IInvocationOperation { Instance: { } map, TargetMethod: var method } call
                && Fulfills(method, candidate => Among(candidate, removals)) && SameOperand(receiver, map)
                && (call.Arguments.IsEmpty || (Argument(call, 0) is { } removed && SameOperand(key, removed)));
            return Stable(receiver) && (Stripped(key).ConstantValue.HasValue || Stable(key))
                && flow.Guarded(read, (condition, holds) => holds && Tests(condition))
                && !flow.Before(read, held => Tests(held) || Removes(held)).Nearest.Any(held => Removes(held) && flow.Reaches(held, read, Tests));
        }

        bool Selected(IPropertyReferenceOperation read, IOperation receiver, IOperation key)
            => Variable(Stripped(key)) is IParameterSymbol { Ordinal: 0, ContainingSymbol: var owner }
            && Ancestor<IAnonymousFunctionOperation>(read, static _ => true) is {
                Symbol: var selector, Parent: IDelegateCreationOperation { Parent: IArgumentOperation { Parent: IInvocationOperation selected } }, Body: var body,
            }
            && Same(owner, selector) && Sole(body) == read && Among(selected.TargetMethod, selecting)
            && Receiver(selected) is { } source && Stripped(source) is IPropertyReferenceOperation { Instance: { } map, Property: var property }
            && Among(property, keys) && Same(property.ContainingType, read.Property.ContainingType) && SameOperand(receiver, map);
        bool Local(IMethodSymbol method, IOperation operation) => method.DeclaringSyntaxReferences.All(reference => reference.SyntaxTree == operation.Syntax.SyntaxTree);
        bool Refused(IOperation operation, IMethodSymbol method, IMethodSymbol sibling, Flow flow)
            => operation switch {
                IPropertyReferenceOperation { Instance: { } receiver, Arguments: [var key] } read
                    => Incoming(receiver, flow) && !Checked(read, receiver, key.Value, sibling, flow) && !Selected(read, receiver, key.Value),
                IInvocationOperation read when Same(method.ContainingType, binary) => Short(read, method, flow),
                IInvocationOperation parse when Parsed(method) => Receiver(parse) is { } input && Incoming(input, flow),
                _ => false,
            };
        return [
            new Rule.Operation([OperationKind.Invocation, OperationKind.PropertyReference], (operation, analysis) => {
                if (Throwing(operation) is not { } method) return;

                IMethodSymbol? candidate = siblings.GetOrAdd(method, Sibling);
                if (candidate is null && !Sourced(method)) return;

                ISymbol within = analysis.ContainingSymbol.ContainingType ?? (ISymbol)host.Compilation.Assembly;
                ISymbol caller = Enclosing(analysis.ContainingSymbol);
                Flow flow = host.Flow(operation, analysis.GetControlFlowGraph(), analysis.CancellationToken);
                void Report(IMethodSymbol sibling) {
                    if (!Same(caller, sibling) && host.Compilation.IsSymbolAccessibleWithin(sibling, within))
                        analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_trySibling, operation.Syntax.GetLocation(), operation.Syntax, sibling.Name));
                }

                if (operation is IInvocationOperation { SemanticModel: { } model } called && Sourced(method) && FixedDispatch(method)
                    && called.Arguments.Any(argument => Incoming(argument.Value, flow))) {
                    if (!Local(method, called))
                        across.Held.Enqueue((called.Syntax.GetReference(), method.OriginalDefinition, within, caller));
                    else if (refusals.GetOrAdd(method.OriginalDefinition, held =>
                        Forwarding(held, tree => tree == model.SyntaxTree ? model : null, analysis.CancellationToken).FirstOrDefault()) is { } tried)
                        Report(tried);
                }
                else if (candidate is { } sibling && Refused(operation, method, sibling, flow))
                    Report(sibling);
            }),
            new Rule.Assembly(() => across),
        ];
    }

    private static IEnumerable<IMethodSymbol> Forwarding(IMethodSymbol method, Func<SyntaxTree, SemanticModel?> model, CancellationToken token)
        => (from reference in method.DeclaringSyntaxReferences
            let declaration = model(reference.SyntaxTree)?.GetOperation(reference.GetSyntax(token), token) as IMethodBodyOperation
            select declaration?.BlockBody ?? declaration?.ExpressionBody)
            .OfType<IBlockOperation>().Select(body => RefusesWith(body, method)).OfType<IMethodSymbol>();

    private sealed record Across : Ledger {
        internal ConcurrentQueue<(SyntaxReference Site, IMethodSymbol Method, ISymbol Within, ISymbol Caller)> Held { get; } = new();

        internal override ImmutableArray<OperationKind> Kinds => [];

        internal override void See(IOperation found, OperationAnalysisContext analysis) { }

        internal override void Close(CompilationAnalysisContext end) {
            foreach (Diagnostic finding in
                from groupRows in Held.GroupBy(static row => row.Method, SymbolEqualityComparer.Default)
                let method = groupRows.First().Method
                from sibling in Forwarding(method, tree => end.Compilation.GetSemanticModel(tree), end.CancellationToken).Take(1)
                from row in groupRows
                where !Same(row.Caller, sibling) && end.Compilation.IsSymbolAccessibleWithin(sibling, row.Within)
                let site = row.Site.GetSyntax(end.CancellationToken)
                select Diagnostic.Create(Descriptors.s_trySiblingAcross, site.GetLocation(), site, sibling.Name))
                end.ReportDiagnostic(finding);
        }
    }

    private static IMethodSymbol? Sibling(IMethodSymbol method)
        => (from candidate in method.ContainingType.GetMembers(method.MethodKind is MethodKind.PropertyGet
            ? nameof(IDictionary<,>.TryGetValue) : $"Try{method.Name}").OfType<IMethodSymbol>()
            where candidate.Arity == method.Arity && candidate.IsStatic == method.IsStatic && candidate.Parameters.Length == method.Parameters.Length + 1
            let tried = candidate.IsGenericMethod ? candidate.Construct([.. method.TypeArguments]) : candidate
            where Compatible(method, tried)
            select tried).FirstOrDefault();

    private static bool Compatible(IMethodSymbol method, IMethodSymbol tried)
        => tried is { ReturnType.SpecialType: SpecialType.System_Boolean, Parameters: [.., { RefKind: RefKind.Out, Type: var result }] }
        && tried.Parameters.Length == method.Parameters.Length + 1 && SymbolEqualityComparer.Default.Equals(result, method.ReturnType)
        && method.Parameters.Zip(tried.Parameters, static (held, other) => held.RefKind == other.RefKind && SymbolEqualityComparer.Default.Equals(held.Type, other.Type))
            .All(static same => same);

    private static bool Incoming(IOperation value, Flow flow)
        => flow.Origins(Stripped(value)).Any(static origin => origin is IParameterReferenceOperation {
            Parameter.ContainingSymbol: IMethodSymbol { MethodKind: MethodKind.Ordinary }
                or IMethodSymbol { MethodKind: MethodKind.Constructor, DeclaredAccessibility: not Accessibility.Private },
        });

    private static bool SameOperand(IOperation first, IOperation second)
        => (Stripped(first), Stripped(second)) switch {
            ( { ConstantValue: { HasValue: true, Value: var a }, Type: var firstType }, { ConstantValue: { HasValue: true, Value: var b }, Type: var secondType })
                => SymbolEqualityComparer.Default.Equals(firstType, secondType) && Equals(a, b),
            (var a, var b) => Same(Variable(a), Variable(b)),
        };

    private static bool Stable(IOperation value)
        => Variable(Stripped(value)) is { } variable
        && variable is not (ILocalSymbol { RefKind: not RefKind.None } or IParameterSymbol { RefKind: not RefKind.None })
        && !References(value, variable).Any(Written);

    private static bool AtLeast(IOperation length, IOperation threshold, IOperation supplied, BinaryOperatorKind test, bool holds, int width)
        => length is IPropertyReferenceOperation { Instance: { } measured, Property.Name: nameof(ReadOnlySpan<>.Length) }
        && threshold.ConstantValue is { HasValue: true, Value: int limit }
        && SameOperand(supplied, measured) && (test, holds) switch {
            (BinaryOperatorKind.GreaterThanOrEqual, true) or (BinaryOperatorKind.LessThan, false) => limit >= width,
            (BinaryOperatorKind.GreaterThan, true) or (BinaryOperatorKind.LessThanOrEqual, false) => limit >= width - 1,
            (BinaryOperatorKind.Equals, true) or (BinaryOperatorKind.NotEquals, false) => limit >= width,
            _ => false,
        };

    private static BinaryOperatorKind Reversed(BinaryOperatorKind test)
        => test switch {
            BinaryOperatorKind.GreaterThanOrEqual => BinaryOperatorKind.LessThanOrEqual,
            BinaryOperatorKind.GreaterThan => BinaryOperatorKind.LessThan,
            BinaryOperatorKind.LessThanOrEqual => BinaryOperatorKind.GreaterThanOrEqual,
            BinaryOperatorKind.LessThan => BinaryOperatorKind.GreaterThan,
            _ => test,
        };

    private static IMethodSymbol? RefusesWith(IBlockOperation body, IMethodSymbol method)
        => body.Operations switch {
            [IReturnOperation { ReturnedValue: { } value }] when Stripped(value) is IConditionalOperation choice => (choice, choice.WhenFalse),
            [IConditionalOperation branch, var next] when branch.WhenFalse is null => (branch, next),
            [IConditionalOperation branch] => (branch, branch.WhenFalse),
            _ => default,
        } is ( { Condition: var test, WhenTrue: var yes }, { } no)
        && (Stripped(test) is IUnaryOperation { OperatorKind: UnaryOperatorKind.Not, OperatorMethod: null, Operand: var negated }
            ? (negated, no, yes) : (test, yes, no)) is (IInvocationOperation {
                Instance: null or IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance }, TargetMethod: var tried,
            } condition, var result, var refusal)
        && (Same(tried.ContainingType, method.ContainingType) ? Same(tried, Sibling(method)) : method.IsStatic && tried.IsStatic && Compatible(method, tried))
        && Branch(refusal) is IThrowOperation
        && condition.Arguments.FirstOrDefault(argument => argument.Parameter?.Ordinal == method.Parameters.Length) is { Value: var output }
        && Same(Variable(Branch(result)), Variable(output is IDeclarationExpressionOperation declared ? declared.Expression : output))
        && condition.Arguments.All(argument => argument.Parameter?.Ordinal == method.Parameters.Length
            || (Stripped(argument.Value) is IParameterReferenceOperation held
                && held.Parameter.Ordinal == argument.Parameter?.Ordinal && Same(held.Parameter.ContainingSymbol, method)))
            ? tried
            : null;

    private static IOperation Branch(IOperation operation)
        => operation switch {
            IBlockOperation { Operations: [var only] } => Branch(only),
            IReturnOperation { ReturnedValue: { } value } => Stripped(value),
            _ => Stripped(operation),
        };
}

public sealed class EncodedHandoffRule() : RuleSource(Descriptors.s_encodedHandoff) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        INamedTypeSymbol? stream = host.Type(typeof(Stream));
        INamedTypeSymbol? options = host.Type("T:SkiaSharp.SKPngEncoderOptions");
        ImmutableArray<ISymbol> formats = host.Members("F:SkiaSharp.SKEncodedImageFormat.Png", "F:Eto.Drawing.ImageFormat.Png", "P:System.Drawing.Imaging.ImageFormat.Png");
        ImmutableArray<ISymbol> encoders = host.Members(
            "O:SkiaSharp.SKImage.Encode", "O:SkiaSharp.SKBitmap.Encode", "O:SkiaSharp.SKPixmap.Encode", "O:Eto.Drawing.Bitmap.ToByteArray", "O:Eto.Drawing.Bitmap.Save",
            "O:System.Drawing.Image.Save");
        ImmutableArray<ISymbol> decoders = [
            .. host.Members(
                    "O:SkiaSharp.SKImage.FromEncodedData", "O:SkiaSharp.SKBitmap.Decode", "O:SkiaSharp.SKCodec.Create", "O:System.Drawing.Image.FromStream",
                    "O:Eto.Drawing.Bitmap.#ctor", "O:Eto.Drawing.Icon.#ctor", "O:System.Drawing.Bitmap.#ctor")
                .Where(member => member is not IMethodSymbol { MethodKind: MethodKind.Constructor } made
                    || made.Parameters.Any(parameter => Same(parameter.Type, stream) || parameter.Type is IArrayTypeSymbol { ElementType.SpecialType: SpecialType.System_Byte })),
        ];
        ImmutableArray<ISymbol> copies = host.Members(
            $"O:{typeof(MemoryStream).FullName}.{nameof(MemoryStream.ToArray)}", $"O:{typeof(MemoryStream).FullName}.{nameof(MemoryStream.GetBuffer)}",
            "O:SkiaSharp.SKData.ToArray", "O:SkiaSharp.SKData.AsSpan", "O:SkiaSharp.SKData.AsStream");
        ImmutableArray<IMethodSymbol> writes = Members(
            stream, nameof(Stream.SetLength), nameof(Stream.Write), nameof(Stream.WriteByte), nameof(Stream.WriteAsync), nameof(Stream.BeginWrite));
        ImmutableArray<IMethodSymbol> copiesTo = Members(stream, nameof(Stream.CopyTo), nameof(Stream.CopyToAsync));
        bool Streamed(ITypeSymbol? type) => stream is not null && Derives(type, stream);
        bool Chosen(IOperation value, ISymbol format)
            => format is IFieldSymbol { HasConstantValue: true } field && value.ConstantValue is { HasValue: true } supplied
                ? Equals(supplied.Value, field.ConstantValue)
                : Stripped(value) is IMemberReferenceOperation reference && Same(reference.Member, format);
        bool Png(IInvocationOperation call)
            => call.Arguments.Any(argument => argument.Parameter is { Type: var type }
                && (Same(type, options) || formats.Any(format => Same(type, format.ContainingType) && Chosen(argument.Value, format))));
        IOperation? Copied(IOperation held) => held is IInvocationOperation { Instance: { } source } call && Among(call.TargetMethod, copies) ? source : null;
        bool Carries(IOperation input, IOperation observed, Flow flow)
            => flow.Origins(input).Any(origin => origin == observed
                || (origin is IParameterReferenceOperation sent && observed is IParameterReferenceOperation read && Same(sent.Parameter, read.Parameter)));
        bool Encodes(IInvocationOperation prior, IOperation observed, Flow flow)
            => Among(prior.TargetMethod, encoders) && prior.Arguments.Any(output => Streamed(output.Parameter?.Type) && Carries(output.Value, observed, flow));
        bool Overwrites(IInvocationOperation prior, IOperation observed, Flow flow)
            => (prior.Instance is { } target && Overridden(prior.TargetMethod).Any(method => Among(method, writes)) && Carries(target, observed, flow))
            || (Overridden(prior.TargetMethod).Any(method => Among(method, copiesTo)) && Argument(prior, 0) is { } destination && Carries(destination, observed, flow));
        IEnumerable<IInvocationOperation> Prior(IOperation decoder, IOperation observed, Flow flow)
            => flow.Before(decoder, held => held is IInvocationOperation prior && (Encodes(prior, observed, flow) || Overwrites(prior, observed, flow))).Nearest
                .OfType<IInvocationOperation>().Where(prior => Encodes(prior, observed, flow));
        IInvocationOperation? Encoder(IOperation decoder, Flow flow)
            => (from argument in decoder.ChildOperations.OfType<IArgumentOperation>()
                from origin in flow.Origins(argument.Value, Copied)
                from encoded in origin switch {
                    IInvocationOperation call when Among(call.TargetMethod, encoders) => [call],
                    { Type: var type } when Streamed(type) => Prior(decoder, origin, flow),
                    _ => [],
                }
                where Png(encoded)
                select encoded).FirstOrDefault();
        return encoders.IsEmpty || decoders.IsEmpty ? [] : [
            new Rule.Call(decoders, (operation, analysis) => {
                if (operation is not IMethodReferenceOperation && Target(operation) is IMethodSymbol decoder
                    && Encoder(operation, host.Flow(operation, analysis.GetControlFlowGraph(), analysis.CancellationToken)) is { } encoder)
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_encodedHandoff, operation.Syntax.GetLocation(), Label(decoder), Label(encoder.TargetMethod)));
            }),
        ];
    }
}

using System.Globalization;
using System.Linq.Expressions;
using System.Reflection;
using System.Text.RegularExpressions;
using LanguageExt.ClassInstances;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Events;
using Rasm.RhinoCommon.PlugIns.Commands;
using Rasm.Traversals;
using Rasm.Unicode;
using Rhino;
using Rhino.DocObjects;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Documents.Annotation;

// --- [TYPES] ---------------------------------------------------------------------------

file sealed class FieldCalls : ExpressionVisitor {
    private bool _found;

    internal static bool In(Expression node) {
        FieldCalls calls = new();
        _ = calls.Visit(node);
        return calls._found;
    }

    protected override Expression VisitMethodCall(MethodCallExpression node) {
        _found |= node.Method.DeclaringType == typeof(TextFields);
        return base.VisitMethodCall(node);
    }
}

public sealed partial record FieldText {
    private sealed record Hole(Func<string?, string> Written) : IFormattable {
        public string ToString(string? format, IFormatProvider? formatProvider) => Written(format);
    }

    private const char Mark = '\uffff';

    private static readonly Regex s_escaped = new(
        $"""[\x00-\x1f"\\%]|(?=import|exec|clr|{string.Join('|', typeof(TextFields).GetMethods(BindingFlags.Public | BindingFlags.Static).Select(static field => field.Name).Distinct(StringComparer.Ordinal))})[a-z]""",
        RegexOptions.IgnoreCase | RegexOptions.CultureInvariant);

    private static readonly string s_percent = $"%<{Quoted("%")}>%";

    private static readonly HashMap<ExpressionType, string> s_operators = HashMap(
        (ExpressionType.Add, "+"), (ExpressionType.AddChecked, "+"), (ExpressionType.Subtract, "-"), (ExpressionType.SubtractChecked, "-"),
        (ExpressionType.Multiply, "*"), (ExpressionType.MultiplyChecked, "*"), (ExpressionType.Divide, "/"));

    [GeneratedRegex(@"(?<!\{)(?:\{\{)*\{\d+,", RegexOptions.CultureInvariant)]
    private static partial Regex Padding { get; }

    [GeneratedRegex("%<.*?>%", RegexOptions.CultureInvariant | RegexOptions.Singleline)]
    private static partial Regex Fields { get; }

    public string Formula { get; }

    private FieldText(string formula) => Formula = formula;

    public override string ToString() => Formula;

    public static implicit operator string(FieldText text) => text.Formula;

    // --- [WRITING]

    public static Fin<FieldText> Of(Expression<Func<FormattableString>> text, Option<string> missing = default)
        => from written in text.Body is MethodCallExpression { Arguments: [ConstantExpression { Value: string format }, var values] } && !Padding.IsMatch(format)
               ? Fin.Succ((Format: format, Holes: values is NewArrayExpression array ? toSeq(array.Expressions) : Seq<Expression>()))
               : Fault.Of(RhinoReason.Unsupported, text.ToString())
           from holes in written.Holes.Traverse(hole => Held(hole, missing)).As()
           select new FieldText(Ordered(string.Format(CultureInfo.InvariantCulture, written.Format, [.. holes])));

    public static IO<FieldText> Follow(RhinoDoc doc, string key, Func<RhinoDoc, Option<string>> read, Option<HostEvent<Unit>> changed = default)
        => doc.Follow(
            from text in IO.lift(Of(() => $"{TextFields.DocumentText(key)}"))
            let fields = doc.RuntimeData.GetValue(typeof(FieldText), static _ => Atom(HashMap<EqStringOrdinalIgnoreCase, string, IO<Unit>>()))
            let write = (from held in UserText.Get(doc, key)
                         let value = read(doc).Map(static raw => VisualOrder.Of(raw, CultureInfo.InvariantCulture)).Bind(Conversions.Present)
                         from written in unless(held == value, Scopes.Changed(() => doc.UndoRecordingEnabled, enabled => doc.UndoRecordingEnabled = enabled, value: false)
                             >> UserText.Write(doc, HashMap<EqStringOrdinalIgnoreCase, string, Option<string>>((key, value)))).As()
                         select written).Bracket().OnMainThread
            from registered in Scopes.Acquired(fields.SwapIO(rows => rows.TryAdd(key, write))
                    .Bind(rows => IO.lift(rows.Find(key).Filter(existing => ReferenceEquals(existing, write)).ToFin(Fault.Of(RhinoReason.Taken, key)))),
                _ => fields.SwapIO(rows => rows.Remove(key)).Map(unit))
            let changes = changed.IfNone(() => DocumentEvents.ModelChanged(doc) + (doc.IsHeadless ? Commits.Closing(doc) : HostEvent.Empty<Unit>()))
            from followed in (changes + RhinoCommands.Ended.In(doc).Signal()
                    + DocumentEvents.UserTextChanged.In(doc).Choose(args => Conversions.Present(key.Equals(args.Key, StringComparison.OrdinalIgnoreCase), unit)))
                .Signal(perTurn: true).Within(_ => registered)
            from written in registered
            select text).Map(static life => life.Value).OnMainThread;

    internal static IO<Unit> Refresh(RhinoDoc doc)
        => IO.lift(() => doc.RuntimeData.TryGetValue<Atom<HashMap<EqStringOrdinalIgnoreCase, string, IO<Unit>>>>(typeof(FieldText))?.Value ?? [])
            .Bind(static rows => rows.Values.RunEvery()).OnMainThread;

    private static Fin<Hole> Held(Expression node, Option<string> missing) {
        Expression hole = node is UnaryExpression { NodeType: ExpressionType.Convert, Operand: var operand } && node.Type == typeof(object) ? operand : node;
        return FieldCalls.In(hole)
            ? Formulated(hole).Map(formula => missing.Map(static shown => Quoted(shown is "" ? " " : shown)).Map(shown =>
                $"""([found for found in [{formula}] if found not in (u"####",u"#####")]+[{shown}])[0]""").IfNone(formula)).Map(formula => new Hole(format =>
                $"{Mark}%<{(format is null || hole.Type == typeof(string) ? formula : $"({formula}).ToString({Quoted(format)})")}>%{Mark}"))
            : Value(hole).Map(value => new Hole(format => Conversions.Unset(value.Map(held => held switch {
                FieldText field => $"{Mark}{field.Formula}{Mark}",
                IFormattable number => Isolated(number.ToString(format, CultureInfo.InvariantCulture)),
                _ => Isolated($"{held}"),
            }))));
    }

    private static string Ordered(string composed) {
        Seq<(string Text, Option<string> Place)> parts = toSeq(composed.Split(Mark))
            .Map(static (part, index) => (Text: part, Place: int.IsOddInteger(index) ? Some(char.ConvertFromUtf32(0x100000 + index)) : None)).Strict();
        return parts.Fold(
            VisualOrder.Of(string.Concat(parts.Map(static part => part.Place.Map(Isolated).IfNone(part.Text))), CultureInfo.InvariantCulture)
                .Replace("%<", $"{s_percent}<", StringComparison.Ordinal),
            static (text, part) => part.Place.Map(place => text.Replace(place, part.Text, StringComparison.Ordinal)).IfNone(text));
    }

    private static string Isolated(string text) => $"\u2068{text}\u2069";

    private static Fin<string> Formulated(Expression node)
        => node switch {
            _ when !FieldCalls.In(node) => Value(node).Map(static value => value.Map(static held => held switch {
                string text => Quoted(text),
                IFormattable number => number.ToString(format: null, CultureInfo.InvariantCulture),
                _ => Quoted($"{held}"),
            }).IfNone("None")),
            UnaryExpression { NodeType: ExpressionType.Convert or ExpressionType.ConvertChecked, Operand: var operand } when node.Type == typeof(double) =>
                Formulated(operand).Map(static value => $"float({value})"),
            MethodCallExpression { Method: var field, Arguments: var arguments } when field.DeclaringType == typeof(TextFields) =>
                toSeq(arguments).Traverse(Formulated).As().Map(values => $"{field.Name}({string.Join(',', values)})"),
            BinaryExpression { NodeType: var kind, Left: var left, Right: var right } when s_operators.ContainsKey(kind) =>
                (Formulated(left), Formulated(right)).Apply((first, second) => $"({first}{s_operators[kind]}{second})").As(),
            _ => Fault.Of(RhinoReason.Unsupported, node.ToString()),
        };

    private static Fin<Option<object>> Value(Expression node)
        => Try.lift(() => Optional(Expression.Lambda<Func<object?>>(Expression.Convert(node, typeof(object))).Compile(preferInterpretation: true)())).Run();

    private static string Quoted(string text) => $"u\"{s_escaped.Replace(text, static found => $"\\{Convert.ToString(found.Value[0], 8).PadLeft(3, '0')}")}\"";

    // --- [READING]

    public static IO<string> Format(RhinoDoc doc, string text, Option<RhinoObject> obj = default, Option<RhinoObject> topParent = default, Option<InstanceObject> immediateParent = default)
        => Calls.Accepted(() => (TextFields.TryFormat(text, doc, obj.ValueUnsafe(), topParent.ValueUnsafe(), immediateParent.ValueUnsafe(), out string result), result)).OnMainThread;

    public static IO<Seq<Option<string>>> Values(
        RhinoDoc doc, string text, Option<RhinoObject> obj = default, Option<RhinoObject> topParent = default, Option<InstanceObject> immediateParent = default)
        => toSeq(Fields.Matches(text).Select(static field => field.Value)).Filter(static field => !string.Equals(field, s_percent, StringComparison.Ordinal)).Strict()
            .MapM(field => Format(doc, field, obj, topParent, immediateParent).Map(static value => Conversions.Present(value is not ("####" or "#####"), value)));
}

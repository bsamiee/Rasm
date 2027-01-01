using System.Buffers;
using System.Collections.Generic;
using System.Diagnostics.CodeAnalysis;
using System.Globalization;
using System.Runtime.CompilerServices;
using System.Text.RegularExpressions;
using Rasm.Traversals;
using Rhino;
using Rhino.Runtime;

namespace Rasm.RhinoCommon;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed partial record HostCall(string Expression) {
    [GeneratedRegex(@"^(?:static\s+)?(?:\w+|\([^()]*\))\s*=>\s*", RegexOptions.CultureInvariant)]
    private static partial Regex Parameters { get; }

    public override string ToString() => string.Join(' ', Parameters.Replace(Expression, "").Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Calls {
    private static readonly SearchValues<char> s_unquotable = SearchValues.Create("\"\r\n\0");

    // --- [RESULTS]

    public static IO<T> Of<T>(Func<T?> call, [CallerArgumentExpression(nameof(call))] string expression = "") where T : class => IO.lift(() => Checked<T>(call(), new HostCall(expression)));

    public static IO<(T Value, TOut Out)> Of<T, TOut>(Func<(T? Value, TOut Out)> call, [CallerArgumentExpression(nameof(call))] string expression = "") where T : class
        => IO.lift(() => {
            (T? value, TOut output) = call();
            return Checked<T>(value, new HostCall(expression)).Map(held => (held, output));
        });

    public static IO<Option<T>> Maybe<T>(Func<T?> call, [CallerArgumentExpression(nameof(call))] string expression = "") where T : class
        => IO.lift(() => Optional(call()).Traverse(held => Checked<T>(held, new HostCall(expression))).As());

    public static IO<Seq<T>> Many<T>(Func<IEnumerable<T?>?> call, int minimum = 1, [CallerArgumentExpression(nameof(call))] string expression = "") where T : class
        => Many(() => (call(), unit), minimum, expression).Map(static made => made.Values);

    public static IO<(Seq<T> Values, TOut Out)> Many<T, TOut>(
        Func<(IEnumerable<T?>? Values, TOut Out)> call, int minimum = 1, [CallerArgumentExpression(nameof(call))] string expression = "") where T : class
        => IO.lift(() => Checked(call, minimum, new HostCall(expression)));

    public static IO<TOut> Accepted<TOut>(Func<(bool Accepted, TOut Out)> call, [CallerArgumentExpression(nameof(call))] string expression = "")
        => IO.lift(() => {
            (bool accepted, TOut output) = call();
            return Fault.Unless(accepted, RhinoReason.Declined, new HostCall(expression)).Map(_ => output);
        });

    public static IO<Unit> Accepted(Func<bool> call, [CallerArgumentExpression(nameof(call))] string expression = "")
        => IO.lift(() => Fault.Unless(call(), RhinoReason.Declined, new HostCall(expression)));

    public static IO<T> Copied<T>(T source, Action<T>? prepare = null) where T : GeometryBase {
        return OnGeometry([source], Scopes.Transfer(IO.lift(() => Conversions.Required(source is SubD subd ? Locked(subd) : source.Duplicate(), subject: source.ObjectType)), copy =>
            from typed in IO.lift(Conversions.Cast<T>(copy, source.ObjectType))
            from prepared in IO.lift(() => prepare?.Invoke(typed))
            select typed));

        static GeometryBase? Locked(SubD subd) {
            lock (subd) return subd.Duplicate();
        }
    }

    public static IO<T> OnGeometry<T>(Seq<GeometryBase> sources, IO<T> work)
        => IO.lift(() => sources.Exists(static geometry => Owner(geometry).IsDocumentControlled)).Bind(held => held ? work.OnMainThread : work);

    [return: NotNullIfNotNull(nameof(geometry))]
    internal static GeometryBase? Owner(GeometryBase? geometry)
        => geometry switch {
            BrepTrim { Brep: { } brep } => brep,
            BrepEdge { Brep: { } brep } => brep,
            BrepFace { Brep: { } brep } => brep,
            _ => geometry,
        };

    internal static Fin<T> Checked<T>(object? value, object subject, Option<int> index = default) where T : class
        => Validated<T>(value, subject, index).MapFail(error => Disposed(Seq(value)).Return(error));

    private static Fin<(Seq<T> Values, TOut Out)> Checked<T, TOut>(Func<(IEnumerable<T?>? Values, TOut Out)> call, int minimum, HostCall subject) where T : class
        => from valid in Fault.Unless(minimum >= 0, RhinoReason.OutOfRange, minimum)
           let made = call()
           from source in Conversions.Required(made.Values, subject: subject)
           let rows = toSeq(source).Strict()
           from values in Fault.Unless(rows.Count >= minimum, RhinoReason.Missing, (subject, minimum, rows.Count))
               .Bind(_ => Each(rows, (row, index) => Validated<T>(row, subject, index)))
               .MapFail(error => Disposed(rows).Return(error))
           select (values, made.Out);

    public static Fin<T> Validated<T>(object? value, object subject, Option<int> index = default) where T : class
        => value switch {
            null => Fault.Of(RhinoReason.Missing, subject, index),
            CommonObject geometry when !geometry.IsValidWithLog(out string log) => Fault.Of(RhinoReason.Invalid, subject, index, Error.New(log)),
            T held => held,
            var other => Fault.Of(RhinoReason.Mismatched, (subject, other.GetType(), typeof(T)), index),
        };

    public static Unit Disposed<T>(Seq<T> values)
        => Each(
            toSeq(values.OfType<IDisposable>().Distinct<IDisposable>(ReferenceEqualityComparer.Instance))
                .Filter(static value => value is not CommonObject { Disposed: true } and not CommonObject { IsDocumentControlled: true }),
            static (value, _) => Try.lift(value.Dispose).Run()).Map(static _ => unit).ThrowIfFail();

    // --- [SCOPES]

    public static IO<T> Scoped<T>(
        Func<T> call, [CallerArgumentExpression(nameof(call))] string member = "", [CallerFilePath] string file = "", [CallerMemberName] string caller = "", [CallerLineNumber] int line = 0)
        => use(() => new RiskyAction(member, file, caller, line)).Bind(_ => IO.lift(call)).Bracket();

    public static IO<Unit> Scoped(
        Action call, [CallerArgumentExpression(nameof(call))] string member = "", [CallerFilePath] string file = "", [CallerMemberName] string caller = "", [CallerLineNumber] int line = 0)
        => Scoped(fun(call), member, file, caller, line);

    // --- [CALLBACKS]

    public static IO<T> Answered<T>(Func<Action<Fin<T>>, IO<Unit>> host, [CallerArgumentExpression(nameof(host))] string expression = "")
        => atomIO(Option<Fin<T>>.None).Bind(answer =>
            host(value => answer.Swap(_ => Some(value)))
            >> IO.lift(() => Conversions.Required(answer.Value, expression: expression).Bind(static result => result)));

    public static IO<T> Answered<TArgs, T>(Action<Action<TArgs>> host, Func<TArgs, IO<T>> body, [CallerArgumentExpression(nameof(host))] string expression = "")
        => Answered<T>(answer => IO.lift(() => host(args => answer(Session.Joined(body(args))))), expression);

    // --- [SCRIPTS]

    public static Fin<string> Quoted(FormattableString macro)
        => toSeq(macro.GetArguments()).Map(static value => string.Create(CultureInfo.InvariantCulture, $"{value}"))
            .Traverse(static value => Fault.Unless(value.Length > 0 && !value.AsSpan().ContainsAny(s_unquotable), RhinoReason.Unqualified, value).Map(_ => $"\"{value}\"")).As()
            .Map(values => string.Format(CultureInfo.InvariantCulture, macro.Format, [.. values]));

    public static IO<Unit> Script(RhinoDoc doc, string script, bool echo = false, Option<string> display = default)
        => (from serial in IO.lift(() => doc.RuntimeSerialNumber)
            from open in IO.lift(() => Conversions.Required(RhinoDoc.FromRuntimeSerialNumber(serial), subject: serial))
            from scriptable in IO.lift(() => (
                    Fault.Unless(open.InCommand(bIgnoreScriptRunnerCommands: true) is 0, RhinoReason.Unavailable, serial),
                    Fault.Unless(!open.IsHeadless, RhinoReason.Unsupported, serial))
                .Apply(static (_, _) => unit).As())
            from ran in Accepted(() => RhinoApp.RunScript(serial, script, Conversions.Unset(display), echo))
            select ran).OnMainThread;

    // --- [TRAVERSALS]

    public static Fin<Seq<T>> Each<TItem, T>(Seq<TItem> items, Func<TItem, int, Fin<T>> element) => items.Map(element).Traverse(identity).As();

    public static IO<Seq<T>> Each<T>(Seq<IO<T>> effects)
        => effects.MapM(static effect => effect.Try().runFin.As())
            .Bind(static outcomes => IO.lift(outcomes.Traverse(identity).As()));
}

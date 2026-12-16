using System.Buffers;
using System.Collections.Generic;
using System.Globalization;
using System.Runtime.CompilerServices;
using Microsoft.VisualStudio.Threading;
using Rasm.Traversals;
using Rhino;
using Rhino.Commands;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Documents.Host;

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class Owned<T> {
    internal Owned(T value, EnvIO scope, Resources owner) => (Value, Scope, _owner) = (value, scope, owner);

    private readonly Resources _owner;

    public T Value { get; }

    public EnvIO Scope { get; }

    public IO<Unit> Release => IO.liftVAsync(environment => _owner.Release(this).RunAsync(environment)).Uninterrupted;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Products {

    // --- [PRODUCTS]

    public static IO<T> Of<T>(Func<T?> call, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0) where T : class
        => IO.lift(() => Checked<T>(call(), (member, line)));

    public static IO<(T Value, TOut Out)> Of<T, TOut>(Func<(T? Value, TOut Out)> call, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0) where T : class
        => IO.lift(call).Bind(made => IO.lift(Checked<T>(made.Value, (member, line)).Map(held => (held, made.Out))));

    public static IO<Option<T>> Maybe<T>(Func<T?> call, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0) where T : class
        => IO.lift(() => Optional(call()).Traverse(held => Checked<T>(held, (member, line))).As());

    public static IO<Seq<T>> Many<T>(Func<IEnumerable<T?>?> call, int minimum = 1, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0) where T : class
        => Many<T, Unit>(() => (call(), unit), minimum, member, line).Map(static made => made.Values);

    public static IO<(Seq<T> Values, TOut Out)> Many<T, TOut>(
        Func<(IEnumerable<T?>? Values, TOut Out)> call, int minimum = 1, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0) where T : class
        => from valid in IO.lift(Fault.Unless(minimum >= 0, RhinoReason.OutOfRange, minimum))
           from made in IO.lift(call)
           from source in IO.lift(Conversions.Required(made.Values, subject: (member, line)))
           let rows = toSeq(source).Strict()
           from values in IO.lift(Fault.Unless(rows.Count >= minimum, RhinoReason.Missing, (member, line, minimum, rows.Count))
               .Bind(_ => Each(rows, (row, index) => Validated<T>(row, (member, line), index)))
               .MapFail(error => Disposed(rows).Return(error)))
           select (values, made.Out);

    public static IO<TOut> Accepted<TOut>(Func<(bool Accepted, TOut Out)> call, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0)
        => IO.lift(call).Bind(made => IO.lift(Fault.Unless(made.Accepted, RhinoReason.Declined, (member, line)).Map(_ => made.Out)));

    public static IO<Unit> Accepted(Func<bool> call, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0)
        => IO.lift(() => Fault.Unless(call(), RhinoReason.Declined, (member, line)));

    public static IO<T> Copied<T>(T source, Action<T>? prepare = null) where T : GeometryBase
        => OnGeometry([source], Transfer(IO.lift(() => Conversions.Required(source.Duplicate(), subject: source.ObjectType)), copy =>
            from typed in IO.lift(Conversions.Cast<T>(copy, source.ObjectType))
            from prepared in IO.lift(() => prepare?.Invoke(typed))
            select typed));

    public static IO<T> OnGeometry<T>(Seq<GeometryBase> sources, IO<T> work)
        => IO.lift(() => sources.Exists(static geometry => geometry.IsDocumentControlled)).Bind(held => held ? work.OnMainThread : work);

    internal static Fin<T> Checked<T>(object? product, object subject, Option<int> index = default) where T : class
        => Validated<T>(product, subject, index).MapFail(error => Disposed(Seq(product)).Return(error));

    private static Fin<T> Validated<T>(object? product, object subject, Option<int> index) where T : class
        => product switch {
            null => Fault.Of(RhinoReason.Missing, subject, index),
            CommonObject geometry when !geometry.IsValidWithLog(out string log) => Fault.Of(RhinoReason.Invalid, subject, index, Error.New(log)),
            T held => held,
            var other => Fault.Of(RhinoReason.Mismatched, (subject, other.GetType(), typeof(T)), index),
        };

    internal static Unit Disposed<T>(Seq<T> products)
        => toSeq(products.OfType<IDisposable>().Distinct<IDisposable>(ReferenceEqualityComparer.Instance))
            .Filter(static product => product is not CommonObject { IsDocumentControlled: true })
            .Iter(static product => product.Dispose());

    // --- [SCOPES]

    public static IO<T> Scoped<T>(
        Func<T> call, [CallerArgumentExpression(nameof(call))] string member = "", [CallerFilePath] string file = "", [CallerMemberName] string caller = "", [CallerLineNumber] int line = 0)
        => use(() => new RiskyAction(member, file, caller, line)).Bind(_ => IO.lift(call)).Bracket();

    public static IO<Unit> Scoped(
        Action call, [CallerArgumentExpression(nameof(call))] string member = "", [CallerFilePath] string file = "", [CallerMemberName] string caller = "", [CallerLineNumber] int line = 0)
        => Scoped(fun(call), member, file, caller, line);

    // --- [CALLBACKS]

    public static IO<T> Captured<T>(Func<Action<Fin<T>>, IO<Unit>> host, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0)
        => from answer in atomIO(Option<Fin<T>>.None)
           from hosted in host(value => answer.Swap(_ => Some(value)))
           from value in IO.lift(Conversions.Required(answer.Value, member: member, line: line).Bind(static result => result))
           select value;

    public static IO<T> Captured<TArgs, T>(Action<Action<TArgs>> host, Func<TArgs, IO<T>> body, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0)
        => Captured<T>(answer => IO.lift(() => host(args => answer(Session.Joined(body(args))))), member, line);

    // --- [SCRIPTS]

    private static readonly SearchValues<char> s_unquotable = SearchValues.Create("\"\r\n\0");

    public static Fin<string> Quoted(FormattableString macro)
        => toSeq(macro.GetArguments()).Map(static value => string.Create(CultureInfo.InvariantCulture, $"{value}"))
            .Traverse(static value => Fault.Unless(value.Length > 0 && !value.AsSpan().ContainsAny(s_unquotable), RhinoReason.Unqualified, value).Map(_ => $"\"{value}\"")).As()
            .Map(values => string.Format(CultureInfo.InvariantCulture, macro.Format, [.. values]));

    public static Fin<RhinoDoc> Scripted(RhinoDoc doc) {
        uint serial = doc.RuntimeSerialNumber;
        bool running = Command.InCommand();
        return Conversions.Required(RhinoDoc.FromRuntimeSerialNumber(serial), subject: serial)
            .Bind(open => (
                    Fault.Unless(!running || Command.InScriptRunnerCommand(), RhinoReason.Unavailable, running),
                    Fault.Unless(!open.IsHeadless, RhinoReason.Unsupported, open.IsHeadless))
                .Apply((_, _) => open)
                .As());
    }

    public static IO<Unit> Script(RhinoDoc doc, string script, bool echo = false, Option<string> display = default)
        => IO.lift(() => Scripted(doc))
            .Bind(open => Accepted(() => RhinoApp.RunScript(open.RuntimeSerialNumber, script, Conversions.Unset(display), echo)))
            .OnMainThread;

    // --- [TRAVERSALS]

    public static Fin<Seq<T>> Each<TItem, T>(Seq<TItem> items, Func<TItem, int, Fin<T>> element)
        => items.Map(element).Traverse(identity).As();

    public static IO<Seq<T>> Each<T>(Seq<IO<T>> effects)
        => effects.MapM(static effect => effect.Try().runFin.As())
            .Bind(static outcomes => IO.lift(outcomes.Traverse(identity).As()));

    // --- [RELEASES]

    public static IO<Unit> Released(Action release) => Released(IO.lift(release));

    public static IO<Unit> Released(IO<Unit> release) => Acquired(IO.lift(static () => new object()), _ => release).Map(unit);

    public static IO<Unit> Changed<T>(Func<T> read, Action<T> write, T value) => IO.lift(read).Bind(prior => Released(() => write(prior)) >> IO.lift(() => write(value)));

    public static IO<T> Retained<T>(T live, IO<T> acquire) where T : class
        => IO.env.Bind(environment => acquire.Scoped(Some(environment)).Bind(value =>
            !ReferenceEquals(value, live) && value is IDisposable owned and not CommonObject { IsDocumentControlled: true }
                ? Acquired(IO.pure(value), _ => IO.lift(owned.Dispose))
                : IO.pure(value)).Uninterrupted);

    // --- [CELLS]

    extension<T>(Ref<T> cell) {
        public IO<T> Exchange(Func<T, T> next) => atomicIO(() => (Held: cell.Value, Next: cell.Swap(next)).Held);
    }

    // --- [OWNERSHIP]

    public static IO<T> Acquired<T>(IO<T> acquire) where T : IDisposable => Acquired(acquire, static held => IO.lift(held.Dispose));

    public static IO<T> Acquired<T>(IO<T> acquire, Func<T, IO<Unit>> release)
        => IO.env.Bind(environment => {
            Func<T, IO<Unit>>? remaining = release;
            IO<Unit> Close(T value) => IO.lift(() => Interlocked.Exchange(ref remaining, value: null))
                .Bind(close => close is null ? unitIO : close(value).Blocking);

            IO<T> opening = acquire.Scoped(Some(environment));
            return (typeof(T).IsValueType
                ? opening.Bind(value => use(static () => new object(), _ => Close(value)).Map(_ => value))
                : use(opening, Close)).Uninterrupted;
        });

    public static IO<Option<T>> Acquired<T>(IO<Option<T>> acquire) where T : IDisposable => Acquired(acquire.Map(static found => found.ToSeq())).Map(static held => held.Head);

    public static IO<Seq<T>> Acquired<T>(IO<Seq<T>> acquire) where T : IDisposable
        => IO.env.Bind(environment =>
            (from rows in acquire.Scoped(Some(environment))
             from registered in Released(Each(toSeq(rows.DistinctBy(static row => row, ReferenceEqualityComparer.Instance))
                 .Map(static row => IO.lift(row.Dispose))).Map(unit))
             select rows).Uninterrupted);

    public static IO<Owned<T>> Owned<T>(IO<T> body)
        => IO.env.Bind(parent => Acquired(
            (from scope in IO.env
             from value in body
             select new Owned<T>(value, scope, parent.Resources)).BracketFail(),
            static held => IO.lift(held.Scope.Dispose)));

    public static IO<ForkIO<T>> Forked<T>(IO<T> body)
        => IO.env.Bind(parent => Owned(Acquired(Transfer(
                () => EnvIO.New(token: parent.Token),
                scope => body.Scoped(Some(scope)).Fork().Map(worker => (Scope: scope, Worker: worker))), static run =>
                    Each(Seq(
                            IO.liftAsync(() => run.Scope.Source.CancelAsync().ToUnit()),
                            run.Worker.Await.Map(unit) | @catch(static error => error.Is(Errors.Cancelled), static _ => IO.pure(unit))))
                        .Map(unit).Ensuring(IO.lift(run.Scope.Dispose)).Uninterrupted))
            .Map(static held => new ForkIO<T>(held.Release, held.Value.Worker.Await.Uninterrupted)).Uninterrupted);

    public static IO<T> Serialized<T>(Func<Func<IO<Unit>, IO<Unit>>, IO<(T Value, IO<Unit> Close)>> open)
        => Acquired(Transfer(static () => new AsyncSemaphore(1), gate =>
                Transfer(static () => new CancellationTokenSource(), closing =>
                    Transfer(static () => EnvIO.New(token: CancellationToken.None), scope =>
                        from token in IO.lift(() => closing.Token)
                        from opened in open(body => Acquired(IO.liftAsync(() => gate.EnterAsync(token))).Bind(_ => body.Scoped(scope.Resources)).Bracket()).Scoped(Some(scope))
                        select (opened.Value, opened.Close, Scope: scope, Gate: gate, Closing: closing)))),
                static held => Each(Seq(
                        IO.liftAsync(() => held.Closing.CancelAsync().ToUnit()),
                        (from entered in Acquired(IO.liftAsync(() => held.Gate.EnterAsync(CancellationToken.None)))
                         from closed in held.Close.Scoped(Some(held.Scope))
                         select unit).Bracket()))
                    .Map(unit)
                    .Ensuring(IO.lift(held.Scope.Dispose))
                    .Ensuring(IO.lift(held.Gate.Dispose))
                    .Ensuring(IO.lift(held.Closing.Dispose))
                    .Uninterrupted)
            .Map(static held => held.Value).Uninterrupted;

    public static IO<TOut> Transfer<T, TOut>(Func<T?> make, Func<T, IO<TOut>> to, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0) where T : class, IDisposable
        => Transfer(IO.lift(() => Conversions.Required(make(), member: member, line: line)), to);

    public static IO<TOut> Transfer<T, TOut>(IO<T> make, Func<T, IO<TOut>> to) where T : class, IDisposable
        => make.Bind(product => to(product).BracketFail() | @catch(error => IO.lift(() => Disposed(Seq(product))) >> IO.fail<TOut>(error)));

    public static IO<Seq<T>> Transfer<T>(Seq<IO<T>> products) where T : IDisposable => Transferred(products, static product => Seq(product));

    public static IO<Seq<Option<T>>> Transfer<T>(Seq<IO<Option<T>>> products) where T : IDisposable => Transferred(products, static found => found.ToSeq());

    public static IO<Seq<Seq<T>>> Transfer<T>(Seq<IO<Seq<T>>> products) where T : IDisposable => Transferred(products, static rows => rows);

    private static IO<Seq<TProduct>> Transferred<TProduct, T>(Seq<IO<TProduct>> products, Func<TProduct, Seq<T>> owned) where T : IDisposable
        => products.MapM(static product => product.Try().runFin.As())
            .Bind(outcomes => IO.lift(outcomes.Traverse(identity).As().MapFail(error => Disposed(outcomes.Choose(static outcome => outcome.ToOption()).Bind(owned)).Return(error))));

    public static IO<T> Replace<T>(Ref<Option<Owned<T>>> slot, IO<T> body) => Replaced(body, owned => slot.Exchange(_ => Some(owned)));

    public static IO<T> Replace<TKey, T>(Ref<HashMap<TKey, Owned<T>>> slots, TKey key, IO<T> body)
        => Replaced(body, owned => slots.Exchange(held => held.AddOrUpdate(key, owned)).Map(held => held.Find(key)));

    public static IO<Unit> Clear<T>(Ref<Option<Owned<T>>> slot) => slot.Exchange(static _ => None).Bind(Release).Uninterrupted;

    public static IO<Unit> Clear<TKey, T>(Ref<HashMap<TKey, Owned<T>>> slots, TKey key)
        => slots.Exchange(held => held.Remove(key)).Map(held => held.Find(key)).Bind(Release).Uninterrupted;

    private static IO<T> Replaced<T>(IO<T> body, Func<Owned<T>, IO<Option<Owned<T>>>> exchange)
        => IO.env.Bind(environment =>
            (from fresh in Owned(body).Scoped(Some(environment))
             from prior in exchange(fresh)
             from released in Release(prior)
             select fresh.Value).Uninterrupted);

    private static IO<Unit> Release<T>(Option<Owned<T>> prior) => prior.Traverse(static owned => owned.Release).As().Map(unit);
}

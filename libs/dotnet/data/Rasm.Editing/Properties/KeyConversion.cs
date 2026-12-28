using System.Reflection;
using PolyType.Abstractions;

namespace Rasm.Editing.Properties;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class KeyConversion<T, TKey> where T : notnull where TKey : notnull {
    private static readonly Option<Func<TKey, IFormatProvider?, Fin<T>>> s_factory =
        StateShape.Implemented(typeof(T), typeof(IObjectFactory<,,>)).Find(static held => held[0] == typeof(T) && held[1] == typeof(TKey))
                .Bind(static held => Closed(nameof(Validated), held))
            || (typeof(TKey) == typeof(string) ? StateShape.Implemented(typeof(T), typeof(IParsable<>)).Find(static held => held[0] == typeof(T)) : None)
                .Bind(static held => Closed(nameof(Parsed), held));

    private static readonly Lazy<Option<(Func<T, TKey> ToKey, Func<TKey, IFormatProvider?, Fin<T>> FromKey)>> s_form = new(static () => {
        StateShape shape = StateShape.Of<T>();
        return (typeof(T).IsAssignableTo(typeof(IConvertible<TKey>))
                ? (s_factory || shape.DeclaredFactory<T, TKey>().Map<Func<TKey, IFormatProvider?, Fin<T>>>(static make => (key, _) => make(key)))
                    .Map<(Func<T, TKey>, Func<TKey, IFormatProvider?, Fin<T>>)>(static make => (static value => ((IConvertible<TKey>)value).ToValue(), make))
                : None)
            || (shape.Source is ISurrogateTypeShape<T, TKey> { Marshaler: var marshaler }
                ? Some<(Func<T, TKey>, Func<TKey, IFormatProvider?, Fin<T>>)>((
                    value => marshaler.Marshal(value) is { } key ? key : Fault.Of(EditingReason.Missing, typeof(TKey)).Throw<TKey>(),
                    (key, _) => Unmarshal(marshaler, key)))
                : None);
    });

    internal static Option<(Func<T, TKey> ToKey, Func<TKey, Fin<T>> FromKey)> For(IFormatProvider? provider)
        => s_form.Value.Map(held => (held.ToKey, new Func<TKey, Fin<T>>(key => held.FromKey(key, provider))));

    internal static Option<Func<TKey, Fin<T>>> Factory(StateShape shape, IFormatProvider? provider)
        => shape.Type == typeof(T)
            ? shape.DeclaredFactory<T, TKey>()
                || s_factory.Map<Func<TKey, Fin<T>>>(make => key => make(key, provider))
                || (shape.Source is ISurrogateTypeShape<T, TKey> { Marshaler: var marshaler }
                    ? Some<Func<TKey, Fin<T>>>(key => Unmarshal(marshaler, key)) : None)
            : None;

    private static Option<Func<TKey, IFormatProvider?, Fin<T>>> Closed(string method, Type[] arguments)
        => Optional(typeof(KeyConversion<T, TKey>).GetMethod(method, BindingFlags.NonPublic | BindingFlags.Static))
            .Map(held => held.MakeGenericMethod(arguments).CreateDelegate<Func<TKey, IFormatProvider?, Fin<T>>>());

    private static Fin<TItem> Validated<TItem, TValue, TError>(TValue key, IFormatProvider? provider)
        where TItem : notnull, IObjectFactory<TItem, TValue, TError> where TValue : notnull where TError : class, IValidationError<TError>
        => TItem.Validate(key, provider, out TItem? item) switch {
            null when item is not null => item,
            Error error => Fault.Of(EditingReason.Unreadable, key, inner: error),
            var error => Fault.Of(EditingReason.Unreadable, (key, error)),
        };

    private static Fin<TItem> Parsed<TItem>(string key, IFormatProvider? provider) where TItem : notnull, IParsable<TItem>
        => TItem.TryParse(key, provider, out TItem? item) && item is not null ? item : Fault.Of(EditingReason.Unreadable, key);

    private static Fin<T> Unmarshal(IMarshaler<T, TKey> marshaler, TKey key)
        => Try.lift(() => marshaler.Unmarshal(key)).Run()
            .MapFail(error => Fault.Of(EditingReason.Unreadable, key, inner: error))
            .Bind(made => Optional(made).ToFin(Fault.Of(EditingReason.Unreadable, key)));
}

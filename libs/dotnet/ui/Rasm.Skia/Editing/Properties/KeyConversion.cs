namespace Rasm.Skia.Editing.Properties;

// --- [MODELS] --------------------------------------------------------------------------

internal static class Keying<T, TKey> where T : notnull where TKey : notnull {
    private static readonly Option<(Func<T, TKey> ToKey, IKeyFactory<T, TKey> Factory)> s_form = BuildForm();

    internal static Option<(Func<T, TKey> ToKey, Func<TKey, Fin<T>> FromKey)> For(IFormatProvider? provider)
        => s_form.Map(held => (held.ToKey, new Func<TKey, Fin<T>>(key => held.Factory.FromKey(key, provider))));

    private static Option<(Func<T, TKey> ToKey, IKeyFactory<T, TKey> Factory)> BuildForm()
        => typeof(T).IsAssignableTo(typeof(IConvertible<TKey>))
            ? toSeq(typeof(T).GetInterfaces())
                .Find(static iface => iface.IsGenericType
                    && iface.GetGenericTypeDefinition() == typeof(IObjectFactory<,,>)
                    && iface.GenericTypeArguments[0] == typeof(T)
                    && iface.GenericTypeArguments[1] == typeof(TKey))
                .Map(static iface => iface.GenericTypeArguments[2])
                .Match(
                    Some: static errorType => Optional(Activator.CreateInstance(typeof(ObjectFactoryBridge<,,>).MakeGenericType(typeof(T), typeof(TKey), errorType)) as IKeyFactory<T, TKey>),
                    None: static () => typeof(TKey) == typeof(string) && typeof(T).GetInterfaces().Any(static iface => iface.IsGenericType
                        && iface.GetGenericTypeDefinition() == typeof(IParsable<>) && iface.GenericTypeArguments[0] == typeof(T))
                        ? Optional(Activator.CreateInstance(typeof(ParsableBridge<>).MakeGenericType(typeof(T))) as IKeyFactory<T, TKey>)
                        : StateShape.Of<T>().Factory<T, TKey>().Map(static IKeyFactory<T, TKey> (make) => new ShapeFactoryBridge<T, TKey>(make)))
                .Map(static (Func<T, TKey> ToKey, IKeyFactory<T, TKey> Factory) (factory) => (static value => ((IConvertible<TKey>)value).ToValue(), factory))
            : None;
}

internal interface IKeyFactory<T, TKey> where T : notnull where TKey : notnull {
    public Fin<T> FromKey(TKey key, IFormatProvider? provider);
}

file sealed class ObjectFactoryBridge<TItem, TValue, TValidationError> : IKeyFactory<TItem, TValue>
    where TItem : notnull, IObjectFactory<TItem, TValue, TValidationError>
    where TValue : notnull
    where TValidationError : class, IValidationError<TValidationError> {
    public Fin<TItem> FromKey(TValue key, IFormatProvider? provider)
        => TItem.Validate(key, provider, out TItem? item) switch {
            null when item is not null => item,
            Error error => Fault.Of(SkiaReason.Unreadable, key, inner: error),
            var error => Fault.Of(SkiaReason.Unreadable, (key, error)),
        };
}

file sealed class ParsableBridge<TItem> : IKeyFactory<TItem, string>
    where TItem : notnull, IParsable<TItem> {
    public Fin<TItem> FromKey(string key, IFormatProvider? provider)
        => TItem.TryParse(key, provider, out TItem? item) && item is not null
            ? item
            : Fault.Of(SkiaReason.Unreadable, key);
}

file sealed class ShapeFactoryBridge<TItem, TValue>(Func<TValue, Fin<TItem>> make) : IKeyFactory<TItem, TValue>
    where TItem : notnull where TValue : notnull {
    public Fin<TItem> FromKey(TValue key, IFormatProvider? provider) => make(key);
}

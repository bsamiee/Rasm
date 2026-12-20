using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Globalization;
using PolyType.Abstractions;

namespace Rasm.Skia.Editing.Properties;

// --- [MODELS] --------------------------------------------------------------------------

public abstract record StateMember {
    private readonly ITypeShape _shape;

    private protected StateMember(Key key, string name, ITypeShape shape) => (Key, Name, _shape) = (key, name, shape);

    public Key Key { get; }
    public string Name { get; }
    public StateShape Shape => StateShape.Of(_shape);
    public Option<string> Help { get; init; }
    public bool Identifies { get; init; }
    public Option<(double Low, double High)> Range { get; internal init; }

    public abstract bool Settable { get; }

    public abstract Type Owner { get; }

    public abstract Option<object> Fallback { get; }

    public abstract Option<object> Held(object owner);

    internal abstract Fin<TState> Written<TState>(TState owner, object value) where TState : notnull;
}

public abstract record StateMember<TOwner> : StateMember where TOwner : notnull {
    private protected StateMember(Key key, string name, ITypeShape shape) : base(key, name, shape) { }

    public sealed override Type Owner => typeof(TOwner);

    public abstract TResult Read<TResult>(IMemberReader<TOwner, TResult> reader);
}

public sealed record StateMember<TOwner, T> : StateMember<TOwner> where TOwner : notnull where T : notnull {
    internal StateMember(Key key, string name, ITypeShape<T> shape) : base(key, name, shape) { }

    public Func<TOwner, Option<T>> Get { get; init; } = static _ => None;
    public Option<Func<TOwner, T, Fin<TOwner>>> Set { get; init; }
    public Option<T> Default { get; init; }

    public override bool Settable => Set.IsSome;

    public override Option<object> Fallback => Default.Map(static object (held) => held);

    public override Option<object> Held(object owner) => owner is TOwner typed ? Get(typed).Map(static object (held) => held) : None;

    public override TResult Read<TResult>(IMemberReader<TOwner, TResult> reader) => reader.Read(this);

    internal override Fin<TState> Written<TState>(TState owner, object value)
        => owner is TOwner target && value is T held
            ? Set.ToFin(Fault.Of(SkiaReason.Derived, Key)).Bind(set => set(target, held))
                .Bind<TState>(made => made is TState next ? next : Fault.Of(SkiaReason.Unfit, Name))
            : Fault.Of(SkiaReason.Unfit, Name);
}

// --- [CONSTRUCTION] --------------------------------------------------------------------

internal abstract record Argument(Key Key, string Name, IGenericCustomAttributeProvider Attributes, ITypeShape Parameter) {
    internal abstract Option<TValue> Fallback<TValue>();

    internal abstract StateMember Synthetic<TOwner>();
}

internal abstract record Argument<TArgumentState>(Key Key, string Name, IGenericCustomAttributeProvider Attributes, ITypeShape Parameter)
    : Argument(Key, Name, Attributes, Parameter) {
    internal abstract Fin<TArgumentState> Given<TOwner>(TArgumentState args, StateMember member, Option<object> value);

    internal abstract Fin<TArgumentState> Copied<TOwner>(TArgumentState args, TOwner owner, HashMap<Key, Seen<TOwner>> readers);

    internal abstract Fin<TArgumentState> Put<TValue>(TArgumentState args, TValue value);

    internal abstract Fin<TArgumentState> Defaulted(TArgumentState args);
}

internal sealed record Argument<TArgumentState, TParameterType>(
    Key Key, string Name, IGenericCustomAttributeProvider Attributes, IParameterShape<TArgumentState, TParameterType> Shape, Option<TParameterType> Default)
    : Argument<TArgumentState>(Key, Name, Attributes, Shape.ParameterType) {
    internal override Fin<TArgumentState> Given<TOwner>(TArgumentState args, StateMember member, Option<object> value)
        => value.Match(
            Some: held => Lifted(held).Map(typed => Assigned(args, typed)).ToFin(Fault.Of(SkiaReason.Unfit, Key)),
            None: () => Filled(args, MemberMetadata.Defaulted<TOwner, TParameterType>(member) || Default || Emptied()));

    internal override Fin<TArgumentState> Copied<TOwner>(TArgumentState args, TOwner owner, HashMap<Key, Seen<TOwner>> readers)
        => readers.Find(Key).Bind(static held => held is Seen<TOwner, TParameterType> typed ? Some(typed) : None)
            .Map(typed => Assigned(args, typed.Get(owner)))
            .ToFin(Fault.Of(SkiaReason.Missing, Key));

    internal override Fin<TArgumentState> Put<TValue>(TArgumentState args, TValue value) => value is TParameterType typed ? Assigned(args, typed) : Fault.Of(SkiaReason.Unfit, Key);

    internal override Fin<TArgumentState> Defaulted(TArgumentState args) => Filled(args, Default || Emptied());

    internal override Option<TValue> Fallback<TValue>() => Default.Bind(static held => held is TValue typed ? Some(typed) : None);

    internal override StateMember Synthetic<TOwner>() => MemberMetadata.Synthetic<TOwner, TParameterType>(Key, Name, Attributes, Shape.ParameterType, Default);

    private Option<TParameterType> Lifted(object value)
        => value is TParameterType typed
            ? Some(typed)
            : StateShape.Of(Shape.ParameterType) is StateShape.Maybe { Optional: var optional }
                ? optional.Bind(open => open is Optioned<TParameterType> held ? held.Lifted(value) : None) : None;

    private Option<TParameterType> Emptied()
        => StateShape.Of(Shape.ParameterType) is StateShape.Maybe { Optional: var optional }
            ? optional.Bind(static open => open is Optioned<TParameterType> held ? Some(held.Empty) : None) : None;

    private Fin<TArgumentState> Filled(TArgumentState args, Option<TParameterType> fallback)
        => fallback.Match(
            Some: held => Fin.Succ(Assigned(args, held)),
            None: () => Shape.IsRequired switch {
                true => Fault.Of(SkiaReason.Missing, Key),
                false => args,
            });

    private TArgumentState Assigned(TArgumentState args, TParameterType value) {
        Shape.GetSetter()(ref args, value);
        return args;
    }
}

internal abstract record Making(Seq<Argument> Arguments) {
    internal Seq<StateMember> Parameters { get; init; }
}

internal abstract record Making<T>(Seq<Argument> Arguments) : Making(Arguments) {
    internal abstract Fin<T> Built(Func<StateMember, Option<object>> given);

    internal HashMap<Key, Seen<T>> Readers { get; init; }

    internal abstract Fin<T> Rebuilt<TValue>(T owner, Key key, TValue value);

    internal abstract Fin<T> Defaulted();

    internal abstract Fin<T> Made<TValue>(TValue value);

    internal Making<T> Joined(Func<Key, Option<StateMember>> member) => this with { Parameters = Arguments.Map(argument => member(argument.Key).IfNone(argument.Synthetic<T>)) };
}

internal sealed record Making<T, TArgumentState>(Seq<Argument<TArgumentState>> Typed, Func<TArgumentState> Start, Func<TArgumentState, Fin<T>> Finish)
    : Making<T>(Typed.Map(static Argument (held) => held)) where TArgumentState : IArgumentState {
    internal override Fin<T> Built(Func<StateMember, Option<object>> given) => Applied(Parameters.Zip(Typed), (args, row) => row.Second.Given<T>(args, row.First, given(row.First)));

    internal override Fin<T> Rebuilt<TValue>(T owner, Key key, TValue value)
        => Applied(Typed, (args, argument) => argument.Key == key ? argument.Put(args, value) : argument.Copied(args, owner, Readers));

    internal override Fin<T> Defaulted() => Applied(Typed, static (args, argument) => argument.Defaulted(args));

    internal override Fin<T> Made<TValue>(TValue value) => Applied(Typed, (args, argument) => argument.Put(args, value));

    private Fin<T> Applied<TItem>(Seq<TItem> items, Func<TArgumentState, TItem, Fin<TArgumentState>> assign) {
        TArgumentState state = Start();
        return Try.lift(() => items.FoldM(state, (args, item) => assign(args, item)).As()).Run().Match(
            Succ: Finish,
            Fail: error => {
                state.Return();
                return error;
            });
    }
}

internal abstract record Seen<TOwner>(Key Key, string Name, IGenericCustomAttributeProvider Attributes) {
    internal abstract StateMember Member(Option<Making<TOwner>> make, Func<Option<TOwner>> seed, Seq<Argument> related);

    internal abstract bool Fits(Argument argument);
}

internal sealed record Seen<TOwner, T>(Key Key, string Name, IGenericCustomAttributeProvider Attributes, IPropertyShape<TOwner, T> Shape) : Seen<TOwner>(Key, Name, Attributes) {
    private readonly Getter<TOwner, T> _get = Shape.GetGetter();

    internal T Get(TOwner owner) => _get(ref owner);

    internal override StateMember Member(Option<Making<TOwner>> make, Func<Option<TOwner>> seed, Seq<Argument> related) => MemberMetadata.Member(this, make, seed, related);

    internal override bool Fits(Argument argument) => argument.Parameter.Type.IsAssignableFrom(typeof(T));

    internal Option<Func<TOwner, T, Fin<TOwner>>> Written(Option<Making<TOwner>> make)
        => make.Filter(held => held.Arguments.Exists(argument => argument.Key == Key))
            .Map(held => new Func<TOwner, T, Fin<TOwner>>((owner, value) => held.Rebuilt(owner, Key, value)))
            || (typeof(TOwner).IsValueType && Shape is { HasSetter: true, IsSetterPublic: true }
                ? Some<Func<TOwner, T, Fin<TOwner>>>((owner, value) => Try.lift(() => Assigned(Shape.GetSetter(), owner, value)).Run())
                : None);

    private static TOwner Assigned(Setter<TOwner, T> assign, TOwner owner, T value) {
        assign(ref owner, value);
        return owner;
    }
}

#nullable disable
file static class MemberMetadata {
    internal static StateMember Member<TOwner, T>(Seen<TOwner, T> seen, Option<Making<TOwner>> make, Func<Option<TOwner>> seed, Seq<Argument> related) {
        Seq<IGenericCustomAttributeProvider> sources = [seen.Attributes, .. related.Map(static argument => argument.Attributes)];
        return new StateMember<TOwner, T>(seen.Key, StateShape.Titled(sources, seen.Name), seen.Shape.PropertyType) {
            Help = StateShape.Stated<DescriptionAttribute>(sources).Map(static held => held.Description),
            Range = StateShape.Stated<RangeAttribute>(sources)
                .Map(static held => (Convert.ToDouble(held.Minimum, CultureInfo.InvariantCulture), Convert.ToDouble(held.Maximum, CultureInfo.InvariantCulture))),
            Get = owner => Optional(seen.Get(owner)),
            Set = seen.Written(make),
            Default = seed().Bind(owner => Optional(seen.Get(owner))) || related.Choose(static argument => argument.Fallback<T>()).Head,
            Identifies = StateShape.Stated<KeyAttribute>(sources).IsSome,
        };
    }

    internal static StateMember Synthetic<TOwner, T>(Key key, string name, IGenericCustomAttributeProvider attributes, ITypeShape<T> typed, Option<T> fallback)
        => new StateMember<TOwner, T>(key, StateShape.Titled([attributes], name), typed) { Default = fallback };

    internal static Option<T> Defaulted<TOwner, T>(StateMember member) => member is StateMember<TOwner, T> typed ? typed.Default : None;
}
#nullable restore

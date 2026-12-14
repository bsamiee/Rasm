using System.Diagnostics;
using System.Drawing;
using System.Runtime.CompilerServices;
using Rhino.DocObjects;
using Rhino.Render;
using Rhino.Render.Fields;

namespace Rasm.RhinoCommon.Render.Content;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class FieldInput {
    public static readonly FieldInput Value = new(linear: None);
    public static readonly FieldInput Texture = new(linear: Some(false));
    public static readonly FieldInput LinearTexture = new(linear: Some(true));

    internal Option<bool> Linear { get; }
}

public sealed record ContentField<TState> where TState : notnull {
    internal ContentField(string key, Func<FieldDictionary, string, TState, Field> add, Func<Field, TState, TState> read, Func<TState, object> value, bool file)
        => (Key, Add, Read, Value, File) = (key, add, read, value, file);

    public string Key { get; }
    public Option<string> Prompt { get; init; }
    public bool Hashed { get; init; } = true;
    public Option<RenderMaterial.StandardChildSlots> Slot { get; init; }

    internal Func<FieldDictionary, string, TState, Field> Add { get; }
    internal Func<Field, TState, TState> Read { get; }
    internal Func<TState, object> Value { get; }
    internal bool File { get; }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ContentField {

    // --- [FIELDS]

    public static Fin<ContentField<TState>> Of<TState, T>(string key, Lens<TState, T> value, FieldInput input) where TState : notnull where T : notnull
        => input.Linear.Match(
                Some: static linear => Adding<Func<FieldDictionary, string, T, string, bool, Field>>(nameof(FieldDictionary.AddTextured))
                    .Map<Func<FieldDictionary, string, T, string, Field>>(make => (fields, name, initial, prompt) => make(fields, name, initial, prompt, linear)),
                None: static () => Adding<Func<FieldDictionary, string, T, string, Field>>(nameof(FieldDictionary.Add)))
            .Map(make => new ContentField<TState>(
                key,
                (fields, prompt, state) => make(fields, key, value.Get(state), prompt),
                (field, state) => value.Set(typeof(T) == typeof(Color) ? (T)(object)((Color4fField)field).SystemColorValue : field.GetValue<T>(), state),
                state => value.Get(state),
                file: false));

    public static ContentField<TState> File<TState>(string key, Lens<TState, string> path) where TState : notnull
        => new(key, (fields, prompt, state) => fields.AddFilename(key, path.Get(state), prompt, sectionId: 0),
            (field, state) => path.Set(field.GetValue<string>(), state), state => path.Get(state), file: true);

    private static Fin<TDelegate> Adding<TDelegate>(string member) where TDelegate : Delegate {
        Fault<RhinoReason> Rejected(Option<Error> inner) => Fault.Of(RhinoReason.Unsupported, (typeof(TDelegate), member), inner: inner);
        return Try.lift(() => Optional(typeof(TDelegate).GetMethod(nameof(Action.Invoke)))
                .Bind(invoke => Optional(typeof(FieldDictionary).GetMethod(member, [.. invoke.GetParameters().Skip(1).Select(static parameter => parameter.ParameterType)])))
                .Map(static method => method.CreateDelegate<TDelegate>())).Run()
            .MapFail(error => Rejected(error))
            .Bind(binding => binding.ToFin(Rejected(None)));
    }

    // --- [VARIANTS]

    private const string VariantName = "Rhino.Render.Variant, RhinoCommon";
    private static readonly Type s_variantType = Type.GetType(VariantName, throwOnError: true) ?? throw new UnreachableException($"{VariantName} resolves or throws");

    internal static IO<Option<T>> Unwrapped<T>(Func<object?> read, string name) where T : notnull
        => (from held in Products.Maybe(read)
            from variant in Products.Acquired(IO.pure(held.Filter(s_variantType.IsInstanceOfType).Bind(static lent => Optional(lent as IDisposable))))
            from value in IO.lift(variant.Match(Some: static lent => Optional(AsObject(lent)), None: () => held).Traverse(found => Conversions.Cast<T>(found, name)).As())
            select value).Bracket();

    [UnsafeAccessor(UnsafeAccessorKind.Constructor)]
    [return: UnsafeAccessorType(VariantName)]
    private static extern object NewVariant(object? value);

    [UnsafeAccessor(UnsafeAccessorKind.Method)]
    private static extern object? AsObject([UnsafeAccessorType(VariantName)] object variant);

    // --- [PARAMETERS]

    public static IO<Option<T>> GetParameter<T>(RenderContent content, string parameter, Option<string> requirement = default) where T : notnull
        => Unwrapped<T>(() => requirement.Match(Some: extra => content.GetExtraRequirementParameter(parameter, extra), None: () => content.GetParameter(parameter)), parameter);

    public static IO<Option<T>> GetParameter<T>(RhinoObject rhinoObject, Guid meshProvider, string parameter) where T : notnull
        => Unwrapped<T>(() => rhinoObject.GetCustomRenderMeshParameter(meshProvider, parameter), parameter);

    public static IO<Unit> SetParameter(
        RenderContent content, string parameter, object value, Option<string> requirement = default,
        RenderContent.ExtraRequirementsSetContexts context = RenderContent.ExtraRequirementsSetContexts.Program)
        => requirement.Match(
            Some: extra => use(Products.Of(() => NewVariant(value) as IDisposable))
                .Bind(variant => Products.Accepted(() => content.SetExtraRequirementParameter(parameter, extra, variant, context)))
                .Bracket(),
            None: () => Products.Accepted(() => content.SetParameter(parameter, value)));
}

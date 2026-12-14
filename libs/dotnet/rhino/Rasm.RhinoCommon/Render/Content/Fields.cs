using System.Diagnostics;
using System.Drawing;
using System.Runtime.CompilerServices;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Render;
using Rhino.Render.Fields;

namespace Rasm.RhinoCommon.Render.Content;

// --- [TYPES] ---------------------------------------------------------------------------

public enum FieldTexture { None = 0, Encoded = 1, Linear = 2 }

// --- [MODELS] --------------------------------------------------------------------------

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

public sealed record FieldValue<T> where T : notnull {
    internal FieldValue(Func<FieldDictionary, string, T, string, Field> add, Func<FieldDictionary, string, T, string, bool, Field> addTextured) => (Add, AddTextured) = (add, addTextured);

    internal Func<FieldDictionary, string, T, string, Field> Add { get; }
    internal Func<FieldDictionary, string, T, string, bool, Field> AddTextured { get; }
    internal Func<Field, T> Read { get; init; } = static field => field.GetValue<T>();
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class FieldValue {
    public static FieldValue<string> Text { get; } = new(static (fields, key, value, prompt) => fields.Add(key, value, prompt), static (fields, key, value, prompt, linear) => fields.AddTextured(key, value, prompt, linear));
    public static FieldValue<bool> Flag { get; } = new(static (fields, key, value, prompt) => fields.Add(key, value, prompt), static (fields, key, value, prompt, linear) => fields.AddTextured(key, value, prompt, linear));
    public static FieldValue<int> Whole { get; } = new(static (fields, key, value, prompt) => fields.Add(key, value, prompt), static (fields, key, value, prompt, linear) => fields.AddTextured(key, value, prompt, linear));
    public static FieldValue<float> Single { get; } = new(static (fields, key, value, prompt) => fields.Add(key, value, prompt), static (fields, key, value, prompt, linear) => fields.AddTextured(key, value, prompt, linear));
    public static FieldValue<double> Number { get; } = new(static (fields, key, value, prompt) => fields.Add(key, value, prompt), static (fields, key, value, prompt, linear) => fields.AddTextured(key, value, prompt, linear));
    public static FieldValue<Color> Color { get; } = new(static (fields, key, value, prompt) => fields.Add(key, value, prompt), static (fields, key, value, prompt, linear) => fields.AddTextured(key, value, prompt, linear)) { Read = static field => ((Color4fField)field).SystemColorValue };
    public static FieldValue<Color4f> LinearColor { get; } = new(static (fields, key, value, prompt) => fields.Add(key, value, prompt), static (fields, key, value, prompt, linear) => fields.AddTextured(key, value, prompt, linear));
    public static FieldValue<Vector2d> PlaneVector { get; } = new(static (fields, key, value, prompt) => fields.Add(key, value, prompt), static (fields, key, value, prompt, linear) => fields.AddTextured(key, value, prompt, linear));
    public static FieldValue<Vector3d> Vector { get; } = new(static (fields, key, value, prompt) => fields.Add(key, value, prompt), static (fields, key, value, prompt, linear) => fields.AddTextured(key, value, prompt, linear));
    public static FieldValue<Point2d> PlanePoint { get; } = new(static (fields, key, value, prompt) => fields.Add(key, value, prompt), static (fields, key, value, prompt, linear) => fields.AddTextured(key, value, prompt, linear));
    public static FieldValue<Point3d> Point { get; } = new(static (fields, key, value, prompt) => fields.Add(key, value, prompt), static (fields, key, value, prompt, linear) => fields.AddTextured(key, value, prompt, linear));
    public static FieldValue<Point4d> WeightedPoint { get; } = new(static (fields, key, value, prompt) => fields.Add(key, value, prompt), static (fields, key, value, prompt, linear) => fields.AddTextured(key, value, prompt, linear));
    public static FieldValue<Guid> Id { get; } = new(static (fields, key, value, prompt) => fields.Add(key, value, prompt), static (fields, key, value, prompt, linear) => fields.AddTextured(key, value, prompt, linear));
    public static FieldValue<Transform> Transform { get; } = new(static (fields, key, value, prompt) => fields.Add(key, value, prompt), static (fields, key, value, prompt, linear) => fields.AddTextured(key, value, prompt, linear));
    public static FieldValue<DateTime> Date { get; } = new(static (fields, key, value, prompt) => fields.Add(key, value, prompt), static (fields, key, value, prompt, linear) => fields.AddTextured(key, value, prompt, linear));
}

public static class ContentField {

    // --- [FIELDS]

    public static ContentField<TState> Of<TState, T>(string key, Lens<TState, T> value, FieldValue<T> kind, FieldTexture texture = FieldTexture.None) where TState : notnull where T : notnull
        => new(
            key,
            texture is FieldTexture.None
                ? (fields, prompt, state) => kind.Add(fields, key, value.Get(state), prompt)
                : (fields, prompt, state) => kind.AddTextured(fields, key, value.Get(state), prompt, texture is FieldTexture.Linear),
            (field, state) => value.Set(kind.Read(field), state),
            state => value.Get(state),
            file: false);

    public static ContentField<TState> File<TState>(string key, Lens<TState, string> path) where TState : notnull
        => new(key, (fields, prompt, state) => fields.AddFilename(key, path.Get(state), prompt, sectionId: 0),
            (field, state) => path.Set(field.GetValue<string>(), state), state => path.Get(state), file: true);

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

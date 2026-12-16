using System.Collections.Generic;
using System.Drawing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Render;
using Rhino.Render.Fields;
using Rhino.Render.PostEffects;

namespace Rasm.RhinoCommon.Render.Content;

// --- [TYPES] ---------------------------------------------------------------------------

public enum FieldTexture { None, Encoded, Linear }

// --- [MODELS] --------------------------------------------------------------------------

public sealed record FieldLimits(object Least, object Most);

public sealed record ContentField<TState> where TState : notnull {
    internal ContentField(
        string key, Func<ContentField<TState>, RenderContent, string, TState, Fin<Field>> bind, Func<Field, TState, Fin<TState>> read, Func<TState, object> value, bool file)
        => (Key, Bind, Read, Value, File) = (key, bind, read, value, file);

    public string Key { get; }
    public Option<string> Prompt { get; init; }
    public bool Hashed { get; init; } = true;
    public Option<RenderMaterial.StandardChildSlots> Slot { get; init; }
    public int Section { get; init; }
    public Option<FieldLimits> Limits { get; init; }

    internal Func<ContentField<TState>, RenderContent, string, TState, Fin<Field>> Bind { get; }
    internal Func<Field, TState, Fin<TState>> Read { get; }
    internal Func<TState, object> Value { get; }
    internal bool File { get; }
}

public closed record ParameterOwner {
    public sealed record Content(RenderContent Value, Option<string> Requirement = default) : ParameterOwner;

    public sealed record Meshes(RhinoObject Value, Guid Provider) : ParameterOwner;

    public sealed record Effect(PostEffectData Value) : ParameterOwner;

    // --- [PARAMETERS]

    public IO<Option<T>> Read<T>(string name) where T : notnull
        => (from held in Products.Maybe(() => this switch {
            Content { Value: var content, Requirement: var requirement } => requirement.Match(
                Some: extra => content.GetExtraRequirementParameter(name, extra),
                None: () => content.GetParameter(name)),
            Meshes { Value: var owner, Provider: var provider } => owner.GetCustomRenderMeshParameter(provider, name),
            Effect { Value: var data } => data.GetParameter(name),
        })
            from lent in Products.Acquired(IO.pure(held.Bind(static found => Optional(found as IDisposable))))
            from value in IO.lift(held.Bind(found => Optional(new NamedValue(name, found).Value)).Traverse(found => Conversions.Cast<T>(found, name)).As())
            select value).Bracket();

    public IO<Unit> Write(string name, object value)
        => this switch {
            Content { Value: var content, Requirement: var requirement } => requirement.Match(
                Some: extra => IO.lift(() => Variant(value).Bind(held => Native.Value<byte>((content.Id, name, extra), _ => Written(content, name, extra, held), content)))
                    .Map(static _ => unit)
                    .OnMainThread,
                None: () => Products.Accepted(() => content.SetParameter(name, value))),
            Meshes { Value: var owner, Provider: var provider } => IO.lift(() => owner.SetCustomRenderMeshParameter(provider, name, value)),
            Effect { Value: var data } => Products.Accepted(() => data.SetParameter(name, value)),
        };

    // --- [VARIANTS]

    private static Fin<(rasm_rhino_variant Value, string Text, byte[] Bytes)> Variant(object? value)
        => value switch {
            null => Held(rasm_rhino_variant_kind.@null, []),
            bool flag => Held(rasm_rhino_variant_kind.@bool, [flag ? 1d : 0d]),
            int number => Held(rasm_rhino_variant_kind.integer, [number]),
            float number => Held(rasm_rhino_variant_kind.@float, [number]),
            double number => Held(rasm_rhino_variant_kind.@double, [number]),
            Color color => Variant(new Color4f(color)),
            Color4f color => Held(rasm_rhino_variant_kind.color, [color.R, color.G, color.B, color.A]),
            Vector2d vector => Held(rasm_rhino_variant_kind.vector2, [vector.X, vector.Y]),
            Point2d point => Held(rasm_rhino_variant_kind.vector2, [point.X, point.Y]),
            Vector3d vector => Held(rasm_rhino_variant_kind.vector3, [vector.X, vector.Y, vector.Z]),
            Point3d point => Held(rasm_rhino_variant_kind.vector3, [point.X, point.Y, point.Z]),
            Point4d point => Held(rasm_rhino_variant_kind.point4, [point.X, point.Y, point.Z, point.W]),
            Transform xform => Held(rasm_rhino_variant_kind.matrix, [.. Enumerable.Range(0, 16).Select(entry => xform[entry / 4, entry % 4])]),
            Guid id => Held(rasm_rhino_variant_kind.uuid, []).Map(held => held with { Value = held.Value with { id = id } }),
            DateTime time => Held(rasm_rhino_variant_kind.time, []).Map(held => held with { Value = held.Value with { time = new DateTimeOffset(time).ToUnixTimeSeconds() } }),
            string text => Held(rasm_rhino_variant_kind.@string, []).Map(held => held with { Text = text }),
            byte[] bytes => Held(rasm_rhino_variant_kind.buffer, []).Map(held => held with { Bytes = bytes }),
            _ => Fault.Of(RhinoReason.Unsupported, value.GetType()),
        };

    private static Fin<(rasm_rhino_variant Value, string Text, byte[] Bytes)> Held(rasm_rhino_variant_kind kind, ReadOnlySpan<double> values) {
        rasm_rhino_variant held = new() { kind = kind };
        values.CopyTo(held.values);
        return (held, "", []);
    }

    private static unsafe rasm_rhino_status Written(RenderContent content, string name, string extra, (rasm_rhino_variant Value, string Text, byte[] Bytes) held) {
        fixed (char* parameter = name, requirement = extra, text = held.Text)
        fixed (byte* bytes = held.Bytes) {
            rasm_rhino_variant variant = held.Value with { text = new() { units = (ushort*)text, count = (nuint)held.Text.Length }, bytes = bytes, count = (nuint)held.Bytes.Length };
            return HostNative.rasm_rhino_content_requirement_write(
                (void*)content.CppPointer,
                new() { units = (ushort*)parameter, count = (nuint)name.Length },
                new() { units = (ushort*)requirement, count = (nuint)extra.Length },
                &variant,
                rasm_rhino_requirement_context.program);
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ContentField {

    // --- [KINDS]

    private sealed record FieldKind(
        Func<FieldDictionary, string, object, string, int, Field> Add, Option<Func<FieldDictionary, string, object, string, bool, int, Field>> Textured, Func<Field, object> Read);

    private static readonly FrozenDictionary<Type, FieldKind> s_kinds = new[] {
        Row<string>(static (fields, key, value, prompt, section) => fields.Add(key, value, prompt, section),
            static (fields, key, value, prompt, linear, section) => fields.AddTextured(key, value, prompt, linear, section)),
        Row<bool>(static (fields, key, value, prompt, section) => fields.Add(key, value, prompt, section),
            static (fields, key, value, prompt, linear, section) => fields.AddTextured(key, value, prompt, linear, section)),
        Row<int>(static (fields, key, value, prompt, section) => fields.Add(key, value, prompt, section),
            static (fields, key, value, prompt, linear, section) => fields.AddTextured(key, value, prompt, linear, section)),
        Row<float>(static (fields, key, value, prompt, section) => fields.Add(key, value, prompt, section),
            static (fields, key, value, prompt, linear, section) => fields.AddTextured(key, value, prompt, linear, section)),
        Row<double>(static (fields, key, value, prompt, section) => fields.Add(key, value, prompt, section),
            static (fields, key, value, prompt, linear, section) => fields.AddTextured(key, value, prompt, linear, section)),
        Row(static (fields, key, value, prompt, section) => fields.Add(key, new Color4f(value), prompt, section),
            static (fields, key, value, prompt, linear, section) => fields.AddTextured(key, new Color4f(value), prompt, linear, section),
            Some<Func<Field, Color>>(static field => field is Color4fField color ? color.SystemColorValue : field.GetValue<Color>())),
        Row<Color4f>(static (fields, key, value, prompt, section) => fields.Add(key, value, prompt, section),
            static (fields, key, value, prompt, linear, section) => fields.AddTextured(key, value, prompt, linear, section)),
        Row<Vector2d>(static (fields, key, value, prompt, section) => fields.Add(key, value, prompt, section),
            static (fields, key, value, prompt, linear, section) => fields.AddTextured(key, value, prompt, linear, section)),
        Row<Vector3d>(static (fields, key, value, prompt, section) => fields.Add(key, value, prompt, section),
            static (fields, key, value, prompt, linear, section) => fields.AddTextured(key, value, prompt, linear, section)),
        Row<Point2d>(static (fields, key, value, prompt, section) => fields.Add(key, value, prompt, section),
            static (fields, key, value, prompt, linear, section) => fields.AddTextured(key, value, prompt, linear, section)),
        Row<Point3d>(static (fields, key, value, prompt, section) => fields.Add(key, value, prompt, section),
            static (fields, key, value, prompt, linear, section) => fields.AddTextured(key, value, prompt, linear, section)),
        Row<Point4d>(static (fields, key, value, prompt, section) => fields.Add(key, value, prompt, section),
            static (fields, key, value, prompt, linear, section) => fields.AddTextured(key, value, prompt, linear, section)),
        Row<Guid>(static (fields, key, value, prompt, section) => fields.Add(key, value, prompt, section),
            static (fields, key, value, prompt, linear, section) => fields.AddTextured(key, value, prompt, linear, section)),
        Row<Transform>(static (fields, key, value, prompt, section) => fields.Add(key, value, prompt, section),
            static (fields, key, value, prompt, linear, section) => fields.AddTextured(key, value, prompt, linear, section)),
        Row<DateTime>(static (fields, key, value, prompt, section) => fields.Add(key, value, prompt, section),
            static (fields, key, value, prompt, linear, section) => fields.AddTextured(key, value, prompt, linear, section)),
        KeyValuePair.Create(typeof(byte[]), new FieldKind(static (fields, key, value, _, _) => fields.Add(key, (byte[])value), None, static field => field.GetValue<byte[]>())),
    }.ToFrozenDictionary();

    private static KeyValuePair<Type, FieldKind> Row<T>(
        Func<FieldDictionary, string, T, string, int, Field> add, Func<FieldDictionary, string, T, string, bool, int, Field> textured, Option<Func<Field, T>> read = default)
        where T : notnull
        => KeyValuePair.Create(typeof(T), new FieldKind(
            (fields, key, value, prompt, section) => add(fields, key, (T)value, prompt, section),
            Some(new Func<FieldDictionary, string, object, string, bool, int, Field>(
                (fields, key, value, prompt, linear, section) => textured(fields, key, (T)value, prompt, linear, section))),
            read.Map(static reads => new Func<Field, object>(field => reads(field))).IfNone(static () => static field => field.GetValue<T>())));

    // --- [FIELDS]

    public static ContentField<TState> Of<TState, T>(string key, Lens<TState, T> value, FieldTexture texture = FieldTexture.None) where TState : notnull where T : notnull
        => new(
            key,
            (row, content, prompt, state) => Kind(key, typeof(T)).Bind(kind => Bound(row, content, prompt, value.Get(state), typeof(T), kind, texture)),
            (field, state) => Kind(key, typeof(T)).Bind(kind => Conversions.Cast<T>(kind.Read(field), key)).Map(read => value.Set(read, state)),
            state => value.Get(state),
            file: false);

    public static ContentField<TState> File<TState>(string key, Lens<TState, string> path) where TState : notnull
        => new(
            key,
            (row, content, prompt, state) => row.Limits.Match(
                Some: limits => Fault.Of(RhinoReason.Unsupported, (row.Key, nameof(File), limits)),
                None: () => Conversions.Required<Field>(content.Fields.AddFilename(key, path.Get(state), prompt, row.Section), subject: key)),
            (field, state) => Conversions.Required(field.GetValue<string>(), subject: key).Map(read => path.Set(read, state)),
            state => path.Get(state),
            file: true);

    // --- [BINDING]

    private static Fin<FieldKind> Kind(string key, Type type) => s_kinds.TryGetValue(type, out FieldKind? kind) ? kind : Fault.Of(RhinoReason.Unsupported, (key, type));

    private static Fin<Field> Bound<TState>(ContentField<TState> row, RenderContent content, string prompt, object value, Type type, FieldKind kind, FieldTexture texture)
        where TState : notnull
        => row.Limits.Match(
            Some: Fin<Field> (limits) => (texture, type.IsInstanceOfType(limits.Least) && type.IsInstanceOfType(limits.Most)) switch {
                (FieldTexture.None, true) => content.CreateDynamicField(row.Key, prompt, Conversions.Unset(row.Prompt), value, limits.Least, limits.Most, row.Section)
                    ? Conversions.Required(content.Fields.GetField(row.Key), subject: row.Key)
                    : Fault.Of(RhinoReason.Declined, row.Key),
                (FieldTexture.None, false) => Fault.Of(RhinoReason.Unsupported, (row.Key, type, limits)),
                (FieldTexture.Encoded or FieldTexture.Linear, _) => Fault.Of(RhinoReason.Unsupported, (row.Key, texture, limits)),
            },
            None: () => texture switch {
                FieldTexture.None => Conversions.Required(kind.Add(content.Fields, row.Key, value, prompt, row.Section), subject: row.Key),
                FieldTexture.Encoded or FieldTexture.Linear => kind.Textured
                    .ToFin(Fault.Of(RhinoReason.Unsupported, (row.Key, type, texture)))
                    .Bind(add => Conversions.Required(add(content.Fields, row.Key, value, prompt, texture is FieldTexture.Linear, row.Section), subject: row.Key)),
            });
}

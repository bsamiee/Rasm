using System.Drawing;
using LanguageExt.Traits.Domain;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Render;
using Rhino.Render.Fields;
using Rhino.Render.PostEffects;

namespace Rasm.RhinoCommon.Render.Content;

// --- [TYPES] ---------------------------------------------------------------------------

public enum FieldTexture { None, Encoded, Linear }

public sealed record ContentField<TState> where TState : notnull {
    public string Key { get; }
    public Option<string> Prompt { get; init; }
    public bool Hashed { get; init; } = true;
    public Option<RenderMaterial.StandardChildSlots> Slot { get; init; }
    public int Section { get; init; }
    public Option<(object Least, object Most)> Limits { get; init; }
    public Func<ContentField<TState>, RenderContent, string, TState, Fin<Field>> Bind { get; }
    public Func<Field, TState, Fin<TState>> Read { get; }
    public Func<TState, object> Value { get; }
    internal bool File { get; }

    internal ContentField(
        string key, Func<ContentField<TState>, RenderContent, string, TState, Fin<Field>> bind, Func<Field, TState, Fin<TState>> read, Func<TState, object> value, bool file)
        => (Key, Bind, Read, Value, File) = (key, bind, read, value, file);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ContentField {
    public static ContentField<TState> Of<TState, T>(string key, Lens<TState, T> value, FieldTexture texture = FieldTexture.None) where TState : notnull where T : notnull
        => Of(key, value.Get, (state, read) => value.Set(read, state), texture);

    public static ContentField<TState> Of<TState, T>(string key, Func<TState, T> write, Func<TState, T, Fin<TState>> read, FieldTexture texture = FieldTexture.None)
        where TState : notnull where T : notnull
        => new(
            key,
            (row, content, prompt, state) => Bound(row, content, prompt, write(state), texture),
            (field, state) => Value<T>(field).Bind(value => read(state, value)),
            state => write(state),
            file: false);

    public static ContentField<TState> Whole<TState, T>(string key) where TState : DomainType<TState, T> where T : notnull
        => Of<TState, T>(key, static state => state.To(), static (_, value) => TState.From(value));

    public static ContentField<TState> File<TState>(string key, Lens<TState, string> path) where TState : notnull
        => new(
            key,
            (row, content, prompt, state) => row.Limits.Match(
                Some: limits => Fault.Of(RhinoReason.Unsupported, (row.Key, nameof(File), limits)),
                None: () => Conversions.Required<Field>(content.Fields.AddFilename(key, path.Get(state), prompt, row.Section), subject: key)),
            (field, state) => Value<string>(field).Map(read => path.Set(read, state)),
            state => path.Get(state),
            file: true);

    private static Fin<T> Value<T>(Field field) where T : notnull
        => Conversions.Cast<T>(field switch {
            StringField text => Conversions.Unset(Optional(text.Value)),
            Color4fField color when default(T) is Color => color.SystemColorValue,
            Color4fField color => color.Value,
            _ => field.GetValue<T>(),
        }, field.Name);

    private static Fin<Field> Bound<TState, T>(ContentField<TState> row, RenderContent content, string prompt, T value, FieldTexture texture)
        where TState : notnull where T : notnull {
        FieldDictionary fields = content.Fields;
        return value switch {
            string text => Add(text, fields.Add, fields.AddTextured),
            bool flag => Add(flag, fields.Add, fields.AddTextured),
            int number => Add(number, fields.Add, fields.AddTextured),
            float number => Add(number, fields.Add, fields.AddTextured),
            double number => Add(number, fields.Add, fields.AddTextured),
            Color color => Add(new Color4f(color), fields.Add, fields.AddTextured),
            Color4f color => Add(color, fields.Add, fields.AddTextured),
            Vector2d vector => Add(vector, fields.Add, fields.AddTextured),
            Vector3d vector => Add(vector, fields.Add, fields.AddTextured),
            Point2d point => Add(point, fields.Add, fields.AddTextured),
            Point3d point => Add(point, fields.Add, fields.AddTextured),
            Point4d point => Add(point, fields.Add, fields.AddTextured),
            Guid id => Add(id, fields.Add, fields.AddTextured),
            Transform matrix => Add(matrix, fields.Add, fields.AddTextured),
            DateTime date => Add(date, fields.Add, fields.AddTextured),
            byte[] bytes when texture is FieldTexture.None => row.Limits.Match(Some: Limited, None: () => Conversions.Required<Field>(fields.Add(row.Key, bytes), subject: row.Key)),
            _ => Fault.Of(RhinoReason.Unsupported, (row.Key, value.GetType(), texture)),
        };

        Fin<Field> Add<TValue>(TValue initial, Func<string, TValue, string, int, Field> plain, Func<string, TValue, string, bool, int, Field> textured)
            => row.Limits.Match(Some: Limited, None: () => Conversions.Required(texture switch {
                FieldTexture.None => plain(row.Key, initial, prompt, row.Section),
                FieldTexture.Encoded or FieldTexture.Linear => textured(row.Key, initial, prompt, texture is FieldTexture.Linear, row.Section),
            }, subject: row.Key));

        Fin<Field> Limited((object Least, object Most) limits)
            => texture is FieldTexture.None && limits is (T, T)
                ? content.CreateDynamicField(row.Key, prompt, Conversions.Unset(row.Prompt), value, limits.Least, limits.Most, row.Section)
                    ? Conversions.Required(fields.GetField(row.Key), subject: row.Key)
                    : Fault.Of(RhinoReason.Declined, row.Key)
                : Fault.Of(RhinoReason.Unsupported, (row.Key, texture, limits));
    }
}

public static class Parameters {
    extension(RenderContent content) {
        public IO<Option<T>> ReadParameter<T>(string name, Option<string> requirement = default) where T : notnull
            => Decoded<T>(name, () => requirement.Match(Some: extra => content.GetExtraRequirementParameter(name, extra), None: () => content.GetParameter(name)));

        public IO<Unit> WriteParameter(string name, object value, Option<string> requirement = default)
            => requirement.Match(
                Some: extra => use(() => new Variant(value))
                    .Bind(variant => Calls.Accepted(() => content.SetExtraRequirementParameter(name, extra, variant, RenderContent.ExtraRequirementsSetContexts.Program)))
                    .Bracket().OnMainThread,
                None: () => Calls.Accepted(() => content.SetParameter(name, value)));
    }

    extension(RhinoObject owner) {
        public IO<Option<T>> ReadParameter<T>(Guid provider, string name) where T : notnull => Decoded<T>(name, () => owner.GetCustomRenderMeshParameter(provider, name));
        public IO<Unit> WriteParameter(Guid provider, string name, object value) => IO.lift(() => owner.SetCustomRenderMeshParameter(provider, name, value));
    }

    extension(PostEffectData effect) {
        public IO<Option<T>> ReadParameter<T>(string name) where T : notnull => Decoded<T>(name, () => effect.GetParameter(name));
        public IO<Unit> WriteParameter(string name, object value) => Calls.Accepted(() => effect.SetParameter(name, value));
    }

    private static IO<Option<T>> Decoded<T>(string name, Func<object?> read) where T : notnull
        => IO.lift(() => {
            object? held = read();
            using Variant? variant = held as Variant;
            return Optional(held switch {
                Variant found => found.AsObject(),
                Field field => field.ValueAsObject(),
                _ => held,
            }).Traverse(found => Conversions.Cast<T>(found, name)).As();
        });
}

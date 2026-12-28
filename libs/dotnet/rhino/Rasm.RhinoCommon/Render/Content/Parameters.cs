using Rasm.RhinoCommon.Documents.Host;
using Rhino.DocObjects;
using Rhino.Render;
using Rhino.Render.Fields;
using Rhino.Render.PostEffects;

namespace Rasm.RhinoCommon.Render.Content;

// --- [OPERATIONS] ----------------------------------------------------------------------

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

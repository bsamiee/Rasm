using System.Collections;
using PolyType.Abstractions;
using PolyType.ReflectionProvider;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Effects;
using Rhino.Collections;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.Settings;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class RenderOverrides {

    internal static IO<Unit> Restore(RenderSettings prior, RenderSettings applied, RenderSettings current)
        => IO.lift(() => {
            Fields<RenderSettings>.Restore(prior, applied, current);
            Part(static settings => settings.RenderChannels);
            Part(static settings => settings.LinearWorkflow);
            Part(static settings => settings.Dithering);
            Part(static settings => settings.SafeFrame);
            Part(static settings => settings.GroundPlane);
            Part(static settings => settings.Skylight);
            Part(static settings => settings.Sun);
            toSeq(Enum.GetValues<RenderSettings.EnvironmentUsage>()).Iter(usage => {
                Guid Id(RenderSettings settings) => settings.RenderEnvironmentId(usage, RenderSettings.EnvironmentPurpose.Standard);
                bool Enabled(RenderSettings settings) => settings.RenderEnvironmentOverride(usage);
                Changed(Id(prior), Id(applied), Id(current)).Iter(id => current.SetRenderEnvironmentId(usage, id));
                Changed(Enabled(prior), Enabled(applied), Enabled(current)).Iter(on => current.SetRenderEnvironmentOverride(usage, on));
            });
            return Dictionary(prior.AttachedDictionary, applied.AttachedDictionary, current);

            void Part<T>(Func<RenderSettings, T> select) where T : class, IDisposable {
                using T before = select(prior);
                using T written = select(applied);
                using T live = select(current);
                Fields<T>.Restore(before, written, live);
            }
        }) >> EffectList.Restore(prior, applied, current);

    private static Option<T> Changed<T>(T prior, T applied, T current)
        => Conversions.Present(!Same(prior, applied) && Same(applied, current), prior);

    private static bool Same<T>(T left, T right)
        => (left, right) switch {
            (ArchivableDictionary a, ArchivableDictionary b) => a.Count == b.Count && a.Name == b.Name && a.Version == b.Version
                && a.Keys.All(key => b.TryGetValue(key, out object value) && Same(a[key], value)),
            (System.Array a, System.Array b) => StructuralComparisons.StructuralEqualityComparer.Equals(a, b),
            _ => Conversions.Same(left, right),
        };

    private static Fin<Unit> Dictionary(ArchivableDictionary prior, ArchivableDictionary applied, RenderSettings current) {
        ArchivableDictionary live = current.AttachedDictionary;
        return Calls.Each<string, Unit>(toSeq(prior.Keys.Concat(applied.Keys).Distinct(StringComparer.Ordinal)), (key, _) => {
            object? Value(ArchivableDictionary dictionary) => dictionary.TryGetValue(key, out object value) ? value : null;
            object? before = Value(prior);
            object? written = Value(applied);
            return Same(before, written) || !Same(written, Value(live)) ? unit
                : before is null ? ignore(current.UserDictionary.Remove(key)) : current.UserDictionary.Put(key, before);
        }).Map(static _ => unit);
    }

    private sealed class Fields<T> : TypeShapeVisitor where T : class {
        private static readonly Seq<Func<T, T, T, Option<Action>>> s_members = ReflectionTypeShapeProvider.Default.GetTypeShape<T>() is IObjectTypeShape<T> shape
            ? toSeq(shape.Properties.Select(property => property.Accept(new Fields<T>())).OfType<Func<T, T, T, Option<Action>>>()).Strict() : [];

        internal static void Restore(T prior, T applied, T current)
            => (s_members.Choose(read => read(prior, applied, current)) + ((prior, applied, current) switch {
                (Sun before, Sun written, Sun live) => Changed(before.GetDateTime(DateTimeKind.Local), written.GetDateTime(DateTimeKind.Local), live.GetDateTime(DateTimeKind.Local))
                    .Map<Action>(value => () => live.SetDateTime(value, DateTimeKind.Local)).ToSeq()
                    + Changed(before.Vector, written.Vector, live.Vector).Filter(_ => before.ManualControlOn && live.ManualControlOn == written.ManualControlOn)
                        .Map<Action>(value => () => live.Vector = value).ToSeq(),
                _ => Seq<Action>(),
            })).Strict().Iter(static apply => apply());

        public override object? VisitProperty<TDeclaringType, TPropertyType>(IPropertyShape<TDeclaringType, TPropertyType> propertyShape, object? state = null)
            => propertyShape is IPropertyShape<T, TPropertyType> { HasGetter: true, IsGetterPublic: true, HasSetter: true, IsSetterPublic: true } property
                && property.AttributeProvider.GetCustomAttribute<ObsoleteAttribute>(inherit: true) is null
                && propertyShape is not IPropertyShape<Sun, TPropertyType> { Name: nameof(Sun.Vector) or nameof(Sun.Azimuth) or nameof(Sun.Altitude) }
                ? Assign(property) : null;

        private static Func<T, T, T, Option<Action>> Assign<TValue>(IPropertyShape<T, TValue> property) {
            Getter<T, TValue> read = property.GetGetter();
            Setter<T, TValue> write = property.GetSetter();
            return (prior, applied, current) => (applied, current, property.Name) switch {
                (RenderSettings a, RenderSettings b, nameof(RenderSettings.UseViewportSize)) when a.ImageSize != b.ImageSize => None,
                (RenderSettings a, RenderSettings b, nameof(RenderSettings.RenderSource)) when RenderView.Of(a) != RenderView.Of(b) => None,
                (RenderChannels a, RenderChannels b, nameof(RenderChannels.Mode)) when !Same(a.CustomList, b.CustomList) => None,
                (Sun a, Sun b, nameof(Sun.ManualControlOn)) when a.ManualControlOn && a.Vector != b.Vector => None,
                _ => Changed(read(ref prior), read(ref applied), read(ref current)).Map<Action>(value => () => write(ref current, value)),
            };
        }
    }
}

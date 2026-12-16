using System.ComponentModel;
using System.Globalization;
using System.Reflection;
using Grasshopper2.Doc;
using Grasshopper2.Doc.Migration;
using Grasshopper2.Types;
using Grasshopper2.UI;
using Grasshopper2.UI.Icon;
using Grasshopper2.UI.InputPanel;
using Grasshopper2.UI.Toolbar;
using Rasm.Grasshopper.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rasm.UI.Editing.Properties;

namespace Rasm.Grasshopper.Objects;

// --- [MODELS] --------------------------------------------------------------------------

public abstract record ObjectDefinition(Guid Id) {
    public Option<Nomen> Nomen { get; init; }
    public Option<IIcon> Icon { get; init; }
    public Option<Body> Body { get; init; }
    public Seq<Former> Formerly { get; init; }
    public Func<IDocumentObject, Seq<BarItem>> Rows { get; init; } = static _ => [];
    public Func<IDocumentObject, IO<Unit>> Attached { get; init; } = static _ => IO.pure(unit);

    internal abstract Fin<Type> Host<TMarker>() where TMarker : IDefined<ObjectDefinition>;

    internal virtual (int Inputs, int Outputs) Sides => (1, 1);

    internal Nomen Named(Type marker)
        => Nomen.IfNone(() => new Nomen(
                StateShape.Worded(marker.Name),
                Optional(marker.GetCustomAttribute<DescriptionAttribute>()).Map(static held => held.Description).ValueUnsafe(),
                section: Optional(marker.Namespace).Bind(static space => toSeq(space.Split('.')).Last).ValueUnsafe()))
            switch {
                { Chapter.Length: > 0 } named => named,
                var named => Optional(marker.Assembly.GetCustomAttribute<AssemblyTitleAttribute>()).Map(title => named.WithChapter(title.Title)).IfNone(named),
            };

    internal IAttributes Bodied(Func<IAttributes> inner) => Body.Map(body => (IAttributes)new BodyAttributes(inner(), body)).IfNone(inner);

    internal Unit Panelled(IDocumentObject owner, InputPanel panel, Seq<BarItem> rows) => (rows + Rows(owner)).Iter(row => panel.AddBar(drawCategoryLabels: false, row));

    internal IIcon Iconed(Type marker, Func<IIcon> fallback) => Icon.IfNone(() => Optional(AbstractIcon.FromResource($"{marker.Name}.ghicon", marker.Assembly)).IfNone(fallback));

    internal Unit Attach(DocumentObject owner)
        => ignore(Session.Run((
            from scope in IO.lift(static () => Atom(Option<EnvIO>.None))
            from watched in HostEvent.Of<ObjectDocumentEventArgs>(handler => owner.DocumentChanged += handler, handler => owner.DocumentChanged -= handler)
                .Within(args =>
                    from prior in scope.ValueIO
                    from released in prior.Traverse(static held => IO.lift(held.Dispose)).As()
                    from fresh in IO.lift(() => Optional(args.NewDocument).Map(static _ => EnvIO.New(token: CancellationToken.None)))
                    from stored in scope.SwapIO(_ => fresh)
                    from started in fresh.Traverse(scoped => IO.lift(() => ignore(Session.StartAsync(Attached(owner).Scoped(Some(scoped)))))).As()
                    select unit)
            select unit).Scoped()));
}

public closed record Former {
    public sealed record Identity(Guid Id) : Former;

    public sealed record Grasshopper1(Guid ComponentId) : Former {
        public Func<Gh1MigrationRule, Gh1MigrationRule> Rule { get; init; } = static rule => rule;
    }

    public sealed record Migrator(IMigrateBase Migration) : Former;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ObjectValue {
    private const string Element = "Value";

    public static Preference<T> Of<T>(IDocumentObject owner, GrasshopperIO.Name key, T fallback, Nomen nomen) where T : notnull
        => Preference.Of(
            IO.lift(() => owner.CustomValues.Get(key.ToString(), NTuple.Empty) switch {
                var tuple when typeof(T).IsEnum => tuple.Get(Element, StringComparison.Ordinal, out int number) ? (T)Enum.ToObject(typeof(T), number) : fallback,
                var tuple => tuple.Get(Element, StringComparison.Ordinal, out T stored) ? stored : fallback,
            }),
            value => Written(owner, key, value, ("Set", nomen.Name), Guid.NewGuid()),
            Some(HostEvent.Of<KeyValueEventArgs>(handler => owner.CustomValues.ValueChanged += handler, handler => owner.CustomValues.ValueChanged -= handler)
                .Combine(HostEvent.Of<KeyValueEventArgs>(handler => owner.CustomValues.ValueDeleted += handler, handler => owner.CustomValues.ValueDeleted -= handler))
                .Choose(args => Conversions.Present(StringComparer.OrdinalIgnoreCase.Equals(args.Key, key.ToString()), unit))));

    internal static IO<Unit> Written<T>(IDocumentObject owner, GrasshopperIO.Name key, T value, Grasshopper2.Undo.VerbNoun name, Guid gesture) where T : notnull
        => Optional(owner.Document).Match(
            Some: document => DocumentEdit.Apply(document, name,
                new DocumentEdit.Change(new ObjectQuery.Ids(owner.InstanceId), new ObjectChange.Stored(key.ToString(), values => Stored(values, key, value)) { Gesture = gesture })).Map(static _ => unit),
            None: () => IO.lift(() => Stored(owner.CustomValues, key, value)));

    private static Unit Stored<T>(KeyedValues values, GrasshopperIO.Name key, T value) where T : notnull {
        values.Set(key.ToString(), new NTuple((Element, typeof(T).IsEnum ? Grasshopper2.Data.Garden.IPear(Convert.ToInt32(value, CultureInfo.InvariantCulture)) : Grasshopper2.Data.Garden.Pear(value))));
        return unit;
    }
}

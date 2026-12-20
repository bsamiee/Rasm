using System.ComponentModel;
using System.Globalization;
using System.Reflection;
using Grasshopper2.Data;
using Grasshopper2.Doc;
using Grasshopper2.Doc.Migration;
using Grasshopper2.Types;
using Grasshopper2.UI;
using Grasshopper2.UI.Icon;
using Grasshopper2.UI.InputPanel;
using Grasshopper2.UI.Toolbar;
using Grasshopper2.Undo;
using Rasm.Grasshopper.Canvases;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Styling;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rasm.Presentation.Editing.Properties;

namespace Rasm.Grasshopper.Objects;

// --- [MODELS] --------------------------------------------------------------------------

public abstract record ObjectDefinition(Guid Id) {
    public Option<Nomen> Nomen { get; init; }
    public Option<Func<IIcon>> Icon { get; init; }
    public Option<Body> Body { get; init; }
    public Seq<Former> Formerly { get; init; }
    public Func<IDocumentObject, Seq<BarItem>> Rows { get; init; } = static _ => [];
    public Func<IDocumentObject, InputPanel, IO<Unit>> Panel { get; init; } = static (_, _) => unitIO;
    public Func<IDocumentObject, IO<Unit>> Attached { get; init; } = static _ => unitIO;

    internal abstract Fin<Type> Host<TMarker>() where TMarker : IDefined<ObjectDefinition>;

    internal virtual (int Inputs, int Outputs) Sides => (1, 1);

    internal Nomen Named(Type marker)
        => Nomen.IfNone(() => new Nomen(
            StateShape.Worded(marker.Name),
            marker.GetCustomAttribute<DescriptionAttribute>()?.Description,
            section: marker.Namespace?.Split('.')[^1])) switch {
                { Chapter.Length: > 0 } named => named,
                var named => marker.Assembly.GetCustomAttribute<AssemblyTitleAttribute>() is { Title: var title } ? named.WithChapter(title) : named,
            };

    internal IAttributes Bodied(Func<IAttributes> inner) => Body.Map(body => (IAttributes)new BodyAttributes(inner(), body)).IfNone(inner);

    internal Unit Panelled(IDocumentObject owner, InputPanel panel, Seq<BarItem> rows)
        => ignore(Session.Run(IO.lift(() => (rows + Rows(owner)).Iter(row => panel.AddBar(drawCategoryLabels: false, row)))
            .Bind(_ => Panel(owner, panel)) >> EditorExtension.Panelled(owner, panel)));

    internal IIcon Iconed(Type marker, Func<IIcon> fallback)
        => Icon.Match(Some: static create => create(), None: () => ComponentIcons.Conventional(marker.Assembly, marker.Name).IfNone(fallback));

    internal Unit Attach(DocumentObject owner)
        => ignore(Session.Run((
            from scope in IO.env
            from slot in IO.lift(static () => Ref(Option<Owned<Unit>>.None))
            let attach = Scopes.Replace(slot, IO.pure(owner).Bind(held => Attached(held)))
            from released in Scopes.Released(Scopes.Clear(slot))
            from watched in HostEvent.Of<ObjectDocumentEventArgs>(handler => owner.DocumentChanged += handler, handler => owner.DocumentChanged -= handler)
                .Within(args => (Scopes.Clear(slot) >> when(args.NewDocument is not null, attach).As()).Scoped(Some(scope)))
            from initial in when(owner.Document is not null, attach).As()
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

    public static Preference<T> Of<T>(IDocumentObject owner, GrasshopperIO.Name key, T fallback, Nomen nomen) where T : notnull {
        string name = key.ToString();
        KeyedValues values = owner.CustomValues;
        return Preference.Of(
            IO.lift(() => values.Get(name, NTuple.Empty) switch {
                var tuple when tuple.Get(Element, StringComparison.Ordinal, out T stored) => stored,
                var tuple when typeof(T).IsEnum && tuple.Get(Element, StringComparison.Ordinal, out int number) => (T)Enum.ToObject(typeof(T), number),
                var tuple when typeof(T).IsEnum && tuple.Get(Element, StringComparison.Ordinal, out string digits)
                    && Enum.TryParse(typeof(T), digits, out object? parsed) => (T)parsed,
                _ => fallback,
            }),
            value => Written(owner, key, value, ("Set", nomen.Name), Guid.NewGuid()),
            Some((HostEvent.Of<KeyValueEventArgs>(handler => values.ValueChanged += handler, handler => values.ValueChanged -= handler)
                + HostEvent.Of<KeyValueEventArgs>(handler => values.ValueDeleted += handler, handler => values.ValueDeleted -= handler))
                .Choose(args => Conversions.Present(StringComparer.InvariantCultureIgnoreCase.Equals(args.Key, name), unit))));
    }

    internal static IO<Unit> Written<T>(IDocumentObject owner, GrasshopperIO.Name key, T value, VerbNoun name, Guid gesture) where T : notnull {
        Documents.ObjectChange.Stored edit = Storing(key, value, gesture);
        return IO.lift(() => Optional(owner.Document)).Bind(held => held.Match(
            Some: document => DocumentEdit.Apply(document, name, new DocumentEdit.Change(new ObjectQuery.Ids(owner.InstanceId), edit)).Map(unit),
            None: () => IO.lift(() => edit.Write(owner.CustomValues))));
    }

    internal static Documents.ObjectChange.Stored Storing<T>(GrasshopperIO.Name key, T value, Guid gesture) where T : notnull {
        string address = key.ToString();
        IPear pear = value switch {
            Enum choice when Convert.ToDecimal(choice, CultureInfo.InvariantCulture) is >= int.MinValue and <= int.MaxValue and var number => Garden.Pear((int)number),
            Enum choice => Garden.Pear(choice.ToString("D")),
            _ => Garden.Pear(value),
        };
        return new(address, values => values.Set(address, new NTuple((Element, pear)))) { Gesture = gesture };
    }
}

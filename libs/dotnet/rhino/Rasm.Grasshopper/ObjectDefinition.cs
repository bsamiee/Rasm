using System.ComponentModel;
using System.Reflection;
using Grasshopper2.Doc;
using Grasshopper2.Doc.Migration;
using Grasshopper2.UI;
using Grasshopper2.UI.Icon;
using Grasshopper2.UI.InputPanel;
using Grasshopper2.UI.Toolbar;
using Rasm.Editing.Properties;
using Rasm.Grasshopper.Canvases;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Styling;
using Rasm.RhinoCommon;

namespace Rasm.Grasshopper;

// --- [TYPES] ---------------------------------------------------------------------------

public abstract record ObjectDefinition(Guid Id) {
    public Option<Nomen> Nomen { get; init; }
    public Option<Func<IIcon>> Icon { get; init; }
    public Seq<Func<IDocumentObject, Body>> Body { get; init; }
    public Seq<Former> Formerly { get; init; }
    public Func<IDocumentObject, Seq<BarItem>> Rows { get; init; } = static _ => [];
    public Func<IDocumentObject, InputPanel, IO<Unit>> Panel { get; init; } = static (_, _) => unitIO;
    public Func<IDocumentObject, IO<Unit>> Attached { get; init; } = static _ => unitIO;

    internal virtual (int Inputs, int Outputs) Sides => (1, 1);

    internal abstract Fin<ObjectFactory> Host<TMarker>() where TMarker : IDefined<ObjectDefinition>;

    private protected ObjectFactory Factory<THost>() where THost : class, IDocumentObject, new()
        => new(this, typeof(THost), static () => new THost());

    internal Nomen Named(Type marker)
        => Nomen.IfNone(() => new Nomen(
            StateShape.Worded(marker.Name),
            marker.GetCustomAttribute<DescriptionAttribute>()?.Description,
            section: marker.Namespace?.Split('.')[^1])) switch {
                { Chapter.Length: > 0 } named => named,
                var named => marker.Assembly.GetCustomAttribute<AssemblyTitleAttribute>() is { Title: var title } ? named.WithChapter(title) : named,
            };

    [System.ComponentModel.Description("Gives an object from a file the name and the description this version of the plug-in states. The name a person typed stays, as Grasshopper stores it apart")]
    internal Unit Renamed(IDocumentObject owner, Type marker) {
        Nomen named = Named(marker);
        owner.ModifyNameAndInfo(named.Name, named.Info);
        return unit;
    }

    internal IAttributes Bodied(Func<IAttributes> inner, Seq<Func<IDocumentObject, Body>> added = default)
        => (Body + added) switch {
            { IsEmpty: true } => inner(),
            var bodies => new BodyAttributes(inner(), bodies),
        };

    internal Unit Panelled(IDocumentObject owner, InputPanel panel, Seq<BarItem> rows)
        => ignore(Session.Run(IO.lift(() => (rows + Rows(owner)).Iter(row => panel.AddBar(drawCategoryLabels: false, row)))
            .Bind(_ => Panel(owner, panel)) >> EditorOperations.Panelled(owner, panel)));

    internal IIcon Iconed(Type marker, Func<IIcon> fallback)
        => Icon.Match(Some: static create => create(), None: () => ComponentIcons.Conventional(marker.Assembly, marker.Name).IfNone(fallback));

    internal Unit Attach(DocumentObject owner, Func<IO<Unit>>? setup = null)
        => InDocument(owner, () => Attached(owner) >> (setup?.Invoke() ?? unitIO));

    internal static Unit InDocument(IDocumentObject owner, Func<IO<Unit>> open) {
        Attachment<Document> subscription = new(_ => open());
        Unit Changed() => ignore(Session.Run(subscription.Set(owner.Document).Scoped()));
        owner.DocumentChanged += (_, _) => Changed();
        return owner.Document is null ? unit : Changed();
    }
}

internal sealed record ObjectFactory(ObjectDefinition Definition, Type Host, Func<IDocumentObject> Create);

public closed record Former {
    public sealed record Identity(Guid Id) : Former;

    public sealed record Grasshopper1(Guid ComponentId) : Former {
        public Func<Gh1MigrationRule, Gh1MigrationRule> Rule { get; init; } = static rule => rule;
    }

    public sealed record Migrator(IMigrateBase Migration) : Former;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ObjectDeclaration<TMarker> where TMarker : IDefined<ObjectDefinition> {
    internal static ObjectDefinition Definition { get; } = TMarker.Definition;

    private static readonly Lazy<Fin<ObjectFactory>> s_factory = new(static () => Try.lift(static () => Definition.Host<TMarker>()).Run());
    internal static Fin<ObjectFactory> Factory() => s_factory.Value;
}

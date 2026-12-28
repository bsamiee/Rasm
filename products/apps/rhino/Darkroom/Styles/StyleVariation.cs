using System.ComponentModel.DataAnnotations;
using System.Runtime.CompilerServices;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Settings;
using Rasm.Traversals;

namespace Darkroom.Styles;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record StyleEdits(string Name) {
    public Option<StylePalette> Palette { get; init; }
    [Range(0.25d, 6d)] [Step(0.05d)] public Option<double> Pen { get; init; }
    public Option<bool> LinkAmbient { get; init; }
    public ViewportStyle Settings { get; init; } = new();
}

internal sealed record StyleLook(ViewportStyle Settled, ViewportStyle Shown, HashSet<Key> Idle, HashSet<Key> Stated);

internal sealed record StyleVariation(Guid Id, VisualStyle Source, StyleEdits Edits) {
    private sealed record Limits(StyleEdits Edits, Property<StyleEdits> Field) : IShapeReader<Fin<StyleEdits>> {
        public Fin<StyleEdits> Read<T>() where T : notnull
            => Field is Property<StyleEdits, T> field && field.Domain(Edits) is Domain<T>.Measured scale
                && field.Read(Edits).ToSeq() is [var value] && scale.Nearest(value) is { Refusal.IsSome: true, At: var nearest }
                ? field.Written(Edits, nearest)
                : Edits;
    }

    private sealed record Stored(Guid Id, string Source, Guid Basis, bool AsRegistered, StyleEdits Edits) {
        internal Option<Stored> Bounded => Property.Derived<StyleEdits>().FoldM(Edits, static (edits, field) => field.Open(new Limits(edits, field)))
            .As().ToOption().Map(edits => this with { Edits = edits });

        internal IO<StyleVariation> Open(Seq<VisualStyle> presets)
            => presets.Find(style => string.Equals(style.Name, Source, StringComparison.Ordinal) && style.Basis == Basis).Match(
                Some: IO.pure,
                None: () => VisualStyle.Registered(Basis, Source)
                    | @catch(static error => error.IsExpected && !error.IsCancellation,
                        _ => IO.pure(new VisualStyle(Source, Basis, new ViewportStyle()) { AsRegistered = AsRegistered })))
                .Map(source => new StyleVariation(Id, source, Edits));
    }

    private static readonly ViewportStyle s_none = new();
    private static readonly ConditionalWeakTable<StyleVariation, StyleLook> s_looks = [];
    private static readonly Key s_softness = Property.Keyed(static (ViewportStyle style) => style.Shadows.Blur);
    private static readonly Key s_ruled = Property.Keyed(static (ViewportStyle style) => style.Shading.ParallelLines);
    private static readonly Key s_painted = Property.Keyed(static (ViewportStyle style) => style.Painting.Enabled);

    internal long Revision { get; private init; }
    internal ViewportStyle Whole { get; private init; } = s_none;

    // --- [LOOK]

    internal bool LinksAmbient => Edits.LinkAmbient.IfNone(Source.LinkAmbient);
    internal StylePalette Palette => Edits.Palette.IfNone(Source.Style.Palette);

    private ViewportStyle Recolored
        => (LinksAmbient && !Source.LinkAmbient ? Source.Style with { Lighting = Source.Style.Lighting with { Ambient = None } } : Source.Style)
            .Recolored(Palette, Edits.Pen.IfNone(1d), LinksAmbient);

    internal VisualStyle Style => Source with {
        Name = Named().Edits.Name,
        Identity = Id,
        Style = Edits.Settings.Rebased(s_none, Recolored),
        LinkAmbient = LinksAmbient,
    };

    internal StyleLook Look => s_looks.GetValue(this, static held => {
        ViewportStyle settled = held.Whole + held.Recolored;
        ViewportStyle shown = held.Edits.Settings.Rebased(s_none, settled);
        HashSet<Key> idle = shown.Idle();
        return new(settled, shown,
            held.LinksAmbient ? idle.TryAdd(Property.Keyed(static (ViewportStyle style) => style.Lighting.Ambient)) : idle,
            toHashSet(held.Edits.Settings.Changes().Rows.Map(static row => row.Key)));
    });

    internal int EditCount
        => Seq(!string.Equals(Named().Edits.Name, Source.Name, StringComparison.Ordinal), Edits.Palette.IsSome, Edits.Pen.IsSome, Edits.LinkAmbient.IsSome)
            .Filter(static changed => changed).Count + Look.Stated.Count;

    internal bool HasEdits => EditCount > 0;

    // --- [EDITING]

    internal StyleVariation Named() {
        string trimmed = Edits.Name.Trim();
        string name = trimmed.Length > 0 ? trimmed : Source.Name;
        return string.Equals(name, Edits.Name, StringComparison.Ordinal) ? this : this with { Edits = Edits with { Name = name } };
    }

    internal string CopyName => Wording.Write(LocalText.Culture, "Style.Copy", ("name", Named().Edits.Name));

    internal StyleVariation Copied(string name) => this with { Id = Guid.CreateVersion7(), Edits = Edits with { Name = name } };

    internal Seq<StyleVariation> In(Seq<StyleVariation> held)
        => held.Exists(style => style.Id == Id) ? held.Map(style => style.Id == Id ? this : style).Strict() : this.Cons(held);

    internal StyleVariation Reset() => Revise(static edits => new StyleEdits(edits.Name));

    internal StyleVariation Revise(Func<StyleEdits, StyleEdits> change) {
        StyleEdits next = change(Edits);
        return next == Edits ? this : this with { Edits = next, Revision = Revision + 1L };
    }

    internal StyleVariation Repainted(StylePalette palette) => Revise(edits => edits with { Palette = palette == Source.Style.Palette() ? None : Some(palette) });

    internal StyleVariation Restyled(ViewportStyle next) {
        (ViewportStyle settled, ViewportStyle shown) = (Look.Settled, Look.Shown);
        ViewportStyle followed = next with {
            Shadows = next.Shadows.Blur.Filter(blur => shown.Shadows.Blur != Some(blur))
                .Map(blur => next.Shadows with { SoftEdgeQuality = shown.Shadows.Softened(blur).SoftEdgeQuality }).IfNone(next.Shadows),
            Shading = (On(shown.Shading.ParallelLines), On(next.Shading.ParallelLines), On(settled.Shading.ParallelLines)) switch {
                (false, true, true) => Ruled(next.Shading, settled.Shading),
                (false, true, false) => Ruled(next.Shading, new() { ParallelLines = true, ParallelLinePixels = 1, ParallelLineSeparation = 5, ParallelLineRotation = 23 }),
                _ => next.Shading,
            },
            Painting = (On(shown.Painting.Enabled), On(next.Painting.Enabled), On(settled.Painting.Enabled)) switch {
                (false, true, true) => settled.Painting,
                (false, true, false) => next.Painting with { Medium = PaintingMedium.Watercolor, Paint = true },
                _ => next.Painting,
            },
        };
        ViewportStyle stated = (followed - shown).Rebased(s_none, Edits.Settings);
        return Revise(edits => edits with {
            Settings = stated with {
                Shading = stated.Shading.ParallelLines == Some(value: false) ? Ruled(stated.Shading, new() { ParallelLines = Overruled(settled.Shading.ParallelLines) }) : stated.Shading,
                Painting = stated.Painting.Enabled == Some(value: false) ? new() { Enabled = Overruled(settled.Painting.Enabled) } : stated.Painting,
            },
        });

        static bool On(Option<bool> flag) => flag.IfNone(noneValue: false);

        static Option<bool> Overruled(Option<bool> settled) => On(settled) ? Some(value: false) : None;
    }

    private static ViewportShading Ruled(ViewportShading shading, ViewportShading lines)
        => shading with {
            ParallelLines = lines.ParallelLines,
            ParallelLinePixels = lines.ParallelLinePixels,
            ParallelLineSeparation = lines.ParallelLineSeparation,
            ParallelLineRotation = lines.ParallelLineRotation,
        };

    internal StyleVariation Cleared(Key setting)
        => Revise(edits => edits with {
            Settings = setting switch {
                _ when setting == s_softness => edits.Settings with { Shadows = edits.Settings.Shadows with { Blur = None, SoftEdgeQuality = None } },
                _ when setting == s_ruled => edits.Settings with { Shading = Ruled(edits.Settings.Shading, new()) },
                _ when setting == s_painted => edits.Settings with { Painting = new() },
                _ => edits.Settings.Without(setting),
            },
        });

    // --- [SOURCE]

    internal IO<StyleVariation> Opened
        => Source.Whole.Map(whole => this with { Whole = whole }) | @catch(static error => error.IsExpected && !error.IsCancellation, _ => IO.pure(this));

    internal StyleVariation Renewed(VisualStyle source)
        => Source.Basis == source.Basis && Source.AsRegistered == source.AsRegistered ? this with { Source = source, Whole = s_none, Revision = Revision + 1L } : this;

    // --- [STORAGE]

    internal static IO<Seq<StyleVariation>> Read(Guid owner)
        => StandardStyles.Read.Bind(presets => (Held(owner) | @catch(static error => error.Only(RhinoReason.Unreadable), IO.pure(Seq<Stored>())))
            .Bind(held => held.MapM(item => item.Open(presets))));

    internal IO<Unit> Save(Guid owner) {
        StyleVariation clean = Named();
        return Kept(owner, held => held.Add(new Stored(clean.Id, clean.Source.Name, clean.Source.Basis, clean.Source.AsRegistered, clean.Edits)), clean.Id);
    }

    internal static IO<Unit> Forget(Guid owner, Guid id) => Kept(owner, identity, id);

    private static IO<Unit> Kept(Guid owner, Func<Seq<Stored>, Seq<Stored>> change, Guid replaced)
        => Held(owner).Bind(held => Setting(owner).Write(Some(change(held.Filter(style => style.Id != replaced)).Strict())));

    private static IO<Seq<Stored>> Held(Guid owner)
        => Setting(owner).Read.Map(static held => held.IfNone([]).Choose(static item => item.Bounded).Strict());

    private static Preference<Option<Seq<Stored>>> Setting(Guid owner)
        => Preference.Stored<Seq<Stored>>(SettingsNode.Of(owner), new Key.Named(nameof(StyleVariation)));
}

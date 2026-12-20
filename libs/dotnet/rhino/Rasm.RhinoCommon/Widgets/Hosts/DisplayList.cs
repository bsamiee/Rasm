using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Interaction;
using System.Collections.Generic;
using System.Runtime.Versioning;
using Rasm.RhinoCommon.Documents;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rhino.DocObjects;
using SkiaSharp;
using Rasm.RhinoCommon.Display.Conduits;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Widgets.Pictures;
using Rasm.Skia.Hosting;
using Rhino;

namespace Rasm.RhinoCommon.Widgets.Hosts;

// --- [SERVICES] ------------------------------------------------------------------------

[SupportedOSPlatform("macos")]
internal sealed unsafe class DisplayList {

    private readonly DisplayRows _rows = new();
    private readonly DisplayPrograms _programs;
    private readonly DisplayStyles _styles;
    private readonly DisplayPrimitives _primitives;
    private readonly Pool<rhino_part> _parts;
    private readonly OrderedDictionary<StateEdit, uint> _edits;
    private readonly List<WidgetPart> _laid = [];
    private rhino_display_list _header;
    private rhino_transition _transition;

    private readonly DisplayIdentity _identity;

    public DisplayList(DisplayIdentity identity) {
        _identity = identity;
        _programs = new DisplayPrograms(_rows, identity);
        _styles = new DisplayStyles(_rows, _programs);
        _primitives = new DisplayPrimitives(_rows, _programs, _styles);
        _parts = _rows.Pool<rhino_part>(rhino_display_pool.parts);
        _edits = _rows.Ordered<StateEdit, uint>(ReferenceEqualityComparer.Instance);
    }

    public Seq<(uint First, BoundComponents Codec)> Bounds => _programs.Bounds;

    public ReadOnlyMemory<double> Values => _programs.Values;

    internal HashMap<Key, Point3d> Targets { get; private set; }

    internal Option<Key> Hovered(uint part) => part < _laid.Count ? _laid[(int)part].HoverKey : None;

    internal Fin<double> Scrubbed(uint index, Point3d motion, Option<Rasm.Skia.Styling.SolvedTheme> theme)
        => index < _laid.Count && _laid[(int)index].Input is PartInput.Hold hold
            ? hold.Drag.Scrubbed(motion, theme)
            : Fault.Of(RhinoReason.OutOfRange, index);

    internal Option<ObjectType> Receivers(StateEdit edit)
        => toSeq(_laid).Choose(static part => Optional(part.Input as PartInput.Carry)).Find(carry => ReferenceEquals(carry.Drop, edit)).Map(static carry => carry.Onto);

    public Option<StateEdit> Edit(uint index) => index < _edits.Count ? Some(_edits.GetAt((int)index).Key) : None;

    // --- [LOWERING]

    public Fin<Unit> Lowered(Widget widget, WidgetPresence presence, WidgetHost host, rhino_presence_flags stated, StyleEnvironment environment, RhinoDoc doc,
        HashMap<(Key Pane, Key Control), SKRect> controls, Func<DisplayImage, rhino_handle> image) {
        using DimensionStyle dimension = doc.DimStyles.Current;
        _styles.FormatWith(dimension.AngleFormat, environment.Culture);
        _programs.Controls(controls);
        Targets = widget.Targets(ScalarScope.Still);
        WidgetStyleSheet sheet = WidgetStyleSheet.Base.Combine(widget.StyleSheet).Combine(presence.StyleSheet);
        Seq<(WidgetPart Part, WidgetStyleSheet Sheet)> entries = Layout(widget, sheet).Strict();
        _laid.AddRange(entries.Map(static row => row.Part));
        entries.Map((row, index) => (row.Part, Index: (uint)index)).Iter(row => _programs.Register(row.Part, row.Index));
        Dictionary<DisplayIdentity.TargetKey, int> targets = entries.Choose(static row => DisplayIdentity.Target(row.Part))
            .AsEnumerable().CountBy(static target => target).ToDictionary();
        _parts.Add(entries, row => Lowered(row.Part, row.Sheet, sheet, widget, environment, image) with {
            id = DisplayIdentity.Target(row.Part).Filter(target => targets[target] == 1).Map(_identity.Part).IfNone(0ul),
        });
        uint alternate = _styles.Rows(environment);
        rhino_range frame = widget.Frame.Map(_programs.RangeOf).IfNone(default(rhino_range));
        _programs.WriteComponents(_styles);
        _header = new rhino_display_list {
            scale = double.Max(presence.Scale, 0.25d),
            singular = host.Named.Map(name => _styles.Text(name.Singular)).IfNone(default(rhino_range)),
            plural = host.Named.Map(name => _styles.Text(name.Plural)).IfNone(default(rhino_range)),
            frame = frame,
            presence = stated
                | (presence.Visible ? rhino_presence_flags.none : rhino_presence_flags.hidden)
                | (presence.Enabled ? rhino_presence_flags.none : rhino_presence_flags.disabled)
                | (presence.Waits ? rhino_presence_flags.waits : rhino_presence_flags.none)
                | (environment.Dark ? rhino_presence_flags.dark : rhino_presence_flags.none)
                | (widget.Output ? rhino_presence_flags.output : rhino_presence_flags.none),
            alternate = alternate,
        };
        _transition = _rows.Settled(Motion.Timed(WidgetStyleSheet.ValueTransition, environment.Choices.Contains(DisplayChoice.LessMotion)));
        return _rows.Outcome;
    }

    private uint Edited(StateEdit edit) => DisplayRows.Index(_edits, edit, _ => (uint)_edits.Count);

    private static Seq<(WidgetPart Part, WidgetStyleSheet Sheet)> Layout(Widget widget, WidgetStyleSheet sheet)
        => widget.Parts.Bind(part => {
            Seq<Primitive> visible = part.Primitives.Filter(static primitive => primitive is not CameraPicture);
            Seq<Primitive> sheets = part.Input is not PartInput.Passive || part.Tooltip.IsSome
                ? part.Primitives.Choose(static primitive => Optional(primitive as CameraPicture))
                    .Map(static picture => picture.Outline).Filter(static corners => corners.Count >= 3)
                    .Map(static corners => (Primitive)new Primitive.Path(corners.Map(static point => (ScalarPoint)point)) { Closed = true })
                : [];
            return (visible.IsEmpty && part.Primitives.Count is not 0 ? Seq<(WidgetPart Part, WidgetStyleSheet Styles)>()
                : Seq((Part: part with { Primitives = visible }, Styles: sheet)))
                + (sheets.IsEmpty ? [] : Seq((Part: part with {
                    Primitives = sheets,
                    Identity = visible.IsEmpty ? part.Identity : new object(),
                    Style = new WidgetStyle {
                        Fill = WidgetPaint.Transparent,
                        Stroke = WidgetPaint.Transparent,
                        Halo = WidgetPaint.Transparent,
                        Opacity = Some<Scalar>(1d),
                        HaloWidth = 0d,
                        Width = Some<Scalar>(0d),
                        Reveal = WidgetReveal.Always,
                    },
                }, Styles: WidgetStyleSheet.Empty)));
        });

    private static WidgetStyle Styled(WidgetPart part, WidgetStyleSheet sheet) {
        WidgetStyle own = part.Primitives.Choose(static primitive => Optional(primitive as Primitive.Grip)).Head.Map(grip => part.Style.Combine(new WidgetStyle {
            Point = grip.Point,
            PointRotation = Conversions.Present(grip.Rotation is not 0d && double.IsFinite(grip.Rotation), (float)grip.Rotation),
            Extent = grip.Radius.Map(static radius => (Scalar)(2d * radius)),
            Width = grip.Stroke.Map(static stroke => (Scalar)stroke),
        })).IfNone(part.Style);
        return part.Primitives.Find(static primitive => primitive is Primitive.Inset.Model).Map(_ => {
            WidgetStyle role = sheet[part.Role, part.Series];
            WidgetStyle scale = sheet[WidgetRole.TickLabel, part.Series];
            return own with {
                Face = own.Face | role.Face | scale.Face,
                FontSize = own.FontSize | role.FontSize | scale.FontSize,
                Weight = own.Weight | role.Weight | scale.Weight,
                Ink = own.Ink | role.Ink | scale.Ink,
            };
        }).IfNone(own);
    }

    private rhino_part Lowered(WidgetPart part, WidgetStyleSheet styles, WidgetStyleSheet sheet, Widget widget,
        StyleEnvironment environment, Func<DisplayImage, rhino_handle> image) {
        uint style = _styles.Requested(styles, part.Role, part.Series, Styled(part, styles));
        uint readout = part.Readout.IsSome
            ? _styles.Requested(sheet, WidgetRole.Readout, part.Series, (part.Input is PartInput.Hold ? Handles.Engaged : WidgetStyle.Empty).Combine(part.ReadoutStyle)) : style;
        uint label = part.Primitives.Exists(static primitive => primitive is Primitive.Ruler)
            ? _styles.Requested(sheet, WidgetRole.TickLabel, part.Series, WidgetStyle.Empty) : style;
        uint candidate = part.Input is PartInput.Carry ? _styles.Requested(sheet, WidgetRole.Candidate, part.Series, WidgetStyle.Empty) : style;
        Option<(WidgetPart NegativeY, WidgetPart PositiveY)> transverse = part.Input is PartInput.Hold hold ? hold.Transverse : None;
        return Framed(part.Frame) with {
            flags = (part.Enabled ? rhino_part_flags.none : rhino_part_flags.disabled)
                | (!widget.Menus.IsEmpty && (part.Role == WidgetRole.Tile || part is { Input: PartInput.Passive, Click.IsSome: true }) ? rhino_part_flags.menu : rhino_part_flags.none)
                | (part.Input is PartInput.Hold { Transverse.IsSome: true } ? rhino_part_flags.transverse : rhino_part_flags.none),
            shown = part.Shown.Map(_programs.Lowered).IfNone(DisplayPrograms.Whole),
            repeat = part.Repeat.Map(held => _programs.Lowered(held.Count)).IfNone(DisplayPrograms.Whole),
            repeat_offset = part.Repeat.Map(held => _programs.Lowered(held.Offset)).IfNone(default(rhino_place)),
            repeat_rotation = part.Repeat.Map(held => _programs.Lowered(held.Rotation)).IfNone(default(rhino_scalar)),
            input = Lowered(part.Input, candidate),
            primitives = _primitives.Primitives(part.Primitives, style, label, environment, image),
            motions = _primitives.Motions(part.Motions),
            readout = part.Readout.Map(text => _styles.Readout(text, _styles[readout], environment)).IfNone(default(rhino_range)),
            tooltip = (part.Tooltip | part.Input.Held.Map(static held => held.Name)).Map(_styles.Text).IfNone(default(rhino_range)),
            step = DisplayRows.Indexed(part.Step | part.Input.Held | part.Fields.Head, _programs.First),
            scroll = DisplayRows.Indexed(part.Scroll | part.Step | part.Input.Held, _programs.First),
            secondary = DisplayRows.Indexed(part.Secondary, Edited),
            click = DisplayRows.Indexed(part.Click, Edited),
            viewport = part.Viewport.IfNone(Guid.Empty),
            negative_y = transverse.Map(path => _programs.Index(path.NegativeY)).IfNone(0u),
            positive_y = transverse.Map(path => _programs.Index(path.PositiveY)).IfNone(0u),
            group = _programs.Index(part.Group.IfNone(part)),
            style = style,
            readout_style = readout,
            rank = part.Rank.Map(static rank => (uint)rank + 1u).IfNone(0u),
        };
    }

    private rhino_part Framed(PartFrame frame)
        => frame switch {
            PartFrame.Model { Plane: var plane } => new rhino_part { frame_kind = rhino_frame_kind.model, frame = plane, origin = DisplayPrograms.At(plane.Origin) },
            PartFrame.Sized { Plane: var plane } => new rhino_part { frame_kind = rhino_frame_kind.sized, frame = plane, origin = DisplayPrograms.At(plane.Origin) },
            PartFrame.Facing { Origin: var origin } => new rhino_part { frame_kind = rhino_frame_kind.facing, frame = Plane.WorldXY, origin = _programs.Lowered(origin) },
        };

    private rhino_input Lowered(PartInput input, uint candidate)
        => input switch {
            PartInput.Passive => new rhino_input { kind = rhino_input_kind.passive },
            PartInput.Press { Run: var run } => new rhino_input { kind = rhino_input_kind.press, edit = Edited(run) },
            PartInput.Choose { Of: var bound, Value: var value } => new rhino_input { kind = rhino_input_kind.choose, component = _programs.First(bound), choice = value },
            PartInput.Hold { Drag: var drag } => new rhino_input { kind = rhino_input_kind.hold, drag = _primitives.Drag(drag) },
            PartInput.Enclose { Members: var members } => new rhino_input {
                kind = rhino_input_kind.enclose,
                joins = _primitives.Enclosed(members),
                places = _programs.Lowered(members, member => _programs.Lowered(member.At)),
            },
            PartInput.Carry { Drop: var drop, Onto: var onto } => new rhino_input { kind = rhino_input_kind.carry, edit = Edited(drop), onto = onto, candidate_style = candidate },
        };

    // --- [CROSSING]

    public bool Shaped(DisplayList other)
        => _laid.Count == other._laid.Count
        && _programs.SameBindings(other._programs)
        && Pool.Equal(in _header, in other._header)
        && _rows.Shaped(other._rows)
        && _laid.Zip(other._laid).All(static pair => (pair.First, pair.Second) switch {
            ( { Input: PartInput.Hold } first, { Input: PartInput.Hold } second) => first.HoverKey == second.HoverKey,
            (var first, var second) => first.SharesTarget(second),
        });

    public rhino_status Add(rhino_session* session, rhino_display_callbacks callbacks, rhino_handle* list) {
        rhino_display_list rows = _rows.Header(_header, None);
        rhino_refused_row refusal = default;
        rhino_status status = HostNative.rhino_display_list_add(session, &rows, callbacks, list, &refusal);
        GC.KeepAlive(this);
        return Reported(status, refusal);
    }

    public rhino_status Revalue(rhino_session* session, rhino_handle list, DisplayList prior, bool animate)
        => Values.Span.SequenceEqual(prior.Values.Span) ? rhino_status.done
            : SetValues(session, list, Values.Span, animate ? _transition : default);

    public rhino_status Define(rhino_session* session, rhino_handle list, DisplayList prior) {
        rhino_display_list rows = _rows.Header(_header, Some(prior._rows));
        rhino_refused_row refusal = default;
        rhino_status status = HostNative.rhino_display_list_define(session, list, &rows, &refusal);
        GC.KeepAlive(this);
        return Reported(status, refusal);
    }

    private static rhino_status SetValues(rhino_session* session, rhino_handle list, ReadOnlySpan<double> values, rhino_transition transition) {
        fixed (double* data = values)
            return HostNative.rhino_display_list_values_set(session, list, 0u, data, (nuint)values.Length, transition, null);
    }

    internal rhino_status Sampled(rhino_session* session, rhino_handle list, EditSamples.Stage stage, Seq<(Key Key, Seq<double> Values)> values) {
        rhino_value_sample[] rows = values.Bind(row => row.Values.Map((value, index) => _programs.Component(row.Key, index)
            .Map(component => new rhino_value_sample { component = component, value = value })).Somes()).ToArray();
        if (rows.Length is 0 && stage is not EditSamples.Stage.Released) return rhino_status.done;
        fixed (rhino_value_sample* pinned = rows) {
            rhino_value_samples samples = new() {
                rows = pinned,
                count = (uint)rows.Length,
                kind = stage switch {
                    EditSamples.Stage.Initial => rhino_value_sample_kind.initial,
                    EditSamples.Stage.Requested => rhino_value_sample_kind.requested,
                    EditSamples.Stage.Released => rhino_value_sample_kind.released,
                },
            };
            return HostNative.rhino_display_list_values_set(session, list, 0u, null, 0, default, &samples);
        }
    }

    // --- [REFUSALS]

    private rhino_status Reported(rhino_status status, rhino_refused_row refused)
        => refused.status is rhino_status.done ? status : refused.status.ToFin(Named(refused), status).ThrowIfFail();

    private string Named(rhino_refused_row refused)
        => Owner(refused).Match(
            Some: name => $"{refused.pool} {refused.row} ({name})",
            None: () => $"{refused.pool} {refused.row}");

    private Option<string> Owner(rhino_refused_row refused)
        => refused.pool switch {
            rhino_display_pool.components or rhino_display_pool.values => Bounds
                .Find(held => refused.row >= held.First && refused.row - held.First < held.Codec.Count).Map(static held => held.Codec.Bound.Name),
            rhino_display_pool.parts => Titled((int)refused.row),
            rhino_display_pool.primitives => Holding(refused.row, static part => part.primitives),
            rhino_display_pool.readout_runs => Holding(refused.row, static part => part.readout),
            rhino_display_pool.motions => Holding(refused.row, static part => part.motions)
                || Holding(refused.row, part => Dragged(part).count is 0u ? default : _primitives.DragMotions(part.input.drag)),
            rhino_display_pool.drags => Holding(refused.row, Dragged),
            rhino_display_pool.styles => Holding(refused.row, static part => new() { first = part.style, count = 1u }),
            _ => None,
        };

    private static rhino_range Dragged(rhino_part part) => new() { first = part.input.drag, count = part.input.kind is rhino_input_kind.hold ? 1u : 0u };

    private Option<string> Holding(uint row, Func<rhino_part, rhino_range> range)
        => toSeq(_parts.Rows.ToArray()).Map((part, at) => (Range: range(part), At: at))
            .Find(held => row >= held.Range.first && row - held.Range.first < held.Range.count).Bind(held => Titled(held.At));

    private Option<string> Titled(int part)
        => toSeq(_laid).At(part)
            .Bind(static laid => laid.Tooltip | laid.Group.IfNone(laid).Input.Held.Map(static bound => bound.Name));

    public DisplayList Cleared() {
        _rows.Clear();
        _programs.Controls(default);
        _laid.Clear();
        (_header, _transition, Targets) = default;
        return this;
    }
}

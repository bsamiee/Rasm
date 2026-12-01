#include <array>
#include <cmath>
#include <concepts>
#include <cstdint>
#include <functional>
#include <memory>
#include <numeric>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <variant>
#include <vector>

#include "rhino/display/drawing.h"
#include "rhino/display/drawing.hpp"
#include "rhino/input/parameters.hpp"
#include "rhino/runtime/decoding.hpp"
#include "rhino/runtime/handles.hpp"
#include "rhino/runtime/retirement.hpp"
#include "rhino/runtime/runtime.h"
#include "rhino/runtime/status.hpp"
#include "rhino/ui/state.hpp"

namespace rasm::rhino::ui {

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct CellEdit {
    RasmRhinoHandle list;
    std::uint32_t cell;
};

struct ReadoutEdit {
    Part part;
};

using Commit = std::variant<CellEdit, ReadoutEdit>;

struct CellRow {
    std::shared_ptr<display::List> list;
    std::reference_wrapper<const RasmRhinoCell> row;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto cell_row_of(const std::shared_ptr<Overlay>& overlay, RasmRhinoHandle list, std::uint32_t cell) -> std::optional<CellRow> {
    const std::shared_ptr<display::List> found = overlay == nullptr ? nullptr : overlay->list_of(list);
    return found == nullptr || cell >= found->rows.cells.size() ? std::nullopt : std::optional{CellRow{.list = found, .row = std::cref(found->rows.cells[cell])}};
}

auto pixels_of(const ON_4fRect& rectangle) -> ON_4iRect {
    const auto pixel = [](float coordinate) { return static_cast<int>(std::lround(coordinate)); };
    return {pixel(rectangle.left), pixel(rectangle.top), pixel(rectangle.right), pixel(rectangle.bottom)};
}

auto state_of(const display::List& list, bool faulted) -> RasmRhinoStyleState {
    return faulted ? RasmRhinoStyleStateFaulted : has_flag(list.rows.presence, RasmRhinoPresenceFlagBitsDisabled) ? RasmRhinoStyleStateDisabled : RasmRhinoStyleStateIdle;
}

auto extent_of(display::List& list, const RasmRhinoCell& row, display::Clock::time_point now) -> float {
    return static_cast<float>(display::evaluate(list, display::viewless(list, now), 0U, row.extent));
}

auto size_of(const ON_2fSize& assigned, std::invocable auto natural) -> ON_2fSize {
    const auto set = [](float side) { return side >= 1.0F; };
    return set(assigned.cx) && set(assigned.cy) ? assigned : [&] {
        const ON_2fSize measured = std::invoke(natural);
        return ON_2fSize{set(assigned.cx) ? assigned.cx : measured.cx, set(assigned.cy) ? assigned.cy : measured.cy};
    }();
}

auto spans(const display::List& list, const RasmRhinoCell& row) -> bool {
    return std::ranges::none_of(list.rows.cells, [&row](const RasmRhinoCell& other) { return other.panel == row.panel && other.row == row.row && other.column != 0U; });
}

auto apply_colors(CRhinoUserInterfaceControl& control, const display::Look& look) -> void {
    control.SetTextColor(display::with_opacity(look.ink, look.opacity));
    control.SetBackgroundColor(display::with_opacity(look.fill, look.opacity));
    control.SetTextHeight(static_cast<float>(look.font_size));
}

auto ring(CRhinoDisplayPipeline& pipeline, display::List& list, std::uint32_t style, const ON_4fRect& rectangle, RasmRhinoStyleState state, display::Clock::time_point now) -> void {
    display::outline(pipeline, rectangle, display::style_look_of(list, display::evaluation_of(list, pipeline, now), style, state));
}

auto items_of(const display::List& list, std::uint32_t component) -> std::vector<ON_wString> {
    const RasmRhinoFormat& format = list.rows.formats[list.rows.components[component].format];
    return display::slice(list.rows.texts, format.items) | std::views::transform([&list](RasmRhinoRange text) { return display::text_of(list.rows, text); }) | std::ranges::to<std::vector>();
}

// --- [SERVICES] ------------------------------------------------------------------------

class Cell final : public DefinedUserInterfaceObject<CRhinoUserInterfaceLabel> {
public:
    Cell(std::weak_ptr<Overlay> overlay, RasmRhinoHandle list, std::uint32_t cell) noexcept
        : DefinedUserInterfaceObject{std::move(overlay)}, list_{list}, cell_{cell} {}

    auto targets() const -> std::vector<Target> override {
        return cell_row_of(overlay(), list_, cell_)
            .transform([this](const CellRow& found) { return std::vector{Target{.list = list_, .parts = found.row.get().parts, .cell = true}}; })
            .value_or(std::vector<Target>{});
    }

    auto port_of(const CRhinoDisplayPipeline& pipeline) const -> std::optional<ON_4iRect> override { return pixels_of(ComputedRect(&pipeline, false)); }

    auto ComputeSize() const -> ON_2fSize override {
        const display::Clock::time_point now = display::Clock::now();
        return size_of(Size(), [this, now] {
            return cell_row_of(overlay(), list_, cell_)
                .transform([now](const CellRow& found) {
                    const RasmRhinoCell& row = found.row;
                    display::List& list = *found.list;
                    const float height = extent_of(list, row, now);
                    if (row.kind != RasmRhinoCellKindRow || row.caption.count == 0U || spans(list, row)) {
                        return ON_2fSize{1.0F, height};
                    }
                    const display::Look look = display::style_look_of(list, display::viewless(list, now), row.style, RasmRhinoStyleStateIdle);
                    const RasmRhinoStyle& style = look.row;
                    const display::Run run = display::measure(display::text_of(list.rows, row.caption), list.rows.fonts[style.font], look.font_size, static_cast<double>(style.tracking), style.flags);
                    return ON_2fSize{static_cast<float>(run.max.x - run.min.x) + (2.0F * style.inset_x), height};
                })
                .value_or(ON_2fSize{0.0F, 0.0F});
        });
    }

    auto Draw(CRhinoDisplayPipeline& pipeline) -> void override {
        const std::optional<CellRow> found = cell_row_of(overlay(), list_, cell_);
        if (!found) {
            return;
        }
        const RasmRhinoCell& row = found->row;
        display::List& list = *found->list;
        const display::Clock::time_point now = display::Clock::now();
        const ON_4fRect rectangle = ComputedRect(&pipeline, false);
        const ON_4iRect port = pixels_of(rectangle);
        const auto dpi = static_cast<double>(pipeline.DpiScale());
        if (row.kind == RasmRhinoCellKindDrawn) {
            const std::array size{static_cast<double>(port.Width()) / dpi, static_cast<double>(port.Height()) / dpi};
            const bool sized = display::equal(list.values[row.component].current, size[0]) && display::equal(list.values[row.component + 1U].current, size[1]);
            if (sized || display::ease(list, row.component, size, RasmRhinoTransition{.seconds = 0.0, .x1 = 0.0, .y1 = 0.0, .x2 = 1.0, .y2 = 1.0}, now)) {
                display::Evaluation& evaluation = display::evaluation_of(list, pipeline, now);
                ON_Xform inverse = ON_Xform::TranslationTransformation(static_cast<double>(port.left), static_cast<double>(port.top), 0.0) * ON_Xform::DiagonalTransformation(dpi, dpi, 1.0);
                static_cast<void>(inverse.Invert());
                for (const std::uint32_t part : display::indices_of(row.parts)) {
                    evaluation.cell_inverses[part] = list.rows.parts[part].projection.count == 0U ? inverse : ON_Xform::IdentityTransformation;
                }
            }
        }
        DefinedUserInterfaceObject::Draw(pipeline);
        if (row.caption.count != 0U) {
            const display::Look look = display::style_look_of(list, display::evaluation_of(list, pipeline, now), row.style, state_of(list, false));
            const RasmRhinoStyle& style = look.row;
            const display::Run run =
                display::measure(display::text_of(list.rows, row.caption), list.rows.fonts[style.font], look.font_size * dpi, static_cast<double>(style.tracking) * dpi, style.flags);
            const double middle = std::midpoint(static_cast<double>(port.top), static_cast<double>(port.bottom)) - (0.5 * (run.max.y - run.min.y));
            display::write(pipeline, run, ON_2dPoint{static_cast<double>(port.left) + (static_cast<double>(style.inset_x) * dpi), middle}, 0.0, look);
        }
    }

private:
    RasmRhinoHandle list_;
    std::uint32_t cell_;
};

class Entry final : public CRhinoUserInterfaceTextBox, public Focusable {
public:
    Entry(std::weak_ptr<Overlay> overlay, Commit commit) noexcept
        : overlay_{std::move(overlay)}, commit_{commit} {}

    auto ComputeSize() const -> ON_2fSize override {
        const display::Clock::time_point now = display::Clock::now();
        return commit_.visit(Overloaded{
            [this, now](const CellEdit& edited) {
                return size_of(Size(), [this, now, &edited] {
                    return cell_row_of(overlay_.lock(), edited.list, edited.cell)
                        .transform([now](const CellRow& found) { return ON_2fSize{1.0F, extent_of(*found.list, found.row, now)}; })
                        .value_or(ON_2fSize{1.0F, 0.0F});
                });
            },
            [this](const ReadoutEdit&) { return CRhinoUserInterfaceTextBox::ComputeSize(); },
        });
    }

    auto Draw(CRhinoDisplayPipeline& pipeline) -> void override {
        const display::Clock::time_point now = display::Clock::now();
        const std::optional<std::pair<std::shared_ptr<display::List>, std::uint32_t>> styled = edit_style();
        const ON_4fRect rectangle = ComputedRect(&pipeline, false);
        if (!HasKeyboardFocus()) {
            commit_.visit(Overloaded{
                [this](const CellEdit& edited) { reflect(edited); },
                [](const ReadoutEdit&) {},
            });
        }
        if (styled) {
            display::List& list = *styled->first;
            const bool ringed = HasKeyboardFocus() && CRhinoUserInterfaceObject::KeyboardFocusReason() != FocusReason::Pointer;
            const display::Look look = display::style_look_of(list, display::evaluation_of(list, pipeline, now), styled->second, state_of(list, refused_));
            apply_colors(*this, look);
            SetBorderColor(display::with_opacity(look.stroke, look.opacity));
            SetSelectionColor(display::with_opacity(look.halo, look.opacity));
            CRhinoUserInterfaceTextBox::Draw(pipeline);
            if (ringed || refused_) {
                ring(pipeline, list, styled->second, rectangle, refused_ ? RasmRhinoStyleStateFaulted : RasmRhinoStyleStateFocused, now);
            }
        } else {
            CRhinoUserInterfaceTextBox::Draw(pipeline);
        }
    }

    auto OnKeyboardFocusChanged(bool focused) -> void override {
        CRhinoUserInterfaceTextBox::OnKeyboardFocusChanged(focused);
        if (focused) {
            SelectAll();
        }
    }

    auto OnTextChanged() -> void override {
        CRhinoUserInterfaceTextBox::OnTextChanged();
        refused_ = false;
    }

    auto OnTextCommitted() -> void override {
        CRhinoUserInterfaceTextBox::OnTextCommitted();
        const ProtectedRegion region;
        const display::Clock::time_point now = display::Clock::now();
        const std::shared_ptr<Overlay> overlay = overlay_.lock();
        CRhinoView* const view = RhinoApp().ActiveView();
        if (overlay == nullptr || view == nullptr) {
            return;
        }
        const CRhinoMouseEventArgs mouse = mouse_at(view->ActiveViewport());
        commit_.visit(Overloaded{
            [&](const CellEdit& edited) {
                if (const std::optional<CellRow> found = cell_row_of(overlay, edited.list, edited.cell)) {
                    raise(*overlay, mouse, edited.list, found->row.get().edit, Text());
                }
            },
            [&](const ReadoutEdit& typed) {
                const std::shared_ptr<display::List> list = overlay->list_of(typed.part.list);
                CRhinoDoc* const document = view->GetDocument();
                if (list == nullptr || document == nullptr) {
                    return;
                }
                const std::uint32_t component = list->rows.parts[typed.part.part].step.first;
                const RasmRhinoFormat& format = list->rows.formats[list->rows.components[component].format];
                const std::expected<double, input::Unparsed> parsed = input::parse(*list, format, Text(), *document);
                refused_ = !parsed;
                if (parsed) {
                    commit(*overlay,
                           mouse,
                           typed.part.list,
                           input::press(list,
                                        typed.part.part,
                                        view->ActiveViewport(),
                                        {.point = ON_3dPoint::Origin, .ray = {}, .pixel = {}, .snap = {}, .typed = *parsed, .pressure = {}, .at = now, .modifiers = modifiers()},
                                        document->RuntimeSerialNumber()),
                           component,
                           input::typed_value(format, *parsed),
                           now);
                    end(*overlay);
                }
            },
        });
    }

    auto OnEditCanceled() -> void override {
        CRhinoUserInterfaceTextBox::OnEditCanceled();
        const ProtectedRegion region;
        const std::shared_ptr<Overlay> overlay = overlay_.lock();
        if (overlay == nullptr) {
            return;
        }
        commit_.visit(Overloaded{
            [this, &overlay](const CellEdit& edited) {
                if (const std::optional<CellRow> found = cell_row_of(overlay, edited.list, edited.cell)) {
                    SetText(display::text_of(found->list->rows, found->row.get().text).Array());
                }
            },
            [&](const ReadoutEdit&) { end(*overlay); },
        });
        refused_ = false;
    }

    auto enter(CRhinoDoc& document, bool, FocusReason reason, display::Clock::time_point) -> bool override {
        SetKeyboardFocus(&document, reason);
        return true;
    }

private:
    auto reflect(const CellEdit& edited) -> void {
        if (const std::optional<CellRow> found = cell_row_of(overlay_.lock(), edited.list, edited.cell)) {
            const ON_wString& text = display::text_of(found->list->rows, found->row.get().text);
            if (Text() != text) {
                SetText(text.Array());
            }
            SetPlaceholderText(display::text_of(found->list->rows, found->row.get().placeholder).Array());
        }
    }

    auto edit_style() const -> std::optional<std::pair<std::shared_ptr<display::List>, std::uint32_t>> {
        const std::shared_ptr<Overlay> overlay = overlay_.lock();
        return overlay == nullptr ? std::nullopt
                                  : commit_.visit(Overloaded{
                                        [&overlay](const CellEdit& edited) {
                                            return cell_row_of(overlay, edited.list, edited.cell).transform([](const CellRow& found) { return std::pair{found.list, found.row.get().style}; });
                                        },
                                        [&overlay](const ReadoutEdit& typed) {
                                            const std::shared_ptr<display::List> list = overlay->list_of(typed.part.list);
                                            return list == nullptr ? std::nullopt : std::optional{std::pair{list, list->rows.parts[typed.part.part].readout_style}};
                                        },
                                    });
    }

    auto end(Overlay& overlay) -> void {
        if (overlay.typed.get() == this) {
            retire(*this);
            ProtectedRegion::end(std::exchange(overlay.typed, nullptr));
        }
    }

    std::weak_ptr<Overlay> overlay_;
    Commit commit_;
    bool refused_ = false;
};

class Choice final : public CRhinoUserInterfaceDropDown, public Focusable {
public:
    Choice(std::weak_ptr<Overlay> overlay, RasmRhinoHandle list, std::uint32_t cell) noexcept
        : overlay_{std::move(overlay)}, list_{list}, cell_{cell} {}

    auto ComputeSize() const -> ON_2fSize override {
        const display::Clock::time_point now = display::Clock::now();
        return size_of(Size(), [this, now] {
            return cell_row_of(overlay_.lock(), list_, cell_)
                .transform([now](const CellRow& found) { return ON_2fSize{1.0F, extent_of(*found.list, found.row, now)}; })
                .value_or(ON_2fSize{1.0F, 0.0F});
        });
    }

    auto Draw(CRhinoDisplayPipeline& pipeline) -> void override {
        const display::Clock::time_point now = display::Clock::now();
        const std::optional<CellRow> found = cell_row_of(overlay_.lock(), list_, cell_);
        if (!found) {
            CRhinoUserInterfaceDropDown::Draw(pipeline);
            return;
        }
        display::List& list = *found->list;
        const RasmRhinoCell& row = found->row;
        const std::vector<ON_wString> items = items_of(list, row.component);
        const bool listed = std::cmp_equal(items.size(), ItemCount())
                            && std::ranges::all_of(std::views::zip(std::views::iota(0), items), [this](const auto& item) { return Item(std::get<0>(item)) == std::get<1>(item); });
        if (!listed) {
            RemoveAllItems();
            for (const ON_wString& item : items) {
                static_cast<void>(AddItem(item.Array()));
            }
        }
        if (row.placeholder.count != 0U && PlaceholderText() != display::text_of(list.rows, row.placeholder)) {
            SetPlaceholderText(display::text_of(list.rows, row.placeholder).Array());
        }
        const int chosen = static_cast<int>(std::lround(list.values[row.component].current));
        if (!IsListOpen() && chosen != SelectedIndex()) {
            choosing_ = true;
            SetSelectedIndex(chosen);
            choosing_ = false;
        }
        const display::Look look = display::style_look_of(list, display::evaluation_of(list, pipeline, now), row.style, state_of(list, false));
        apply_colors(*this, look);
        CRhinoUserInterfaceDropDown::Draw(pipeline);
        if (HasKeyboardFocus() && CRhinoUserInterfaceObject::KeyboardFocusReason() != FocusReason::Pointer) {
            ring(pipeline, list, row.style, ComputedRect(&pipeline, false), RasmRhinoStyleStateFocused, now);
        }
    }

    auto OnSelectionChanged() -> void override {
        CRhinoUserInterfaceDropDown::OnSelectionChanged();
        const ProtectedRegion region;
        const display::Clock::time_point now = display::Clock::now();
        const std::shared_ptr<Overlay> overlay = overlay_.lock();
        const std::optional<CellRow> found = cell_row_of(overlay, list_, cell_);
        const CRhinoView* const view = RhinoApp().ActiveView();
        const CRhinoDoc* const document = view == nullptr ? nullptr : view->GetDocument();
        if (choosing_ || overlay == nullptr || !found || document == nullptr || SelectedIndex() < 0) {
            return;
        }
        const std::uint32_t component = found->row.get().component;
        commit(*overlay,
               mouse_at(view->ActiveViewport()),
               list_,
               input::press(found->list, std::span{&component, 1U}, document->RuntimeSerialNumber()),
               component,
               static_cast<double>(SelectedIndex()),
               now);
    }

    auto enter(CRhinoDoc& document, bool, FocusReason reason, display::Clock::time_point) -> bool override {
        SetKeyboardFocus(&document, reason);
        return true;
    }

private:
    std::weak_ptr<Overlay> overlay_;
    RasmRhinoHandle list_;
    std::uint32_t cell_;
    bool choosing_ = false;
};

}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto cell_of(const std::shared_ptr<Overlay>& overlay, RasmRhinoHandle list, std::uint32_t cell) -> Child {
    const std::shared_ptr<display::List> found = overlay->list_of(list);
    const RasmRhinoCellKind kind = found == nullptr || cell >= found->rows.cells.size() ? RasmRhinoCellKindRow : found->rows.cells[cell].kind;
    const auto child = [](auto made) {
        Focusable& focusable = *made;
        return Child{.control = std::move(made), .focusable = std::ref(focusable)};
    };
    switch (kind) {
    case RasmRhinoCellKindRow:
    case RasmRhinoCellKindDrawn:
        return child(std::make_shared<Cell>(overlay, list, cell));
    case RasmRhinoCellKindEntry:
        return child(std::make_shared<Entry>(overlay, CellEdit{.list = list, .cell = cell}));
    case RasmRhinoCellKindList:
        return child(std::make_shared<Choice>(overlay, list, cell));
    }
    unreachable_enumerator();
}

auto typed_entry_of(const std::shared_ptr<Overlay>& overlay, Part part, const ON_3dPoint& at, const ON_wString& reading) -> std::shared_ptr<CRhinoUserInterfaceTextBox> {
    const std::shared_ptr<Entry> entry = std::make_shared<Entry>(overlay, ReadoutEdit{.part = part});
    entry->SetTrackingPoint(at);
    entry->SetText(reading.Array());
    entry->SelectAll();
    return entry;
}

}

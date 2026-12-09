#include <magic_enum/magic_enum_flags.hpp>

#include <array>
#include <cmath>
#include <concepts>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <numeric>
#include <optional>
#include <ranges>
#include <utility>
#include <variant>
#include <vector>

#include "rhino/display/lists.h"
#include "rhino/display/lists.hpp"
#include "rhino/runtime/decoding.hpp"
#include "rhino/runtime/handles.hpp"
#include "rhino/runtime/main_thread.hpp"
#include "rhino/runtime/runtime.h"
#include "rhino/runtime/status.hpp"
#include "rhino/ui/state.hpp"

namespace rasm::rhino::ui {

// --- [TYPES] ---------------------------------------------------------------------------

Focusable::~Focusable() = default;

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Cell_edit {
    rasm_rhino_handle list;
    std::uint32_t cell;
};

struct Readout_edit {
    Part part;
};

using Commit = std::variant<Cell_edit, Readout_edit>;

struct Cell_row {
    std::shared_ptr<display::List> list;
    std::reference_wrapper<const rasm_rhino_cell> row;
};

struct Edit_style {
    std::shared_ptr<display::List> list;
    std::uint32_t style;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto cell_row_of(const std::shared_ptr<Overlay>& overlay, rasm_rhino_handle list, std::uint32_t cell) -> std::optional<Cell_row> {
    const std::shared_ptr<display::List> found = overlay == nullptr ? nullptr : overlay->list_of(list);
    return found == nullptr || cell >= found->rows.cells.size() ? std::nullopt : std::optional{Cell_row{.list = found, .row = std::cref(found->rows.cells[cell])}};
}

auto state_of(const display::List& list, bool faulted) -> rasm_rhino_style_state {
    return faulted                                                                               ? rasm_rhino_style_state_faulted
           : magic_enum::enum_flags_test(list.rows.presence, rasm_rhino_presence_flags_disabled) ? rasm_rhino_style_state_disabled
                                                                                                 : rasm_rhino_style_state_idle;
}

auto extent_of(display::List& list, const rasm_rhino_cell& row, display::Clock::time_point now) -> float {
    return static_cast<float>(evaluate(display::Reader{list, display::viewless(list, now), 0U}, row.extent));
}

auto size_of(const ON_2fSize& assigned, std::invocable auto natural) -> ON_2fSize {
    const auto set = [](float side) { return side >= 1.0F; };
    return set(assigned.cx) && set(assigned.cy) ? assigned : [&] {
        const ON_2fSize measured = std::invoke(natural);
        return ON_2fSize{set(assigned.cx) ? assigned.cx : measured.cx, set(assigned.cy) ? assigned.cy : measured.cy};
    }();
}

auto field_size_of(const ON_2fSize& assigned, const std::weak_ptr<Overlay>& overlay, rasm_rhino_handle list, std::uint32_t cell, display::Clock::time_point now) -> ON_2fSize {
    return size_of(assigned, [&] {
        return cell_row_of(overlay.lock(), list, cell).transform([now](const Cell_row& found) { return ON_2fSize{1.0F, extent_of(*found.list, found.row, now)}; }).value_or(ON_2fSize{1.0F, 0.0F});
    });
}

auto apply_colors(CRhinoUserInterfaceControl& control, const display::Look& look) -> void {
    control.SetTextColor(display::with_opacity(look.ink, look.opacity));
    control.SetBackgroundColor(display::with_opacity(look.fill, look.opacity));
    control.SetTextHeight(static_cast<float>(look.font_size));
}

auto ring(const CRhinoUserInterfaceControl& control, CRhinoDisplayPipeline& pipeline, display::List& list, std::uint32_t style, bool refused, display::Clock::time_point now) -> void {
    if (refused || (control.HasKeyboardFocus() && CRhinoUserInterfaceObject::KeyboardFocusReason() != CRhinoUserInterfaceObject::FocusReason::Pointer)) {
        display::outline(pipeline,
                         control.ComputedRect(&pipeline, false),
                         display::style_look_of(list, display::evaluation_of(list, pipeline, now), style, refused ? rasm_rhino_style_state_faulted : rasm_rhino_style_state_focused));
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

template <std::derived_from<CRhinoUserInterfaceControl> Control>
class Focusable_control : public Control, public Focusable {
public:
    auto enter(CRhinoDoc& document, bool, display::Clock::time_point) -> bool override {
        this->SetKeyboardFocus(&document, CRhinoUserInterfaceObject::FocusReason::Navigation);
        return true;
    }
};

class Cell final : public Defined_user_interface_object<CRhinoUserInterfaceLabel> {
public:
    Cell(std::weak_ptr<Overlay> overlay, rasm_rhino_handle list, std::uint32_t cell) noexcept
        : Defined_user_interface_object{std::move(overlay)}, list_{list}, cell_{cell} {}

    auto targets() const -> std::vector<Target> override {
        return cell_row_of(overlay(), list_, cell_)
            .transform([this](const Cell_row& found) { return std::vector{Target{.list = list_, .parts = found.row.get().parts, .cell = true}}; })
            .value_or(std::vector<Target>{});
    }

    auto port_of(const CRhinoDisplayPipeline& pipeline) const -> std::optional<ON_4iRect> override { return display::pixels_of(ComputedRect(&pipeline, false)); }

    auto ComputeSize() const -> ON_2fSize override {
        const display::Clock::time_point now = display::Clock::now();
        return size_of(Size(), [this, now] {
            return cell_row_of(overlay(), list_, cell_)
                .transform([now](const Cell_row& found) {
                    const rasm_rhino_cell& row = found.row;
                    display::List& list = *found.list;
                    const float height = extent_of(list, row, now);
                    if (row.kind != rasm_rhino_cell_kind_row || row.caption.count == 0U
                        || std::ranges::none_of(list.rows.cells, [&row](const rasm_rhino_cell& other) { return other.panel == row.panel && other.row == row.row && other.column != 0U; })) {
                        return ON_2fSize{1.0F, height};
                    }
                    const display::Look look = display::style_look_of(list, display::viewless(list, now), row.style, rasm_rhino_style_state_idle);
                    const rasm_rhino_style& style = look.row;
                    const display::Run run = display::measure(display::text_of(list.rows, row.caption), list.rows.fonts[style.font], look.font_size, style.tracking, style.flags);
                    return ON_2fSize{static_cast<float>(run.max.x - run.min.x + (2.0 * style.inset.x)), height};
                })
                .value_or(ON_2fSize{0.0F, 0.0F});
        });
    }

    auto Draw(CRhinoDisplayPipeline& pipeline) -> void override {
        const std::optional<Cell_row> found = cell_row_of(overlay(), list_, cell_);
        if (!found) {
            return;
        }
        const rasm_rhino_cell& row = found->row;
        display::List& list = *found->list;
        const display::Clock::time_point now = display::Clock::now();
        const ON_4iRect port = display::pixels_of(ComputedRect(&pipeline, false));
        const double dpi = display::dpi_of(pipeline);
        if (row.kind == rasm_rhino_cell_kind_drawn) {
            const std::array size{port.Width() / dpi, port.Height() / dpi};
            if ((display::equal(list.values[row.component].current, size[0]) && display::equal(list.values[row.component + 1U].current, size[1]))
                || display::ease(list, row.component, size, rasm_rhino_transition{}, now)) {
                display::Evaluation& evaluation = display::evaluation_of(list, pipeline, now);
                const ON_Xform inverse = (ON_Xform::TranslationTransformation(port.left, port.top, 0.0) * ON_Xform::DiagonalTransformation(dpi, dpi, 1.0)).Inverse();
                for (const std::uint32_t part : display::indices_of(row.parts)) {
                    evaluation.cell_inverses[part] = list.rows.parts[part].projection.count == 0U ? inverse : ON_Xform::IdentityTransformation;
                }
            }
        }
        Defined_user_interface_object::Draw(pipeline);
        if (row.caption.count != 0U) {
            const display::Look look = display::style_look_of(list, display::evaluation_of(list, pipeline, now), row.style, state_of(list, false));
            const rasm_rhino_style& style = look.row;
            const display::Run run = display::measure(display::text_of(list.rows, row.caption), list.rows.fonts[style.font], look.font_size * dpi, style.tracking * dpi, style.flags);
            display::write(pipeline, run, ON_2dPoint{port.left + (style.inset.x * dpi), (0.5 * (port.top + port.bottom)) + std::midpoint(run.min.y, run.max.y)}, 0.0, look);
        }
    }

private:
    rasm_rhino_handle list_;
    std::uint32_t cell_;
};

class Entry final : public Focusable_control<CRhinoUserInterfaceTextBox> {
public:
    Entry(std::weak_ptr<Overlay> overlay, Commit commit) noexcept
        : overlay_{std::move(overlay)}, commit_{commit} {}

    auto ComputeSize() const -> ON_2fSize override {
        const display::Clock::time_point now = display::Clock::now();
        return commit_.visit(Overloaded{
            [this, now](const Cell_edit& edited) { return field_size_of(Size(), overlay_, edited.list, edited.cell, now); },
            [this](const Readout_edit&) { return CRhinoUserInterfaceTextBox::ComputeSize(); },
        });
    }

    auto Draw(CRhinoDisplayPipeline& pipeline) -> void override {
        const display::Clock::time_point now = display::Clock::now();
        const std::shared_ptr<Overlay> overlay = overlay_.lock();
        const std::optional<Edit_style> styled = commit_.visit(Overloaded{
            [this, &overlay](const Cell_edit& edited) {
                const std::optional<Cell_row> found = cell_row_of(overlay, edited.list, edited.cell);
                if (found && !HasKeyboardFocus()) {
                    const ON_wString& text = display::text_of(found->list->rows, found->row.get().text);
                    if (Text() != text) {
                        SetText(text.Array());
                    }
                    SetPlaceholderText(display::text_of(found->list->rows, found->row.get().placeholder).Array());
                }
                return found.transform([](const Cell_row& held) { return Edit_style{.list = held.list, .style = held.row.get().style}; });
            },
            [&overlay](const Readout_edit& typed) {
                const std::shared_ptr<display::List> list = overlay == nullptr ? nullptr : overlay->list_of(typed.part.list);
                return list == nullptr ? std::nullopt : std::optional{Edit_style{.list = list, .style = list->rows.parts[typed.part.part].readout_style}};
            },
        });
        if (styled) {
            display::List& list = *styled->list;
            const display::Look look = display::style_look_of(list, display::evaluation_of(list, pipeline, now), styled->style, state_of(list, refused_));
            apply_colors(*this, look);
            SetBorderColor(display::with_opacity(look.stroke, look.opacity));
            SetSelectionColor(display::with_opacity(look.halo, look.opacity));
        }
        CRhinoUserInterfaceTextBox::Draw(pipeline);
        if (styled) {
            ring(*this, pipeline, *styled->list, styled->style, refused_, now);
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
        const Protected_region region;
        const display::Clock::time_point now = display::Clock::now();
        const std::shared_ptr<Overlay> overlay = overlay_.lock();
        CRhinoView* const view = RhinoApp().ActiveView();
        if (overlay == nullptr || view == nullptr) {
            return;
        }
        const CRhinoMouseEventArgs mouse = mouse_at(view->ActiveViewport());
        commit_.visit(Overloaded{
            [&](const Cell_edit& edited) {
                if (const std::optional<Cell_row> found = cell_row_of(overlay, edited.list, edited.cell)) {
                    raise(*overlay, mouse, edited.list, found->row.get().edit, Text(), now);
                }
            },
            [&](const Readout_edit& typed) {
                const std::shared_ptr<display::List> list = overlay->list_of(typed.part.list);
                CRhinoDoc* const document = view->GetDocument();
                if (list == nullptr || document == nullptr) {
                    return;
                }
                const std::uint32_t component = list->rows.parts[typed.part.part].step.first;
                const rasm_rhino_format& format = list->rows.formats[list->rows.components[component].format];
                const std::expected<double, display::Parse_error> parsed = display::parse(*list, format, Text(), *document);
                refused_ = !parsed;
                if (parsed) {
                    commit(*overlay, mouse, typed.part.list, typed.part.part, component, display::typed_value(format, *parsed), now);
                    end(*overlay);
                }
            },
        });
    }

    auto OnEditCanceled() -> void override {
        CRhinoUserInterfaceTextBox::OnEditCanceled();
        const Protected_region region;
        const std::shared_ptr<Overlay> overlay = overlay_.lock();
        if (overlay == nullptr) {
            return;
        }
        commit_.visit(Overloaded{
            [this, &overlay](const Cell_edit& edited) {
                if (const std::optional<Cell_row> found = cell_row_of(overlay, edited.list, edited.cell)) {
                    SetText(display::text_of(found->list->rows, found->row.get().text).Array());
                }
            },
            [&](const Readout_edit&) { end(*overlay); },
        });
        refused_ = false;
    }

private:
    auto end(Overlay& overlay) -> void {
        if (overlay.typed.get() == this) {
            retire(*this);
            Protected_region::end(std::exchange(overlay.typed, nullptr));
        }
    }

    std::weak_ptr<Overlay> overlay_;
    Commit commit_;
    bool refused_{};
};

class Choice final : public Focusable_control<CRhinoUserInterfaceDropDown> {
public:
    Choice(std::weak_ptr<Overlay> overlay, rasm_rhino_handle list, std::uint32_t cell) noexcept
        : overlay_{std::move(overlay)}, list_{list}, cell_{cell} {}

    auto ComputeSize() const -> ON_2fSize override { return field_size_of(Size(), overlay_, list_, cell_, display::Clock::now()); }

    auto Draw(CRhinoDisplayPipeline& pipeline) -> void override {
        const display::Clock::time_point now = display::Clock::now();
        const std::optional<Cell_row> found = cell_row_of(overlay_.lock(), list_, cell_);
        if (!found) {
            CRhinoUserInterfaceDropDown::Draw(pipeline);
            return;
        }
        display::List& list = *found->list;
        const rasm_rhino_cell& row = found->row;
        const auto items = display::slice(list.rows.texts, list.rows.formats[list.rows.components[row.component].format].items)
                           | std::views::transform([&list](rasm_rhino_range text) -> const ON_wString& { return display::text_of(list.rows, text); });
        if (!std::ranges::equal(items, std::views::indices(ItemCount()) | std::views::transform([this](int index) { return Item(index); }))) {
            RemoveAllItems();
            for (const ON_wString& item : items) {
                AddItem(item.Array());
            }
        }
        if (row.placeholder.count != 0U && PlaceholderText() != display::text_of(list.rows, row.placeholder)) {
            SetPlaceholderText(display::text_of(list.rows, row.placeholder).Array());
        }
        const auto chosen = static_cast<int>(std::lround(list.values[row.component].current));
        if (!IsListOpen() && chosen != SelectedIndex()) {
            SetSelectedIndex(chosen);
        }
        apply_colors(*this, display::style_look_of(list, display::evaluation_of(list, pipeline, now), row.style, state_of(list, false)));
        CRhinoUserInterfaceDropDown::Draw(pipeline);
        ring(*this, pipeline, list, row.style, false, now);
    }

    auto OnSelectionChanged() -> void override {
        CRhinoUserInterfaceDropDown::OnSelectionChanged();
        const Protected_region region;
        const std::shared_ptr<Overlay> overlay = overlay_.lock();
        const std::optional<Cell_row> found = cell_row_of(overlay, list_, cell_);
        const CRhinoView* const view = RhinoApp().ActiveView();
        if (overlay == nullptr || !found || view == nullptr || SelectedIndex() < 0) {
            return;
        }
        commit(*overlay, mouse_at(view->ActiveViewport()), list_, std::nullopt, found->row.get().component, SelectedIndex(), display::Clock::now());
    }

private:
    std::weak_ptr<Overlay> overlay_;
    rasm_rhino_handle list_;
    std::uint32_t cell_;
};

}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto cell_of(const std::shared_ptr<Overlay>& overlay, rasm_rhino_handle list, std::uint32_t cell, rasm_rhino_cell_kind kind) -> Child {
    const auto child = [](const auto& made) { return Child{.control = made, .focusable = *made}; };
    switch (kind) {
    case rasm_rhino_cell_kind_row:
    case rasm_rhino_cell_kind_drawn:
        return child(std::make_shared<Cell>(overlay, list, cell));
    case rasm_rhino_cell_kind_entry:
        return child(std::make_shared<Entry>(overlay, Cell_edit{.list = list, .cell = cell}));
    case rasm_rhino_cell_kind_list:
        return child(std::make_shared<Choice>(overlay, list, cell));
    }
    unreachable_enumerator();
}

auto typed_entry_of(const std::shared_ptr<Overlay>& overlay, Part part, const ON_3dPoint& at, const ON_wString& readout) -> std::shared_ptr<CRhinoUserInterfaceTextBox> {
    const std::shared_ptr<Entry> entry = std::make_shared<Entry>(overlay, Readout_edit{.part = part});
    entry->SetTrackingPoint(at);
    entry->SetText(readout.Array());
    return entry;
}

}

#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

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
#include <span>
#include <utility>
#include <variant>
#include <vector>

#include "rhino/display/lists.h"
#include "rhino/display/lists.hpp"
#include "rhino/runtime/boundary.hpp"
#include "rhino/runtime/decoding.hpp"
#include "rhino/runtime/handles.hpp"
#include "rhino/runtime/main_thread.hpp"
#include "rhino/runtime/runtime.h"
#include "rhino/runtime/status.hpp"
#include "rhino/ui/state.hpp"

namespace rasm::rhino::ui {

// --- [TYPES] ---------------------------------------------------------------------------

Focusable::~Focusable() = default;

Typed_entry::~Typed_entry() = default;

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Cell {
    rasm_rhino_handle list;
    std::uint32_t cell;
};

using Commit = std::variant<Cell, Part>;

struct Cell_row {
    std::shared_ptr<display::List> list;
    std::reference_wrapper<const rasm_rhino_cell> row;
};

struct Field_style {
    std::shared_ptr<display::List> list;
    std::uint32_t style;
    bool refused{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto cell_row_of(const std::shared_ptr<Overlay>& overlay, Cell cell) -> std::optional<Cell_row> {
    const std::shared_ptr<display::List> found = overlay == nullptr ? nullptr : overlay->list_of(cell.list);
    return found == nullptr || cell.cell >= found->rows.cells.size() ? std::nullopt : std::optional{Cell_row{.list = found, .row = std::cref(found->rows.cells[cell.cell])}};
}

auto part_row_of(const std::shared_ptr<Overlay>& overlay, Part part) -> std::shared_ptr<display::List> {
    const std::shared_ptr<display::List> found = overlay == nullptr ? nullptr : overlay->list_of(part.list);
    return found != nullptr && part.part < found->rows.parts.size() && found->rows.parts[part.part].step.count != 0U ? found : nullptr;
}

auto state_of(const display::List& list, bool faulted) -> rasm_rhino_style_state {
    return faulted                                                                               ? rasm_rhino_style_state_faulted
           : magic_enum::enum_flags_test(list.rows.presence, rasm_rhino_presence_flags_disabled) ? rasm_rhino_style_state_disabled
                                                                                                 : rasm_rhino_style_state_idle;
}

auto size_of(const ON_2fSize& assigned, const std::shared_ptr<Overlay>& overlay, Cell cell, display::Clock::time_point now) -> ON_2fSize {
    const auto set = [](float side) { return side >= 1.0F; };
    const auto natural = [now](const Cell_row& found) {
        const rasm_rhino_cell& row = found.row;
        display::List& list = *found.list;
        display::Evaluation& evaluation = display::viewless(list, now);
        const auto height = static_cast<float>(evaluate(display::Reader{list, evaluation, 0U}, row.extent));
        if (row.kind != rasm_rhino_cell_kind_row || row.caption.count == 0U
            || std::ranges::none_of(list.rows.cells, [&row](const rasm_rhino_cell& other) { return other.panel == row.panel && other.row == row.row && other.column != 0U; })) {
            return ON_2fSize{1.0F, height};
        }
        const display::Look look = display::style_look_of(list, evaluation, row.style, rasm_rhino_style_state_idle);
        const rasm_rhino_style& style = look.row;
        const display::Run run = display::measure(display::text_of(list.rows, row.caption), list.rows, style, look.font_size, 1.0);
        return ON_2fSize{static_cast<float>(run.max.x - run.min.x + (2.0 * style.inset.x)), height};
    };
    if (set(assigned.cx) && set(assigned.cy)) {
        return assigned;
    }
    const ON_2fSize measured = cell_row_of(overlay, cell).transform(natural).value_or(ON_2fSize{1.0F, 0.0F});
    return ON_2fSize{set(assigned.cx) ? assigned.cx : measured.cx, set(assigned.cy) ? assigned.cy : measured.cy};
}

// --- [SERVICES] ------------------------------------------------------------------------

template <std::derived_from<CRhinoUserInterfaceControl> Control>
class Field : public Control, public Focusable {
public:
    auto Draw(CRhinoDisplayPipeline& pipeline) -> void override {
        const display::Clock::time_point now = display::Clock::now();
        contain([&] { draw_field(pipeline, now); });
    }

    auto enter(CRhinoDoc& document, bool, display::Clock::time_point) -> bool override {
        return contain(false, [&] {
            this->SetKeyboardFocus(&document, CRhinoUserInterfaceObject::FocusReason::Navigation);
            return true;
        });
    }

    auto take_keyboard_focus(CRhinoDoc& document, CRhinoUserInterfaceObject::FocusReason reason) -> void override { this->SetKeyboardFocus(&document, reason); }

    auto capture_mouse(CRhinoDoc& document) -> void override { this->SetMouseCapture(&document); }

    auto release_keyboard_focus(CRhinoDoc& document) -> void override { this->ReleaseKeyboardFocus(&document); }

private:
    auto draw_field(CRhinoDisplayPipeline& pipeline, display::Clock::time_point now) -> void {
        const std::optional<Field_style> styled = refresh();
        if (styled) {
            display::List& list = *styled->list;
            const display::Look look = display::style_look_of(list, display::evaluation_of(list, pipeline, now), styled->style, state_of(list, styled->refused));
            this->SetTextColor(display::with_opacity(look.ink, look.opacity));
            this->SetBackgroundColor(display::with_opacity(look.fill, look.opacity));
            this->SetTextHeight(static_cast<float>(look.font_size));
            if constexpr (requires {
                              this->SetBorderColor(look.stroke);
                              this->SetSelectionColor(look.halo);
                          }) {
                this->SetBorderColor(display::with_opacity(look.stroke, look.opacity));
                this->SetSelectionColor(display::with_opacity(look.halo, look.opacity));
            }
        }
        Control::Draw(pipeline);
        if (styled && (styled->refused || (this->HasKeyboardFocus() && CRhinoUserInterfaceObject::KeyboardFocusReason() != CRhinoUserInterfaceObject::FocusReason::Pointer))) {
            display::List& list = *styled->list;
            const display::Look look =
                display::style_look_of(list, display::evaluation_of(list, pipeline, now), styled->style, styled->refused ? rasm_rhino_style_state_faulted : rasm_rhino_style_state_focused);
            display::outline(pipeline, this->ComputedRect(&pipeline, false), look);
        }
    }

    virtual auto refresh() -> std::optional<Field_style> = 0;
};

class Label final : public Defined_user_interface_object<CRhinoUserInterfaceLabel> {
public:
    Label(std::weak_ptr<Overlay> overlay, Cell cell) noexcept
        : Defined_user_interface_object{std::move(overlay)}, cell_{cell} {}

    auto targets() const -> std::vector<Target> override {
        return contain(std::vector<Target>{}, [&] {
            return cell_row_of(overlay(), cell_)
                .transform([this](const Cell_row& found) { return std::vector{Target{.list = cell_.list, .parts = found.row.get().parts, .cell = true}}; })
                .value_or(std::vector<Target>{});
        });
    }

    auto port_of(const CRhinoDisplayPipeline& pipeline) const -> std::optional<ON_4iRect> override {
        return contain(std::optional<ON_4iRect>{}, [&] -> std::optional<ON_4iRect> { return display::pixels_of(ComputedRect(&pipeline, false)); });
    }

    auto ComputeSize() const -> ON_2fSize override {
        const display::Clock::time_point now = display::Clock::now();
        return contain([this] { return Size(); }, [&] { return size_of(Size(), overlay(), cell_, now); });
    }

    auto Draw(CRhinoDisplayPipeline& pipeline) -> void override {
        const display::Clock::time_point now = display::Clock::now();
        contain([&] {
            const std::optional<Cell_row> found = cell_row_of(overlay(), cell_);
            if (!found) {
                return;
            }
            const rasm_rhino_cell& row = found->row;
            display::List& list = *found->list;
            const ON_4iRect port = display::pixels_of(ComputedRect(&pipeline, false));
            const double dpi = display::dpi_of(pipeline);
            const std::array size{port.Width() / dpi, port.Height() / dpi};
            if (row.kind != rasm_rhino_cell_kind_drawn || display::ease(list, row.component, size, rasm_rhino_transition{}, now)) {
                Defined_user_interface_object::Draw(pipeline);
            }
            if (row.caption.count != 0U) {
                const display::Look look = display::style_look_of(list, display::evaluation_of(list, pipeline, now), row.style, state_of(list, false));
                const rasm_rhino_style& style = look.row;
                const display::Run run = display::measure(display::text_of(list.rows, row.caption), list.rows, style, look.font_size, dpi);
                display::write(pipeline, run, ON_2dPoint{port.left + (style.inset.x * dpi), (0.5 * (port.top + port.bottom)) + std::midpoint(run.min.y, run.max.y)}, 0.0, look);
            }
        });
    }

private:
    Cell cell_;
};

class Entry final : public Field<Typed_entry> {
public:
    Entry(std::weak_ptr<Overlay> overlay, Commit commit) noexcept
        : overlay_{std::move(overlay)}, commit_{commit} {}

    auto ComputeSize() const -> ON_2fSize override {
        const display::Clock::time_point now = display::Clock::now();
        return contain([this] { return Size(); },
                       [&] {
                           return commit_.visit(Overloaded{
                               [this, now](const Cell& cell) { return size_of(Size(), overlay_.lock(), cell, now); },
                               [this](const Part&) { return Typed_entry::ComputeSize(); },
                           });
                       });
    }

    auto OnKeyboardFocusChanged(bool focused) -> void override {
        contain([&] {
            Typed_entry::OnKeyboardFocusChanged(focused);
            if (focused) {
                SelectAll();
            }
        });
    }

    auto OnTextChanged() -> void override {
        contain([&] {
            Typed_entry::OnTextChanged();
            refused_ = false;
        });
    }

    auto OnTextCommitted() -> void override {
        const display::Clock::time_point now = display::Clock::now();
        contain([&] { commit_entry(now); });
    }

    auto OnEditCanceled() -> void override {
        contain([&] {
            Typed_entry::OnEditCanceled();
            const Protected_region region;
            if (const std::shared_ptr<Overlay> overlay = overlay_.lock()) {
                end(*overlay);
            }
            refused_ = false;
        });
    }

private:
    auto commit_entry(display::Clock::time_point now) -> void {
        Typed_entry::OnTextCommitted();
        const Protected_region region;
        const std::shared_ptr<Overlay> overlay = overlay_.lock();
        const std::optional<CRhinoMouseEventArgs> mouse = mouse_at();
        if (overlay == nullptr || !mouse) {
            return;
        }
        overlay->last_at = now;
        commit_.visit(Overloaded{
            [&](const Cell& cell) {
                if (const std::optional<Cell_row> found = cell_row_of(overlay, cell)) {
                    raise(*overlay, *mouse, cell.list, found->row.get().edit, Text(), now);
                }
            },
            [&](const Part& part) {
                const std::shared_ptr<display::List> list = part_row_of(overlay, part);
                const CRhinoDoc* const document = mouse->Document();
                if (list == nullptr || document == nullptr) {
                    end(*overlay);
                    return;
                }
                const std::uint32_t component = list->rows.parts[part.part].step.first;
                const rasm_rhino_format& format = list->rows.formats[list->rows.components[component].format];
                const std::expected<double, display::Parse_error> parsed = display::parse(*list, format, Text(), *document);
                refused_ = !parsed;
                if (parsed) {
                    commit(*overlay, *mouse, part.list, part.part, component, *parsed, now);
                    end(*overlay);
                }
            },
        });
    }

    auto refresh() -> std::optional<Field_style> override {
        const std::shared_ptr<Overlay> overlay = overlay_.lock();
        return commit_.visit(Overloaded{
            [this, &overlay](const Cell& cell) {
                const std::optional<Cell_row> found = cell_row_of(overlay, cell);
                if (found && !HasKeyboardFocus()) {
                    const ON_wString& text = display::text_of(found->list->rows, found->row.get().text);
                    if (Text() != text) {
                        SetText(text.Array());
                    }
                    SetPlaceholderText(display::text_of(found->list->rows, found->row.get().placeholder).Array());
                }
                return found.transform([](const Cell_row& held) { return Field_style{.list = held.list, .style = held.row.get().style}; });
            },
            [this, &overlay](const Part& part) {
                const std::shared_ptr<display::List> list = part_row_of(overlay, part);
                return list == nullptr ? std::nullopt : std::optional{Field_style{.list = list, .style = list->rows.parts[part.part].readout_style, .refused = refused_}};
            },
        });
    }

    auto end(Overlay& overlay) noexcept -> void {
        if (overlay.typed.get() == this) {
            retire(*this);
            Protected_region::end(std::exchange(overlay.typed, nullptr));
        }
    }

    std::weak_ptr<Overlay> overlay_;
    Commit commit_;
    bool refused_{};
};

class Choice final : public Field<CRhinoUserInterfaceDropDown> {
public:
    Choice(std::weak_ptr<Overlay> overlay, Cell cell) noexcept
        : overlay_{std::move(overlay)}, cell_{cell} {}

    auto ComputeSize() const -> ON_2fSize override {
        const display::Clock::time_point now = display::Clock::now();
        return contain([this] { return Size(); }, [&] { return size_of(Size(), overlay_.lock(), cell_, now); });
    }

    auto OnSelectionChanged() -> void override {
        const display::Clock::time_point now = display::Clock::now();
        contain([&] {
            CRhinoUserInterfaceDropDown::OnSelectionChanged();
            const Protected_region region;
            const std::shared_ptr<Overlay> overlay = overlay_.lock();
            const std::optional<Cell_row> found = cell_row_of(overlay, cell_);
            const std::optional<CRhinoMouseEventArgs> mouse = mouse_at();
            if (overlay == nullptr || !found || !mouse || SelectedIndex() < 0) {
                return;
            }
            overlay->last_at = now;
            commit(*overlay, *mouse, cell_.list, std::nullopt, found->row.get().component, SelectedIndex(), now);
        });
    }

private:
    auto refresh() -> std::optional<Field_style> override {
        const std::optional<Cell_row> found = cell_row_of(overlay_.lock(), cell_);
        if (!found) {
            return std::nullopt;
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
        if (PlaceholderText() != display::text_of(list.rows, row.placeholder)) {
            SetPlaceholderText(display::text_of(list.rows, row.placeholder).Array());
        }
        const auto chosen = static_cast<int>(std::lround(list.values[row.component].current));
        if (!IsListOpen() && chosen != SelectedIndex()) {
            SetSelectedIndex(chosen);
        }
        return Field_style{.list = found->list, .style = row.style};
    }

    std::weak_ptr<Overlay> overlay_;
    Cell cell_;
};

}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto cell_of(const std::shared_ptr<Overlay>& overlay, rasm_rhino_handle list, std::uint32_t cell, rasm_rhino_cell_kind kind) -> Child {
    const auto child = [](const auto& made) { return Child{.control = made, .focusable = *made}; };
    switch (kind) {
    case rasm_rhino_cell_kind_row:
    case rasm_rhino_cell_kind_drawn:
        return child(std::make_shared<Label>(overlay, Cell{.list = list, .cell = cell}));
    case rasm_rhino_cell_kind_entry:
        return child(std::make_shared<Entry>(overlay, Cell{.list = list, .cell = cell}));
    case rasm_rhino_cell_kind_list:
        return child(std::make_shared<Choice>(overlay, Cell{.list = list, .cell = cell}));
    }
    unreachable_enumerator();
}

auto typed_entry_of(const std::shared_ptr<Overlay>& overlay, Part part, const ON_3dPoint& at, const ON_wString& readout) -> std::shared_ptr<Typed_entry> {
    const std::shared_ptr<Entry> entry = std::make_shared<Entry>(overlay, part);
    entry->target = part;
    entry->SetTrackingPoint(at);
    entry->SetText(readout.Array());
    return entry;
}

}

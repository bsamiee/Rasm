#include <algorithm>
#include <cmath>
#include <cstdint>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "rhino/display/drawing.h"
#include "rhino/display/drawing.hpp"
#include "rhino/display/state.hpp"
#include "rhino/runtime/decoding.hpp"
#include "rhino/runtime/handles.hpp"
#include "rhino/runtime/retirement.hpp"
#include "rhino/runtime/runtime.h"
#include "rhino/ui/state.hpp"

namespace rasm::rhino::ui {

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Slot {
    RasmRhinoHandle list;
    std::uint32_t panel;
};

struct PanelCell {
    RasmRhinoHandle list;
    std::uint32_t cell;
    RasmRhinoCellKind kind;
    Child child;
};

struct Row {
    RasmRhinoHandle list;
    RasmRhinoScalar shown;
    std::vector<std::shared_ptr<CRhinoUserInterfaceControl>> controls;
};

struct Footprint {
    unsigned int viewport;
    ON_4iRect rectangle;
};

struct Group {
    RasmRhinoPanel placement;
    std::vector<Slot> slots;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto shares(const RasmRhinoPanel& left, const RasmRhinoPanel& right) -> bool {
    return left.tracked.count == 0U && right.tracked.count == 0U && left.horizontal == right.horizontal && left.vertical == right.vertical && left.flags == right.flags
           && display::equal(static_cast<double>(left.inset_x), static_cast<double>(right.inset_x)) && display::equal(static_cast<double>(left.inset_y), static_cast<double>(right.inset_y));
}

auto contains(const ON_4iRect& rectangle, const ON_2fPoint& point) -> bool {
    return point.x >= static_cast<float>(rectangle.left) && point.x <= static_cast<float>(rectangle.right) && point.y >= static_cast<float>(rectangle.top)
           && point.y <= static_cast<float>(rectangle.bottom);
}

auto pixels_of(const ON_4fRect& rectangle) -> ON_4iRect {
    const auto pixel = [](float coordinate) { return static_cast<int>(std::lround(coordinate)); };
    return {pixel(rectangle.left), pixel(rectangle.top), pixel(rectangle.right), pixel(rectangle.bottom)};
}

auto groups_of(const Overlay& overlay) -> std::vector<Group> {
    std::vector<Group> groups;
    for (const RasmRhinoHandle handle : overlay.lists) {
        const std::shared_ptr<display::List> list = overlay.list_of(handle);
        for (const auto [index, panel] : std::views::zip(std::views::iota(0U), list == nullptr ? std::span<const RasmRhinoPanel>{} : std::span<const RasmRhinoPanel>{list->rows.panels})) {
            const auto joined = std::ranges::find_if(groups, [&panel](const Group& group) { return shares(group.placement, panel); });
            if (joined != groups.end()) {
                joined->slots.push_back(Slot{.list = handle, .panel = index});
            } else {
                groups.push_back(Group{.placement = panel, .slots = {Slot{.list = handle, .panel = index}}});
            }
        }
    }
    return groups;
}

auto reuse(const std::vector<PanelCell>& prior, const std::shared_ptr<Overlay>& overlay, RasmRhinoHandle list, std::uint32_t cell, RasmRhinoCellKind kind) -> Child {
    const auto found = std::ranges::find_if(prior, [&](const PanelCell& held) { return rhino::same(held.list, list) && held.cell == cell && held.kind == kind; });
    return found != prior.end() ? found->child : cell_of(overlay, list, cell);
}

auto nest(std::span<const Child> children) -> std::shared_ptr<CRhinoUserInterfaceControl> {
    const std::shared_ptr<CRhinoUserInterfaceGrid> nested = std::make_shared<CRhinoUserInterfaceGrid>(static_cast<int>(children.size() - 1U));
    for (const auto [column, child] : std::views::zip(std::views::iota(0), children | std::views::drop(1))) {
        nested->SetColumnFlexibleWidth(column, 1.0);
        nested->AddChild(child.control);
    }
    nested->SetBackgroundOpacity(0.0F);
    nested->SetBorderThickness(0.0F);
    nested->SetPadding(0.0F);
    return nested;
}

// --- [SERVICES] ------------------------------------------------------------------------

class Panel final : public CRhinoUserInterfaceGrid, public Focusable {
public:
    // --- [LIFETIME]

    Panel(std::weak_ptr<Overlay> overlay, const RasmRhinoPanel& placement) noexcept
        : CRhinoUserInterfaceGrid{2}, overlay_{std::move(overlay)}, placement_{placement} {
        SetColumnAutoWidth(0);
        SetColumnFlexibleWidth(1, 1.0);
        SetBackgroundClaimsMouse(true);
        SetDisplayOrder(1);
    }

    // --- [SLOTS]

    auto placement() const noexcept -> const RasmRhinoPanel& { return placement_; }

    auto slots() const noexcept -> const std::vector<Slot>& { return slots_; }

    auto assign(std::vector<Slot> slots) -> void {
        const std::shared_ptr<Overlay> overlay = overlay_.lock();
        if (overlay == nullptr) {
            return;
        }
        const std::vector<PanelCell> prior = std::exchange(cells_, {});
        RemoveAllChildren();
        rows_.clear();
        slots_ = std::move(slots);
        for (const Slot& slot : slots_) {
            const std::shared_ptr<display::List> list = overlay->list_of(slot.list);
            if (list == nullptr) {
                continue;
            }
            const auto cells = display::indices_of(RasmRhinoRange{.first = 0U, .count = static_cast<std::uint32_t>(list->rows.cells.size())})
                               | std::views::filter([&](std::uint32_t cell) { return list->rows.cells[cell].panel == slot.panel; }) | std::ranges::to<std::vector>();
            for (const auto run : cells | std::views::chunk_by([&](std::uint32_t left, std::uint32_t right) { return list->rows.cells[left].row == list->rows.cells[right].row; })) {
                std::vector<ui::Child> children;
                for (const std::uint32_t cell : run) {
                    const RasmRhinoCellKind kind = list->rows.cells[cell].kind;
                    children.push_back(reuse(prior, overlay, slot.list, cell, kind));
                    cells_.push_back(PanelCell{.list = slot.list, .cell = cell, .kind = kind, .child = children.back()});
                }
                const std::shared_ptr<CRhinoUserInterfaceControl> field = children.size() == 2U ? children.back().control : children.size() > 2U ? nest(children) : nullptr;
                AddChild(children.front().control);
                if (field == nullptr) {
                    SetChildColumnSpan(ChildCount() - 1, 2);
                } else {
                    AddChild(field);
                }
                rows_.push_back(
                    Row{.list = slot.list, .shown = list->rows.cells[run.front()].shown, .controls = children | std::views::transform(&ui::Child::control) | std::ranges::to<std::vector>()});
                if (field != nullptr && children.size() > 2U) {
                    rows_.back().controls.push_back(field);
                }
            }
        }
    }

    // --- [DRAWING]

    auto Draw(CRhinoDisplayPipeline& pipeline) -> void override {
        const std::shared_ptr<Overlay> overlay = overlay_.lock();
        const std::shared_ptr<display::State> state = overlay == nullptr ? nullptr : overlay->display.lock();
        const std::shared_ptr<display::List> list = state == nullptr || slots_.empty() ? nullptr : overlay->list_of(slots_.front().list);
        const CRhinoViewport* const viewport = pipeline.GetRhinoVP();
        if (list == nullptr || viewport == nullptr) {
            return;
        }
        const display::Clock::time_point now = display::Clock::now();
        for (const Row& row : rows_) {
            const std::shared_ptr<display::List> held = overlay->list_of(row.list);
            const bool shown = held != nullptr && display::evaluate(*held, display::evaluation_of(*held, pipeline, now), 0U, row.shown) > 0.0;
            for (const std::shared_ptr<CRhinoUserInterfaceControl>& control : row.controls) {
                control->SetVisible(shown);
            }
        }
        const RasmRhinoPanel& panel = list->rows.panels[slots_.front().panel];
        display::Evaluation& evaluation = display::evaluation_of(*list, pipeline, now);
        const display::Look look = display::style_look_of(*list, evaluation, panel.style, RasmRhinoStyleStateIdle);
        const RasmRhinoStyle& style = look.row;
        place(pipeline, *viewport, *list, evaluation, panel, look);
        SetBackgroundColor(look.fill);
        SetBackgroundOpacity(static_cast<float>((1.0 - look.fill.FractionAlpha()) * look.opacity));
        SetBorderColor(look.stroke);
        SetBorderThickness(static_cast<float>(look.width));
        SetCornerRadius(static_cast<float>(look.corner));
        SetPadding(style.inset_x, style.inset_y, style.inset_x, style.inset_y);
        SetRowSpacing(style.gap);
        SetColumnSpacing(style.gap);
        const ON_4fRect rectangle = ComputedRect(&pipeline, false);
        display::shade(*state, pipeline, rectangle, look);
        CRhinoUserInterfaceGrid::Draw(pipeline);
        std::erase_if(footprints_, [serial = viewport->RuntimeSerialNumber()](const Footprint& footprint) { return footprint.viewport == serial; });
        footprints_.push_back(Footprint{.viewport = viewport->RuntimeSerialNumber(), .rectangle = pixels_of(rectangle)});
    }

    auto covers(const CRhinoMouseEventArgs& mouse) const -> bool {
        const CRhinoViewport* const viewport = mouse.Viewport();
        return Visible() && viewport != nullptr && std::ranges::any_of(footprints_, [&](const Footprint& footprint) {
                   return footprint.viewport == viewport->RuntimeSerialNumber() && contains(footprint.rectangle, mouse.MousePositionDP());
               });
    }

    // --- [FOCUS]

    auto enter(CRhinoDoc& document, bool forward, FocusReason reason, display::Clock::time_point now) -> bool override {
        const auto enters = [&](const PanelCell& cell) { return cell.child.control->Visible() && cell.child.focusable.get().enter(document, forward, reason, now); };
        return forward ? std::ranges::any_of(cells_, enters) : std::ranges::any_of(cells_ | std::views::reverse, enters);
    }

private:
    auto place(CRhinoDisplayPipeline& pipeline, const CRhinoViewport& viewport, display::List& list, display::Evaluation& evaluation, const RasmRhinoPanel& panel, const display::Look& look) -> void {
        const std::shared_ptr<Overlay> overlay = overlay_.lock();
        const auto pointer = overlay == nullptr ? std::nullopt : overlay->pointer;
        const auto horizontal = static_cast<ControlHorizontalAlignment>(panel.horizontal);
        const auto vertical = static_cast<ControlVerticalAlignment>(panel.vertical);
        const CRhinoAppSettings& settings = RhinoApp().AppSettings();
        const bool titled = settings.DisplayViewportTitles() && vertical == ControlVerticalAlignment::Top && horizontal == ControlHorizontalAlignment::Left;
        const bool axes = viewport.ShowWorldAxes() && vertical == ControlVerticalAlignment::Bottom && horizontal == ControlHorizontalAlignment::Left;
        const float inset_x = panel.inset_x + (axes ? static_cast<float>(settings.WorldCoordIconAxisSize() + settings.WorldCoordIconLabelSize()) : 0.0F);
        const float inset_y = panel.inset_y + (titled ? static_cast<float>(look.extent) : 0.0F);
        int left = 0;
        int right = 0;
        int bottom = 0;
        int top = 0;
        const float width = has_flag(panel.flags, RasmRhinoPanelFlagBitsFillsWidth) && viewport.VP().GetScreenPort(&left, &right, &bottom, &top)
                                ? (static_cast<float>(std::abs(right - left)) / pipeline.DpiScale()) - (2.0F * panel.inset_x)
                                : panel.width;
        SetSize(width, 0.0F);
        if (has_flag(panel.flags, RasmRhinoPanelFlagBitsAtPointer) && pointer && pointer->viewport == viewport.RuntimeSerialNumber()) {
            SetLocation(ON_2fPoint{pointer->at.x + panel.inset_x, pointer->at.y + panel.inset_y}, ControlHorizontalAlignment::Left, ControlVerticalAlignment::Top);
        } else if (panel.tracked.count == 3U) {
            const std::span<const RasmRhinoScalar> place = display::slice(list.rows.scalars, panel.tracked);
            SetTrackingPoint(ON_3dPoint{display::evaluate(list, evaluation, 0U, place[0]), display::evaluate(list, evaluation, 0U, place[1]), display::evaluate(list, evaluation, 0U, place[2])});
            SetLocation(ON_2fPoint{inset_x, inset_y}, horizontal, vertical);
        } else {
            SetLocation(ON_2fPoint{inset_x, inset_y}, horizontal, vertical);
        }
    }

    std::weak_ptr<Overlay> overlay_;
    RasmRhinoPanel placement_;
    std::vector<Slot> slots_;
    std::vector<PanelCell> cells_;
    std::vector<Row> rows_;
    std::vector<Footprint> footprints_;
};

class PointerCallback final : public CRhinoMouseCallback {
public:
    explicit PointerCallback(std::weak_ptr<Overlay> overlay) noexcept
        : overlay_{std::move(overlay)} {}

    auto OnMouseMove(unsigned int view, UINT, const ON_2iPoint& point, bool) -> void override {
        const std::shared_ptr<Overlay> overlay = overlay_.lock();
        CRhinoView* const found = CRhinoView::FromRuntimeSerialNumber(view);
        if (overlay != nullptr && found != nullptr) {
            overlay->pointer = PointerPosition{.viewport = found->ActiveViewport().RuntimeSerialNumber(), .at = ON_2fPoint{static_cast<float>(point.x), static_cast<float>(point.y)}};
            found->Redraw();
        }
    }

    auto OnBeginMouseDown(unsigned int view, mouse_button button, UINT, const ON_2iPoint& point, bool&) -> void override {
        const ProtectedRegion region;
        const std::shared_ptr<Overlay> overlay = overlay_.lock();
        const CRhinoView* const found = CRhinoView::FromRuntimeSerialNumber(view);
        if (overlay == nullptr || found == nullptr) {
            return;
        }
        CRhinoViewport& viewport = found->ActiveViewport();
        const CRhinoMouseEventArgs mouse{point.x, point.y, button, &viewport};
        if (!claims(*overlay, mouse)) {
            dismiss(*overlay, mouse);
        }
    }

private:
    std::weak_ptr<Overlay> overlay_;
};

}

// --- [SERVICES] ------------------------------------------------------------------------

struct Panels {
    Panels(const Panels&) = delete("panel grids live in a document at their address");
    Panels(Panels&&) = delete("panel grids live in a document at their address");
    auto operator=(const Panels&) -> Panels& = delete("panel grids live in a document at their address");
    auto operator=(Panels&&) -> Panels& = delete("panel grids live in a document at their address");

    explicit Panels(std::weak_ptr<Overlay> overlay) noexcept
        : pointer_callback{std::move(overlay)} {}

    ~Panels() {
        for (const std::shared_ptr<Panel>& grid : grids) {
            retire(*grid);
        }
    }

    std::vector<std::shared_ptr<Panel>> grids;
    std::vector<std::pair<RasmRhinoHandle, std::uint64_t>> revisions;
    PointerCallback pointer_callback;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

auto dismissible_of(const Overlay& overlay) -> std::vector<Slot> {
    return overlay.panels == nullptr ? std::vector<Slot>{}
                                     : overlay.panels->grids | std::views::filter([](const std::shared_ptr<Panel>& grid) { return grid->Visible(); }) | std::views::transform(&Panel::slots)
                                           | std::views::join | std::views::filter([&overlay](const Slot& slot) {
                                                 const std::shared_ptr<display::List> list = overlay.list_of(slot.list);
                                                 return list != nullptr && list->rows.panels[slot.panel].dismissed.count != 0U;
                                             })
                                           | std::ranges::to<std::vector>();
}

}

auto layout(Overlay& overlay) -> void {
    if (overlay.panels == nullptr) {
        overlay.panels = std::make_shared<Panels>(overlay.weak_from_this());
    }
    Panels& panels = *overlay.panels;
    const std::vector<std::pair<RasmRhinoHandle, std::uint64_t>> revisions = overlay.lists | std::views::transform([&overlay](RasmRhinoHandle handle) {
                                                                                 const std::shared_ptr<display::List> list = overlay.list_of(handle);
                                                                                 return std::pair{handle, list == nullptr ? std::uint64_t{0} : list->defined};
                                                                             })
                                                                             | std::ranges::to<std::vector>();
    if (std::ranges::equal(revisions, panels.revisions, [](const auto& left, const auto& right) { return rhino::same(left.first, right.first) && left.second == right.second; })) {
        return;
    }
    panels.revisions = revisions;
    std::vector<std::shared_ptr<Panel>> prior = std::exchange(panels.grids, {});
    for (Group& group : groups_of(overlay)) {
        const auto kept = std::ranges::find_if(prior, [&group](const std::shared_ptr<Panel>& grid) { return grid != nullptr && shares(grid->placement(), group.placement); });
        std::shared_ptr<Panel> grid = kept != prior.end() ? std::exchange(*kept, nullptr) : std::make_shared<Panel>(overlay.weak_from_this(), group.placement);
        if (kept == prior.end()) {
            grid->BindToActiveViewport(overlay.binding.viewport == 0U);
            if (!adopt(overlay.binding, grid)) {
                continue;
            }
        }
        grid->assign(std::move(group.slots));
        panels.grids.push_back(std::move(grid));
    }
    for (const std::shared_ptr<Panel>& stale : prior) {
        if (stale != nullptr) {
            retire(*stale);
        }
    }
    panels.pointer_callback.Enable(std::ranges::any_of(
        panels.grids, [](const std::shared_ptr<Panel>& grid) { return has_flag(grid->placement().flags, RasmRhinoPanelFlagBitsAtPointer) || grid->placement().dismissed.count != 0U; }));
}

auto claims(const Overlay& overlay, const CRhinoMouseEventArgs& mouse) -> bool {
    return overlay.panels != nullptr && std::ranges::any_of(overlay.panels->grids, [&mouse](const std::shared_ptr<Panel>& grid) { return grid->covers(mouse); });
}

auto dismisses(const Overlay& overlay) -> bool { return !dismissible_of(overlay).empty(); }

auto dismiss(Overlay& overlay, const CRhinoMouseEventArgs& mouse) -> void {
    for (const Slot& slot : dismissible_of(overlay)) {
        raise(overlay, mouse, slot.list, overlay.list_of(slot.list)->rows.panels[slot.panel].dismissed.first, {});
    }
}

auto enter_panels(const Overlay& overlay, CRhinoDoc& document, bool forward, display::Clock::time_point now) -> bool {
    const auto enters = [&](const std::shared_ptr<Panel>& grid) { return grid->Visible() && grid->enter(document, forward, FocusReason::Navigation, now); };
    return overlay.panels != nullptr && (forward ? std::ranges::any_of(overlay.panels->grids, enters) : std::ranges::any_of(overlay.panels->grids | std::views::reverse, enters));
}

}

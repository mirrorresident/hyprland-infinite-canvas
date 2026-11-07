#pragma once

// Hyprland plugin: infinite-canvas.
//
// NOTE on the `#define private/protected public` hack: this mirrors what Hyprland's own
// hyprtester plugin does. Many plugin-relevant members (m_workspace, m_monitor,
// m_activeWorkspace, ...) are private in the headers. The trick is to pre-parse ALL
// standard library headers *before* applying the defines, otherwise libstdc++ internals
// break with "redeclared with different access" errors. The defines only affect this
// translation unit's compilation of the hyprland headers; no Hyprland symbols are modified.

// ------------------------- pre-parsed clean std headers ------------------------- //
#include <algorithm>
#include <any>
#include <array>
#include <atomic>
#include <chrono>
#include <cmath>
#include <csetjmp>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <ctime>
#include <deque>
#include <expected>
#include <filesystem>
#include <format>
#include <functional>
#include <future>
#include <map>
#include <memory>
#include <mutex>
#include <optional>
#include <queue>
#include <ranges>
#include <set>
#include <span>
#include <sstream>
#include <string>
#include <string_view>
#include <thread>
#include <tuple>
#include <type_traits>
#include <typeindex>
#include <typeinfo>
#include <unordered_map>
#include <unordered_set>
#include <utility>
#include <variant>
#include <vector>

#include <getopt.h>
#include <libinput.h>
#include <linux/input-event-codes.h>
#include <sys/wait.h>
#include <unistd.h>

#include <wayland-server-core.h>

#define GLES32
#include <GLES3/gl32.h>
#include <GLES3/gl3ext.h>

#include <xkbcommon/xkbcommon.h>
#include <re2/re2.h>

#include <hyprutils/memory/SharedPtr.hpp>
#include <hyprutils/memory/WeakPtr.hpp>
#include <hyprutils/math/Box.hpp>
#include <hyprutils/math/Vector2D.hpp>
#include <hyprutils/signal/Signal.hpp>
#include <hyprutils/string/VarList2.hpp>

#include <aquamarine/input/Input.hpp>
#include <aquamarine/output/Output.hpp>

// ------------------------- hyprland headers under access hack ------------------------- //
#define private   public
#define protected public
#include <src/includes.hpp>
#include <src/plugins/PluginAPI.hpp>
#include <src/plugins/HookSystem.hpp>
#include <src/event/EventBus.hpp>
#include <src/layout/LayoutManager.hpp>
#include <src/layout/target/WindowTarget.hpp>
#include <src/layout/target/Target.hpp>
#include <src/layout/space/Space.hpp>
#include <src/keybinds/Manager.hpp>
#include <src/keybinds/Bind.hpp>
#include <src/keybinds/Registry.hpp>
#include <src/managers/input/InputManager.hpp>
#include <src/managers/eventLoop/EventLoopManager.hpp>
#include <src/managers/SeatManager.hpp>
#include <src/managers/fullscreen/FullscreenController.hpp>
#include <src/desktop/view/window/Window.hpp>
#include <src/desktop/state/WindowState.hpp>
#include <src/desktop/state/ViewState.hpp>
#include <src/desktop/state/ViewStateTracker.hpp>
#include <src/desktop/state/ViewHitTester.hpp>
#include <src/desktop/state/FocusState.hpp>
#include <src/desktop/rule/Engine.hpp>
#include <src/desktop/rule/Rule.hpp>
#include <src/desktop/rule/RuleWithEffects.hpp>
#include <src/desktop/rule/windowRule/WindowRule.hpp>
#include <src/desktop/rule/windowRule/WindowRuleEffectContainer.hpp>
#include <src/desktop/rule/windowRule/WindowRuleApplicator.hpp>
#include <src/output/Monitor.hpp>
#include <src/state/MonitorState.hpp>
#include <src/state/WorkspaceState.hpp>
#include <src/state/workspace/State.hpp>
#include <src/pointer/PointerManager.hpp>
#include <src/pointer/PointerController.hpp>
#include <src/pointer/cursor/CursorShapeOverrideController.hpp>
#include <src/render/Renderer.hpp>
#include <src/config/ConfigManager.hpp>
#include <src/config/ConfigValue.hpp>
#include <src/config/shared/actions/ConfigActions.hpp>
#include <src/config/shared/Types.hpp>
#include <src/config/values/ConfigValues.hpp>
#include <src/config/values/types/IValue.hpp>
#include <src/config/values/types/BoolValue.hpp>
#include <src/config/values/types/IntValue.hpp>
#include <src/config/values/types/FloatValue.hpp>
#include <src/ipc/s1/S1.hpp>
#include <src/notification/NotificationOverlay.hpp>
#include <src/helpers/MiscFunctions.hpp>
#include <src/helpers/string/StringUtils.hpp>
#include <src/debug/log/Logger.hpp>
#include <src/macros.hpp>
#undef private
#undef protected

#include <wlr-layer-shell-unstable-v1.hpp>

// re-apply the access hack for the animation headers (CAnimationTreeController keeps
// m_animationTree private, we need to reach createNode)
#define private   public
#define protected public
#include <src/animation/AnimationManager.hpp>
#include <src/config/shared/animation/AnimationTree.hpp>
#undef private
#undef protected
#include <hyprutils/animation/AnimatedVariable.hpp>
#include <hyprutils/animation/AnimationConfig.hpp>

extern "C" {
#include <lua.h>
#include <lauxlib.h>
}

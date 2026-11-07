#include "Config.hpp"

namespace InfiniteCanvas {

SP<SPluginConfig> g_config = nullptr;

void registerConfigValues(HANDLE handle) {
    g_config = makeShared<SPluginConfig>();

    g_config->autoEnable = makeShared<Config::Values::CBoolValue>("plugin:infinitecanvas:auto_enable",
                                                                  "enable infinite canvas mode when the plugin loads", false);
    if (!HyprlandAPI::addConfigValueV2(handle, g_config->autoEnable))
        LOG(Log::ERR, "[infinite-canvas] failed to register auto_enable");

    g_config->clampPanning = makeShared<Config::Values::CBoolValue>("plugin:infinitecanvas:clamp_panning",
                                                                    "clamp panning so you cannot scroll into fully empty space", true);
    if (!HyprlandAPI::addConfigValueV2(handle, g_config->clampPanning))
        LOG(Log::ERR, "[infinite-canvas] failed to register clamp_panning");

    g_config->edgeMargin = makeShared<Config::Values::CFloatValue>("plugin:infinitecanvas:edge_margin",
                                                                   "how much empty space (fraction of monitor size) you can scroll past the outermost windows", 0.5F,
                                                                   Config::Values::SFloatValueOptions{.min = 0.0F, .max = 2.0F});
    if (!HyprlandAPI::addConfigValueV2(handle, g_config->edgeMargin))
        LOG(Log::ERR, "[infinite-canvas] failed to register edge_margin");
}

} // namespace InfiniteCanvas

#pragma once

#include "../includes.hpp"

namespace InfiniteCanvas {

    class CCanvasPlugin {
      public:
        CCanvasPlugin(HANDLE handle);
        ~CCanvasPlugin();

        void        enable();
        void        disable(bool onUnload = false);
        void        toggle();
        bool        enabled() const;

        void        setupInputListeners();
        void        teardownInputListeners();

        // actions (also exposed via hl.plugin.infinitecanvas.*)
        void        resetCamera();
        void        followCursorTo(PHLWINDOW w);

        void        setupWarpGate();
        void        teardownWarpGate();

        bool        isPanning() const;

        HANDLE      handle() const {
            return m_handle;
        }

      private:
        // input handling
        void        onMouseMove(const Vector2D& pos);
        void        onMouseButton(const IPointer::SButtonEvent& e, Event::SCallbackInfo& info);

        // canvas state
        void        beginPan(PHLWORKSPACE ws);
        void        endPan();
        void        panWorkspace(PHLWORKSPACE ws, const Vector2D& delta, bool force = false);
        Vector2D    clampCameraToWindows(PHLWORKSPACE ws, const Vector2D& rawDelta);
        bool        windowOnCanvas(PHLWINDOW w, PHLWORKSPACE ws);

        // helpers
        bool        modsStillHeld();
        void        hoverUnfocus(const Vector2D& pos);
        Vector2D    mousePos();
        PHLMONITOR  monitorAt(const Vector2D& pos);
        PHLWORKSPACE workspaceForMonitor(PHLMONITOR mon);

        // floating
        void        registerFloatAllRule();
        void        unregisterFloatAllRule();
        void        setupNewWindowListener();

        void        notify(const std::string& text, eIcons icon);

        HANDLE                               m_handle  = nullptr;
        bool                                 m_enabled = false;

        // remembered state
        std::unordered_set<PHLWINDOWREF>     m_wasFloatingBefore;

        // per-workspace canvas camera offset (canvas content is translated by this).
        // PHLWORKSPACEREF-keyed; the animated variant of the camera is stored per entry.
        struct SCamera {
            Vector2D                        offset;   // current camera offset
            Vector2D                        roundRemainder; // sub-pixel carry for setPositionGlobal rounding
            PHLANIMVAR<Vector2D>            anim;     // animated camera position (screen coords of the camera origin)
            PHLWORKSPACEREF                 ws;
        };
        std::unordered_map<PHLWORKSPACEREF, UP<SCamera>> m_cameras;

        SCamera*   cameraFor(PHLWORKSPACE ws, bool createIfMissing = true);
        void       ensureAnimation(SCamera& cam);
        void       animateCameraTo(PHLWORKSPACE ws, const Vector2D& newOffset);
        void       applyCameraOffset(PHLWORKSPACE ws, const Vector2D& newOffset);

        // panning state
        bool                                 m_panning    = false;
        Vector2D                             m_lastMouse  = {};
        Vector2D                             m_lastHoverPos = {};
        PHLWORKSPACEREF                      m_pannedWorkspace;

        // window rule
        SP<Desktop::Rule::CWindowRule>       m_floatAllRule;

        // warp gate (function hook on CPointerController::warpTo; passive unless armed)
        CFunctionHook*                      m_warpHook = nullptr;

        // listeners (they unregister when the CHyprSignalListener is destroyed/reset)
        CHyprSignalListener                  m_buttonListener;
        CHyprSignalListener                  m_moveListener;
        CHyprSignalListener                  m_focusListener;
        CHyprSignalListener                  m_reloadListener;
        CHyprSignalListener                  m_newWindowListener;
    };
}

CXX      ?= c++
# IMPORTANT: no -fvisibility=hidden and no version script hiding symbols!
# Hyprland's globals (g_pInputManager, g_layoutManager, ...) are C++ inline variables
# that must become ELF STB_GNU_UNIQUE symbols so the dynamic linker resolves them
# against the Hyprland binary's instances. Hiding visibility gives this DSO its own
# zero-initialized copies => null pointer dereferences => compositor crashes.
# Exporting "everything" is how upstream's own test plugin (hyprtestplugin) builds.
CXXFLAGS = -shared -fPIC -std=c++2b -O2 -g -Wall -Wno-unused-parameter -frtti
INC      = $(shell pkg-config --cflags hyprland pixman-1 libdrm libinput libudev wayland-server xkbcommon re2) -Isrc -Isrc/canvas
LDFLAGS  =

SRC  = src/main.cpp src/Canvas.cpp src/canvas/Config.cpp src/canvas/Binds.cpp
OBJ  = $(SRC:.cpp=.o)
TARGET = infinite-canvas.so

all: $(TARGET)

$(TARGET): $(OBJ)
	$(CXX) $(CXXFLAGS) $(OBJ) -o $@ $(LDFLAGS)

%.o: %.cpp
	$(CXX) $(CXXFLAGS) $(INC) -c $< -o $@

clean:
	rm -f $(OBJ) $(TARGET)

install: $(TARGET)
	install -Dm755 $(TARGET) $(HOME)/.local/lib/hyprland/plugins/$(TARGET)

.PHONY: all clean install

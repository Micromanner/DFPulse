# DFPulse — 3D Real-Time Traffic & Density Visualizer for Dwarf Fortress

**DFPulse** is a real-time, topological 3D spatial analytics and traffic visualizer for **Dwarf Fortress** built with **Zig 0.16.0** and **Raylib**.

It streams live dwarf positions and tasks directly from Dwarf Fortress via a lightweight DFHack Lua socket, disentangling transit bottleneck corridors from destination activity sinks in real-time using a 3D Kernel Density Estimation (3D-KDE) engine.

---

## 🌟 Key Features

* **Dual Rendering Pipeline**:
  * 🧊 **Direct Volumetric Raymarching (DVR)**: Direct 3D texture binding with front-to-back raymarching fragment shader. Eliminates visual occlusion across 30+ stories with early ray termination and transparent fragment culling.
  * 🟨 **GPU-Batched Surface Quads**: Ultra-fast surface quad rendering via Raylib/rlgl (`RL_QUADS`, `RL_LINES`) capable of 60 FPS with 10,000+ active nodes.
* **Live Map Geometry & DFHack Tile Sync (`DFPM`)**:
  * Streams actual fortress architectural layout (walls, dug rooms, hallways, ramps, staircases) directly from DFHack over binary TCP.
  * Renders true fortress blueprint floorplans beneath real-time traffic heatmaps. Toggleable via `[M]`.
* **Orthogonal Slicing with Vertical Ghosting** ([`research.md §4.2`](file:///C:/Users/01tee/Documents/Projects/pathViz/docs/research.md)):
  * Isolates a single active floor ($Z_{active}$) at 100% opacity, completely hiding unrelated stories.
  * Projects adjacent floors ($Z_{active} \pm 1$) at **25% depth-decayed opacity**, clearly exposing vertical stairwells and ramps.
  * Dedicated **2D Orthographic Top-Down View** matching classic Dwarf Fortress flat viewport with vertical ghosting underlays/overlays.
* **Custom Transfer Function Curves & Live UI Sliders**:
  * Interactive immediate-mode UI controls for Sensitivity ($\kappa$), Temporal Decay ($\lambda$), Smoothing Bandwidth ($r$), and Z-Spacing.
  * Real-time embedded mini-graph visualizing the non-linear transfer curve $\alpha(D) = 1.0 - e^{-\kappa D}$.
* **3D-KDE Dual-Field Analytics & Fort Scale**:
  * 🟧 **Transit Hotspots ($M_{transit}$)**: Amber/orange glow highlights high-throughput choke-points and hallways.
  * 🟦 **Destination Sinks ($M_{dest}$)**: Cyan/electric blue glow pinpoints workrooms, dining halls, and meeting centers.
  * ⚡ **Hot-Loop Zero Allocation & Batch Pruning**: Retained Dijkstra scratch buffers and configurable batch pruning sustaining 200+ citizens across 50+ Z-levels at a locked 60 FPS.
* **Frame-Independent Smooth Motion**: Dwarf interpolation uses frame delta-time exponential smoothing ($1.0 - e^{-12 \cdot \Delta t}$) for fluid tracking even during game pause or speed-up.
* **Task Classification & Trails**: Color-coded job roles (mining, hauling, eating, socializing, combat) and fading motion trails.

---

## 🏗️ Architecture

```mermaid
flowchart LR
    DF["Dwarf Fortress (v50+)"] -->|Runs| SP["streamPaths.lua (DFHack)"]
    SP -->|Binary TCP DFPV (Units) & DFPM (Map)| ZIG["DFPulse (Zig 0.16.0)"]
    ZIG -->|Pure Zig Analytics Core| KDE["3D-KDE & NavGraph Engine"]
    KDE -->|3D Texture Sampling| DVR["Volumetric Raymarch (GLSL 330)"]
    KDE -->|GPU Batched Quads| MESH["Surface Quads (rlgl)"]
    DVR --> VP["3D Viewport / Ortho Slice View"]
    MESH --> VP
```

* **`src/analytics/`**: 100% pure, hermetic, zero-dependency Zig analytics core (`NavGraph`, `DensityField`, `Engine`, `Attribution`). Verifiable via `zig build test`.
* **`src/volume_renderer.zig`**: Direct Volume Rendering engine managing OpenGL 3D textures (`GL_TEXTURE_3D`) and custom GLSL raymarching shader.
* **`src/ui.zig`**: Zero-allocation immediate-mode UI slider controls and mathematical transfer curve visualizer.
* **`src/main.zig`**: Multithreaded TCP ingestion (`DFPV` + `DFPM`), camera projection controls, and Raylib rendering pipeline.
* **`streamPaths.lua`**: DFHack streaming script using non-blocking LuaSocket.

---

## 🚀 Getting Started

### Prerequisites
* [Zig 0.16.0](https://ziglang.org/download/)
* [Dwarf Fortress](https://store.steampowered.com/app/975370/Dwarf_Fortress/) (v50+ Steam or classic)
* [DFHack](https://dfhack.org/) (installed and running)

### Build & Run
1. Clone the repository and build with Zig:
   ```powershell
   zig build
   ```
   *(Defaults to `ReleaseFast` optimization for peak rendering throughput)*.

2. Launch the visualizer:
   ```powershell
   .\zig-out\bin\DFPulse.exe
   ```
   *(Or double-click `run.bat` in the project root)*.

3. Inside your running Dwarf Fortress game, open the DFHack console and run:
   ```text
   streamPaths
   ```
   DFHack will output:
   ```text
   streamPaths: Connected to DFPulse visualizer!
   streamPaths started. Streaming to 127.0.0.1:5005 every 3 ticks...
   ```

---

## 🎮 Controls & Shortcuts

| Input | Action |
| :--- | :--- |
| **Left Mouse + Drag** | Orbit camera around fortress (3D Perspective mode) |
| **Right Mouse + Drag** | Pan camera horizontally & vertically |
| **Mouse Wheel** | Zoom in / out (Perspective distance or Orthographic zoom) |
| **`R`** | Toggle Render Style: Batched Quads $\leftrightarrow$ Volumetric Raymarching (DVR) |
| **`V`** | Toggle View Mode: All Z-Levels $\leftrightarrow$ Sliced View ($Z \pm 1$ Vertical Ghosting) |
| **`P`** | Toggle Camera Projection: 3D Perspective $\leftrightarrow$ 2D Orthographic (Top-Down) |
| **`PageUp` / `PageDown`** or **`▲` / `▼`** | Step active Z-slice floor up / down |
| **`F`** | Focus active Z-slice on dominant citizen swarm |
| **`1` / `2`** | Adjust Sensitivity threshold $\kappa$ ($0.10 \dots 5.00$) |
| **`3` / `4`** | Adjust Temporal Decay rate $\lambda$ ($0.005 \dots 0.200$) |
| **`5` / `6`** | Adjust Kernel Bandwidth radius $r$ ($1.0 \dots 8.0$ voxels) |
| **`[` / `]`** or **Numpad `+` / `-`** | Adjust vertical $Z$-level spacing multiplier |
| **`H`** | Cycle Heatmap Mode: Combined $\rightarrow$ Transit Only $\rightarrow$ Destination Only $\rightarrow$ Off |
| **`M`** | Toggle Fortress Map Geometry Layout (`ON` $\leftrightarrow$ `OFF`) |
| **`T`** | Toggle motion trails |
| **`C`** | Toggle camera auto-centering (Soft-Follow) |

---

## 🛠️ Standalone Simulation Harness

To stress test or verify the visualizer without running Dwarf Fortress:

```powershell
# Simulate 200 citizens across 50 Z-levels with live DFPM map geometry
python tools/mock_stream.py --count 200 --floors 50
```

---

## 🧪 Verification & Tests

DFPulse adheres to strict pure-Zig analytics isolation and zero hot-loop allocations:

```powershell
# Run deterministic unit and scaling validation tests (31 tests)
zig build test

# Check standard formatting
zig fmt --check src/
```

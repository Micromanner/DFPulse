# DFPulse — 3D Real-Time Traffic & Density Visualizer for Dwarf Fortress

**DFPulse** is a real-time, topological 3D spatial analytics and traffic visualizer for **Dwarf Fortress** built with **Zig 0.16.0** and **Raylib**.

It streams live dwarf positions and tasks directly from Dwarf Fortress via a lightweight DFHack Lua socket, disentangling transit bottleneck corridors from destination activity sinks in real-time using a 3D Kernel Density Estimation (3D-KDE) engine.

---

## 🌟 Key Features

* **3D Stacked Perspective**: Renders your entire multi-story fortress simultaneously in true 3D space, showing elevation ($Z$-levels) with adjustable vertical spacing.
* **3D-KDE Dual-Field Analytics**:
  * 🟧 **Transit Hotspots ($M_{transit}$)**: Amber/orange glow highlights high-throughput choke-points and hallways.
  * 🟦 **Destination Sinks ($M_{dest}$)**: Cyan/electric blue glow pinpoints workrooms, dining halls, and meeting centers.
  * **Exponential Density Transfer**: Logarithmic opacity scaling ($\alpha(D) = 1.0 - e^{-1.5 D}$) for high-density visual clarity without occlusion.
* **GPU-Batched 60 FPS Rendering**: Batched quad and line rendering via Raylib/rlgl (`RL_QUADS`, `RL_LINES`) capable of smoothly rendering 10,000+ active nodes and 200+ citizens simultaneously.
* **Frame-Independent Smooth Motion**: Dwarf interpolation uses frame delta-time exponential smoothing ($1.0 - e^{-12 \cdot \Delta t}$) for fluid tracking even during game pause or speed-up.
* **Task Classification & Trails**: Color-coded job roles (mining, hauling, eating, socializing, combat) and fading motion trails.

---

## 🏗️ Architecture

```mermaid
flowchart LR
    DF["Dwarf Fortress (v50+)"] -->|Runs| SP["streamPaths.lua (DFHack)"]
    SP -->|Binary TCP 12B/dwarf (33 Hz)| ZIG["DFPulse (Zig 0.16.0)"]
    ZIG -->|Pure Zig Analytics Core| KDE["3D-KDE & NavGraph Engine"]
    ZIG -->|GPU Batched Quads| RL["Raylib 3D Viewport (OpenGL 3.3)"]
```

* **`src/analytics/`**: 100% pure, hermetic, zero-dependency Zig analytics core (`NavGraph`, `DensityField`, `Engine`, `Attribution`). Verifiable via `zig build test`.
* **`src/main.zig`**: Multithreaded TCP ingestion and Raylib 3D visualizer boundary.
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
| **Left Mouse + Drag** | Orbit camera around fortress |
| **Right Mouse + Drag** | Pan camera horizontally & vertically |
| **Mouse Wheel** | Zoom in / out |
| **`[` / `]`** or **Numpad `+` / `-`** | Adjust vertical $Z$-level spacing multiplier |
| **`H`** | Cycle Heatmap Mode: Combined $\rightarrow$ Transit Only $\rightarrow$ Destination Only $\rightarrow$ Off |
| **`T`** | Toggle motion trails |
| **`C`** | Toggle camera auto-centering (Soft-Follow) |

---

## 🧪 Verification & Tests

DFPulse adheres to strict pure-Zig analytics isolation and zero hot-loop allocations:

```powershell
# Run deterministic unit tests
zig build test

# Check standard formatting
zig fmt --check src/
```

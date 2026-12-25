# DFPulse Roadmap

DFPulse is a real-time, topological 3D pathing and traffic visualizer for Dwarf Fortress.
This document outlines the milestones and roadmap across all development phases.

---

```mermaid
flowchart TD
    P1["Phase 1: 3D Visualizer & Stream PoC<br/>(COMPLETED)"]
    P2["Phase 2: Academic Analytics Core<br/>(COMPLETED)"]
    P3["Phase 3: Integration & Hardening<br/>(COMPLETED)"]
    P4["Phase 4: Advanced Density Visualization<br/>(COMPLETED)"]
    P5["Phase 5: Live Map Topology & Scale<br/>(COMPLETED)"]

    P1 --> P2 --> P3 --> P4 --> P5
```

---

## Phase 1: 3D Visualizer & DFHack Pipeline `[COMPLETED]`
- [x] **Stacked 3D Perspective**: Layered multi-Z rendering in Raylib matching Dwarf Fortress spatial hierarchy.
- [x] **DFHack Binary Streaming**: Non-blocking `streamPaths.lua` sending 12-byte unit packets over TCP `127.0.0.1:5005`.
- [x] **Interactive Controls**: Orbital camera (orbit/pan/zoom), soft-follow auto-centering, dynamic Z-spacing.
- [x] **Task Classification**: Dwarf representation and trail colors mapped to DF job categories.

---

## Phase 2: Theoretical Analytics Core `[COMPLETED]`
- [x] **Network Discretization (`NavGraph`)**: Bounded Dijkstra network distance over DF's 8-directional movement with stair/ramp penalties to eliminate cross-floor bleeding (`research.md §1`).
- [x] **3D-KDE Buffer (`DensityField`)**: Time-decayed Epanechnikov kernel running in $O(1)$ relative to history (`research.md §2`).
- [x] **Hotspot vs Sink Attribution (`Attribution`)**: Disentangling high-traffic hallways ($M_{transit}$) from destination tasks/meeting halls ($M_{dest}$) (`research.md §3`).
- [x] **Academic Validation (`validation.zig`)**: Test suite confirming Idle convergence, Parallel Floor separation, and Staircase columns (`research.md §5`).

---

## Phase 3: Integration & Production Hardening `[COMPLETED]`
- [x] **Wire Analytics Core into Visualizer**: Connected `analytics.Engine` to `src/main.zig`, replacing basic counter with dual-field 3D-KDE.
- [x] **Eliminate AGENTS.md Violations**:
  - Replaced homebrew spinlock with Win32 `SRWLOCK` / POSIX `pthread_mutex`.
  - Eliminated per-frame and hot-loop heap allocations (`BoundsInfo` stack-allocated Z-level buffer; retained buffers in `Engine` and `DensityField`).
  - Read network unit payloads outside the mutex lock to prevent network stalls in the 60 FPS visualizer.
- [x] **Fluid Movement**:
  - Replaced fixed-speed scalar with frame delta time exponential decay smoothing (`rl.GetFrameTime()`).
  - Tuned `streamPaths.lua` schedule from 10 ticks to 3 ticks (~30 Hz tracking).
- [x] **GPU-Batched Rendering (60 FPS with 8,500+ Nodes)**:
  - Batched horizontal quad rendering via `rl.rlBegin(rl.RL_QUADS)` / `rl.rlEnd()` (cut vertex count from 306,000 to 34,000).
  - Batched trail line rendering via `rl.rlBegin(rl.RL_LINES)`.
  - Replaced 480-triangle spheres with stylized 3D voxel cubes for dwarves.
  - Configured `build.zig` to compile in `ReleaseFast` by default.
- [x] **Robust Stream Protocol**:
  - Clamped negative goals (`-1` idle) to prevent Lua unsigned short overflow.
  - Packed signed `i16` $Z$-levels for cavern and deep underground support.
  - Synced header count strictly to `#body_parts` to prevent stream desynchronization.
- [x] **Interactive Heatmap Toggles**: Real-time mode switching between Combined, Transit Only, Destination Only, and Off.

---

## Phase 4: Advanced Density Visualization `[COMPLETED]`
- [x] **Orthogonal Slicing with Vertical Ghosting** (`research.md §4.2`): Single active Z-slice with depth-decayed projection of $Z \pm 1$ (25% opacity) to clearly expose vertical stair shafts and eliminate cross-floor visual clutter.
- [x] **Direct Volumetric Raymarching / Transfer Function Shader** (`research.md §4.1`): 3D texture binding with non-linear opacity transfer function ($\alpha(D) = 1.0 - e^{-\kappa D}$) to eliminate visual occlusion across 30+ stories.
- [x] **Custom Transfer Function Curves**: Interactive UI sliders for sensitivity $\kappa$, decay lambda $\lambda$, and kernel bandwidth $r$ with live transfer curve mini-preview.

---

## Phase 5: Map Geometry & Fort Scale `[COMPLETED]`
- [x] **DFHack Map Tile Sync (`DFPM` Protocol)**:
  - High-performance binary map streaming protocol (`DFPM`, 8 bytes per tile) streaming true fortress layout (floors, open areas, stairs, ramps) rather than implicit walking history.
  - Automatic initial synchronization upon connection and periodic incremental updates as miners dig new corridors.
  - Console command `streamPaths map` / `streamPaths sync` for immediate manual resynchronization.
- [x] **Fortress Architectural Geometry Visualization**:
  - Batched GPU floorplan rendering displaying actual hallways, workshops, and rooms underneath the density heatmaps.
  - Stylized blueprint aesthetic with slate floors, cyan ramp markers, and golden vertical stair columns.
  - Keyboard shortcut `[M]` and on-screen button to toggle map geometry layout.
- [x] **Hot-Loop Zero-Allocation & Retained Scratch Buffers**:
  - Eliminated per-agent dynamic memory allocations in `NavGraph.collectWithinRadiusBuf` by retaining reusable Dijkstra scratch buffers (`scratch_best`, `scratch_pq`, `scratch_out`).
  - Zero heap allocations per tick in `Engine.tick` across any citizen population size.
- [x] **Configurable Batch Pruning**:
  - Introduced `prune_interval` in `Engine.Config` and batch prune passes in `DensityField`, stabilizing memory and preventing per-tick hash table churn.
- [x] **Academic Megafortress Scale Validation (`VALIDATION 5`)**:
  - Test suite validating 210 citizens operating simultaneously across 50 Z-levels.
  - Verified 50-story vertical stairwell continuity, zero dropped observations, proper transit vs destination attribution, and bounded memory with zero leaks under `std.testing.allocator`.
- [x] **Mock Stream Simulation Harness (`tools/mock_stream.py`)**:
  - Standalone multi-Z mock streamer simulating 200+ citizens across 50 Z-levels with live map geometry for testing without running Dwarf Fortress.

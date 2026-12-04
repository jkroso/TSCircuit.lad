# TSCircuit.lad

Interactive **TSCircuit** PCB & circuit board design extension for [Ladder](https://github.com/jkroso/Ladder).

## Features

- **First-class circuit files** — Opens `.circuit.tsx`, `.circuit`, and `.tscircuit` files directly in an interactive PCB / Schematic / Assembly / 3D viewer, with full Ladder view-level navigation (`⌘E` between Circuit Board, syntax-highlighted Text, Hex, and Bits) and breadcrumb previews. Plain `.tsx` files remain untouched.
- **Embedded Markdown blocks** — Write ```` ```tscircuit ```` or ```` ```circuit ```` fenced blocks inside any Markdown document (either a full parametric TSX component or a bare `<board>...</board>` snippet), or insert a starter board via **Insert → Circuit Board**.
- **Parametric boards + live Ladder sheet binding** — Export destructured props (`export default ({ width = 40, leds = 4, vcc = 5 }) => ...`) to edit parameters from the **Params** drawer or drive them live from Ladder `sheet` blocks and inline sums on the same page.
- **Interactive 2D PCB, Schematic, Assembly & 3D GLB** — Pan/zoom 2D PCB and Schematic views with component hover tooltips, click-to-inspect, double-click jump-to-source, `R` to rotate 90°, and drag-to-move components with surgical `pcbX`/`pcbY` or `schX`/`schY` TSX source rewrites. Switch to **3D** for on-demand glTF/GLB PCB previews.
- **Ladder Sheets, Inline Sums & Live BOM Tables** — Compiled blocks expose board metrics under a `NamedTuple` named after the board title (e.g. `blinky.width`, `blinky.height`, `blinky.area`, `blinky.parts`, `blinky.traces`, `blinky.errors`) plus a Bill of Materials table with one row for each kind of part (`Qty`, `Parts` such as `R1–R5`, `Type`, `Value`, `Footprint`) that Ladder filters and charts can read: put a ```` ```filter ```` block with `from: <heading over the board>` under it.
- **Manufacturing & ECAD Exports** — Export **PCB SVG**, **Schematic SVG**, **Assembly SVG**, **3D GLB**, **Gerbers + Excellon Drills (ZIP)**, **KiCad PCB** (`.kicad_pcb`), **KiCad Schematic** (`.kicad_sch`), **BOM CSV**, **Circuit JSON**, and **PNG**.
- **Works with Ladder's agent** — When the window shows a board, the agent beside it gets functions that read the board (`parts`, `nets`, `checks`, `parameters`, `source`) and change it in the window as the Properties panel does (`move!`, `rotate!`, `value!`, `set!`, `size!`, …), with ⌘Z to take each change back. `reference(shown)` gives the agent tscircuit's own skill for writing board code: see `agent.jl`. `skill/` is a copy of [tscircuit/skill](https://github.com/tscircuit/skill) (MIT) at `a1c8ef7`, without its `tsci` scripts. To update it, copy a newer checkout over `skill/`, leaving out `.git`, `docs` and `scripts`.
- **Zero-cost startup** — The persistent Node.js/Bun compiler worker spawns lazily on the first circuit file or block, never at Ladder startup.

## Installation in Ladder

1. Open Ladder's command palette (`⌘⇧P`) and run **Install Extension**.
2. Choose **TSCircuit.lad** (`jkroso/TSCircuit.lad`), or add it under `## Extensions` in your Ladder `startup.md`.

## Requirements

- **Node.js** or **Bun** available in `PATH`, `/opt/homebrew/bin`, or `/usr/local/bin`.
- Worker npm dependencies in `worker/node_modules`. If not yet installed, click **Install TSCircuit Compiler** in the setup banner or run **Install TSCircuit Compiler** from the command palette.

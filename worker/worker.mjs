import fs from "node:fs";
import path from "node:path";
import readline from "node:readline";
import crypto from "node:crypto";
import React from "react";
import * as JsxRuntime from "react/jsx-runtime";
import { transform } from "sucrase";
import { Circuit } from "@tscircuit/core";
import {
  convertCircuitJsonToPcbSvg,
  convertCircuitJsonToSchematicSvg,
  convertCircuitJsonToAssemblySvg,
} from "circuit-to-svg";
import { convertCircuitJsonToGltf } from "circuit-json-to-gltf";
import {
  convertCircuitJsonToGerberFiles,
  convertCircuitJsonToExcellonDrillCommands,
  stringifyExcellonDrill,
} from "circuit-json-to-gerber";
import {
  CircuitJsonToKicadPcbConverter,
  CircuitJsonToKicadSchConverter,
} from "circuit-json-to-kicad";
import {
  convertCircuitJsonToBomRows,
  convertBomRowsToCsv,
} from "circuit-json-to-bom-csv";
import { runAllChecks } from "@tscircuit/checks";
import JSZip from "jszip";

// Keep stdout strictly reserved for JSON-lines RPC messages.
const writeLine = (obj) => {
  process.stdout.write(JSON.stringify(obj) + "\n");
};
console.log = (...args) => console.error(...args);
console.info = (...args) => console.error(...args);
console.debug = (...args) => console.error(...args);

const sha256Hex = (s) => crypto.createHash("sha256").update(s).digest("hex");

// Info-only warnings that are normal for minimal snippets and shouldn't turn the status pill red/amber.
const ADVISORY_WARNING_TYPES = new Set([
  "schematic_missing_sheet_warning",
  "source_missing_manufacturer_part_number_warning",
  "source_unnamed_trace_warning",
]);

function stripCommentsForScan(src) {
  let out = "";
  let i = 0;
  let inStr = null;
  while (i < src.length) {
    const ch = src[i];
    const next = src[i + 1];
    if (inStr) {
      out += ch;
      if (ch === "\\" && i + 1 < src.length) {
        out += next;
        i += 2;
        continue;
      }
      if (ch === inStr) inStr = null;
      i += 1;
      continue;
    }
    if (ch === '"' || ch === "'" || ch === "`") {
      inStr = ch;
      out += ch;
      i += 1;
      continue;
    }
    if (ch === "/" && next === "/") {
      while (i < src.length && src[i] !== "\n") {
        out += " ";
        i += 1;
      }
      continue;
    }
    if (ch === "/" && next === "*") {
      out += "  ";
      i += 2;
      while (i < src.length && !(src[i] === "*" && src[i + 1] === "/")) {
        out += src[i] === "\n" ? "\n" : " ";
        i += 1;
      }
      if (i < src.length) {
        out += "  ";
        i += 2;
      }
      continue;
    }
    out += ch;
    i += 1;
  }
  return out;
}

/**
 * Extract destructured default parameters from `export default ({ a = 1, b = "1k" } = {}) => ...`
 * or `export default function Board({ a = 1 } = {}) { ... }`.
 */
function extractParams(source) {
  const clean = stripCommentsForScan(source);
  const m = clean.match(
    /export\s+default\s+(?:function(?:\s+[A-Za-z_$][A-Za-z0-9_$]*)?\s*)?\(\s*\{([\s\S]*?)\}/
  );
  if (!m) return [];
  const body = m[1];
  const params = [];
  // Split top-level commas inside `{ ... }`
  const entries = [];
  let cur = "";
  let depth = 0;
  let str = null;
  for (let i = 0; i < body.length; i++) {
    const ch = body[i];
    if (str) {
      cur += ch;
      if (ch === "\\" && i + 1 < body.length) {
        cur += body[++i];
      } else if (ch === str) {
        str = null;
      }
      continue;
    }
    if (ch === '"' || ch === "'" || ch === "`") {
      str = ch;
      cur += ch;
      continue;
    }
    if (ch === "(" || ch === "[" || ch === "{") depth++;
    else if (ch === ")" || ch === "]" || ch === "}") depth = Math.max(0, depth - 1);
    if (ch === "," && depth === 0) {
      entries.push(cur.trim());
      cur = "";
    } else {
      cur += ch;
    }
  }
  if (cur.trim()) entries.push(cur.trim());

  for (const entry of entries) {
    const pm = entry.match(/^([A-Za-z_$][A-Za-z0-9_$]*)(?:\s*=\s*([\s\S]+))?$/);
    if (!pm) continue;
    const name = pm[1];
    const raw = (pm[2] || "").trim();
    let kind = "string";
    let value = "";
    if (!raw) {
      kind = "string";
      value = "";
    } else if (raw === "true" || raw === "false") {
      kind = "boolean";
      value = raw === "true";
    } else if (/^[+-]?(?:\d+\.?\d*|\.\d+)$/.test(raw)) {
      kind = "number";
      value = Number(raw);
    } else if (
      (raw.startsWith('"') && raw.endsWith('"')) ||
      (raw.startsWith("'") && raw.endsWith("'"))
    ) {
      kind = "string";
      value = raw.slice(1, -1);
    } else {
      kind = "expr";
      value = raw;
    }
    params.push({ name, kind, defaultValue: value, rawDefault: raw });
  }
  return params;
}

/**
 * Find 1-based line numbers and UTF-8 byte spans for named JSX component tags `<tag ... name="R1" ...>`.
 */
function findComponentSpans(source) {
  const spans = new Map();
  const re = /<([a-z][a-z0-9_-]*)\b([^<>]*?)\/?>/gi;
  let m;
  while ((m = re.exec(source)) !== null) {
    const tag = m[1].toLowerCase();
    const attrs = m[2];
    const nm = attrs.match(/\bname\s*=\s*(?:"([^"]+)"|'([^']+)')/);
    if (!nm) continue;
    const compName = nm[1] ?? nm[2];
    if (!compName || spans.has(compName)) continue;
    const startChar = m.index;
    const endChar = m.index + m[0].length;
    const prefix = source.slice(0, startChar);
    const line = prefix.split("\n").length;
    const spanStart = Buffer.byteLength(prefix, "utf8");
    const spanEnd = spanStart + Buffer.byteLength(m[0], "utf8");
    spans.set(compName, { tag, line, spanStart, spanEnd });
  }
  return spans;
}

function findBoardSpan(source) {
  const m = /<board\b([^<>]*?)>/i.exec(source);
  if (!m) return { line: 1, spanStart: 0, spanEnd: 0 };
  const prefix = source.slice(0, m.index);
  const line = prefix.split("\n").length;
  const spanStart = Buffer.byteLength(prefix, "utf8");
  const spanEnd = spanStart + Buffer.byteLength(m[0], "utf8");
  return { line, spanStart, spanEnd };
}

function prepareSource(rawSource) {
  const trimmed = rawSource.trim();
  if (!trimmed) {
    return { code: "", wrapped: false, isJson: false };
  }
  if (trimmed.startsWith("[")) {
    return { code: trimmed, wrapped: false, isJson: true };
  }
  const hasExport = /\bexport\s+default\b/.test(trimmed);
  if (!hasExport && trimmed.startsWith("<")) {
    return {
      code: `export default () => (\n${rawSource}\n);\n`,
      wrapped: true,
      isJson: false,
    };
  }
  return { code: rawSource, wrapped: false, isJson: false };
}

async function evaluateToCircuitJson(rawSource, props = {}) {
  const prep = prepareSource(rawSource);
  if (!prep.code) {
    throw new Error("Empty circuit source");
  }
  if (prep.isJson) {
    const parsed = JSON.parse(prep.code);
    if (!Array.isArray(parsed)) {
      throw new Error("Circuit JSON must be a JSON array");
    }
    return parsed;
  }

  let transformed;
  try {
    transformed = transform(prep.code, {
      transforms: ["typescript", "jsx", "imports"],
      jsxRuntime: "automatic",
      production: true,
      filePath: "circuit.tsx",
    }).code;
  } catch (err) {
    const msg = err?.message || String(err);
    const loc = err?.loc;
    const e = new Error(msg);
    if (loc && typeof loc.line === "number") {
      e.line = Math.max(1, loc.line - (prep.wrapped ? 1 : 0));
      e.col = typeof loc.column === "number" ? loc.column : 0;
    }
    e.code = "E_SYNTAX";
    throw e;
  }

  const mod = { exports: {} };
  const localRequire = (id) => {
    if (id === "react") return React;
    if (id === "react/jsx-runtime" || id === "react/jsx-dev-runtime") return JsxRuntime;
    if (id === "@tscircuit/core") return { Circuit };
    throw new Error(`Unsupported import "${id}" in offline worker`);
  };

  let exported;
  try {
    const runner = new Function("exports", "module", "require", "React", transformed);
    runner(mod.exports, mod, localRequire, React);
    exported = mod.exports.default ?? mod.exports;
  } catch (err) {
    const e = new Error(err?.message || String(err));
    e.code = "E_EVAL";
    throw e;
  }

  let element;
  try {
    if (typeof exported === "function") {
      element = exported(props && typeof props === "object" ? props : {});
    } else if (React.isValidElement(exported)) {
      element = exported;
    } else {
      throw new Error("Circuit file must default-export a React/TSX component or <board> element");
    }
  } catch (err) {
    const e = new Error(err?.message || String(err));
    e.code = "E_RENDER";
    throw e;
  }

  const circuit = new Circuit();
  circuit.add(element);
  await circuit.renderUntilSettled();
  return circuit.getCircuitJson();
}

/**
 * Normalize circuit-to-svg output so macOS CoreSVG (NSImage) and browsers render identically:
 * - Replace `fill="transparent"` with `fill="none"` (CoreSVG draws `transparent` as opaque dark grey)
 * - Split `paint-order="stroke"` text into a stroke-only halo `<text>` behind a crisp fill-only `<text>`
 * - Bake `dominant-baseline` vertical offsets into numeric `y` (CoreSVG ignores `dominant-baseline`)
 */
function normalizeSvgForRaster(svg) {
  if (!svg || typeof svg !== "string") return svg;
  let out = svg.replace(/(\s)fill="transparent"/gi, '$1fill="none"');
  out = out.replace(/<text\b([^>]*\bpaint-order="stroke"[^>]*)>([\s\S]*?)<\/text>/gi, (_, attrs, inner) => {
    const clean = attrs.replace(/\s*\bpaint-order="[^"]*"/gi, "");
    const haloAttrs = clean.replace(/(\s)fill="[^"]*"/gi, '$1fill="none"');
    const fgAttrs = clean
      .replace(/\s*\bstroke="[^"]*"/gi, "")
      .replace(/\s*\bstroke-width="[^"]*"/gi, "");
    return `<text${haloAttrs}>${inner}</text><text${fgAttrs}>${inner}</text>`;
  });
  out = out.replace(/<text\b([^>]*\bdominant-baseline="([^"]+)"[^>]*)>/gi, (_, attrs, dbRaw) => {
    const db = dbRaw.toLowerCase().trim();
    const factor =
      db === "central" || db === "middle"
        ? 0.35
        : db === "hanging" || db === "text-before-edge" || db === "text-top"
          ? 0.8
          : db === "ideographic"
            ? -0.15
            : 0.0;
    let next = attrs.replace(/\s*\bdominant-baseline="[^"]*"/gi, "");
    if (factor !== 0.0) {
      const fsMatch = next.match(/(?:\s)font-size="([0-9.]+)/i);
      const fontSize = fsMatch ? Number(fsMatch[1]) : 14;
      if (Number.isFinite(fontSize) && fontSize > 0) {
        next = next.replace(/(\s)y="([-+]?[0-9.]+)"/i, (m, sp, yStr) => {
          const y = Number(yStr);
          return Number.isFinite(y) ? `${sp}y="${(y + factor * fontSize).toFixed(4)}"` : m;
        });
      }
    }
    return `<text${next}>`;
  });
  return out;
}

function ensureSvgViewBox(rawSvg) {
  if (!rawSvg || typeof rawSvg !== "string") return { svg: "", viewBox: [0, 0, 800, 600] };
  const svg = normalizeSvgForRaster(rawSvg);
  const tagMatch = svg.match(/<svg\b[^>]*>/i);
  if (!tagMatch) return { svg, viewBox: [0, 0, 800, 600] };
  const tag = tagMatch[0];
  const vbMatch = tag.match(/\bviewBox="([^"]+)"/i);
  if (vbMatch) {
    const nums = vbMatch[1].trim().split(/[\s,]+/).map(Number);
    if (nums.length === 4 && nums.every(Number.isFinite)) {
      return { svg, viewBox: nums };
    }
  }
  const wm = tag.match(/\bwidth="([0-9.]+)"/i);
  const hm = tag.match(/\bheight="([0-9.]+)"/i);
  const w = wm ? Number(wm[1]) : 800;
  const h = hm ? Number(hm[1]) : 600;
  const viewBox = [0, 0, Number.isFinite(w) && w > 0 ? w : 800, Number.isFinite(h) && h > 0 ? h : 600];
  const patchedTag = tag.replace(/<svg\b/i, `<svg viewBox="0 0 ${viewBox[2]} ${viewBox[3]}"`);
  return {
    svg: svg.slice(0, tagMatch.index) + patchedTag + svg.slice(tagMatch.index + tag.length),
    viewBox,
  };
}

function parseSchematicTransform(svg) {
  const m = svg.match(/data-real-to-screen-transform="matrix\(([^)]+)\)"/i);
  if (!m) return null;
  const nums = m[1].split(/[\s,]+/).map(Number);
  if (nums.length === 6 && nums.every(Number.isFinite)) {
    return nums; // [a, b, c, d, e, f]
  }
  return null;
}

function parseBoundaryTransform(svg, board, className) {
  const re = new RegExp(`<rect[^>]*class="${className}"[^>]*>`, "i");
  const m = svg.match(re);
  if (!m || !board || !(board.width > 0) || !(board.height > 0)) return null;
  const tag = m[0];
  const rx = Number(tag.match(/\sx="([^"]+)"/)?.[1]);
  const ry = Number(tag.match(/\sy="([^"]+)"/)?.[1]);
  const rw = Number(tag.match(/\swidth="([^"]+)"/)?.[1]);
  const rh = Number(tag.match(/\sheight="([^"]+)"/)?.[1]);
  if (![rx, ry, rw, rh].every(Number.isFinite) || rw <= 0 || rh <= 0) return null;
  const scale = Math.min(rw / board.width, rh / board.height);
  const cx = board.center?.x ?? 0;
  const cy = board.center?.y ?? 0;
  const e = rx + rw / 2 - cx * scale;
  const f = ry + rh / 2 + cy * scale;
  return [scale, 0, 0, -scale, e, f];
}

function formatComponentValue(sc) {
  if (!sc) return "";
  if (sc.display_resistance) return String(sc.display_resistance);
  if (sc.display_capacitance) return String(sc.display_capacitance);
  if (sc.display_inductance) return String(sc.display_inductance);
  if (sc.display_value) return String(sc.display_value);
  if (sc.resistance !== undefined) return `${sc.resistance}Ω`;
  if (sc.capacitance !== undefined) return `${sc.capacitance}F`;
  if (sc.inductance !== undefined) return `${sc.inductance}H`;
  if (sc.color) return String(sc.color);
  return "";
}

function extractTitle(source, cj) {
  const board = cj.find((x) => x.type === "source_board" || x.type === "pcb_board");
  if (board?.title) return String(board.title);
  const bm = source.match(/<board\b[^>]*\b(?:title|name)\s*=\s*(?:"([^"]+)"|'([^']+)')/i);
  if (bm) return String(bm[1] ?? bm[2]);
  const fn = source.match(/export\s+default\s+function\s+([A-Za-z_$][A-Za-z0-9_$]*)/);
  if (fn) return fn[1];
  return "";
}

async function buildCompilePayload(rawSource, options = {}) {
  const props = options?.props && typeof options.props === "object" ? options.props : {};
  const sourceHash = sha256Hex(rawSource + "\0" + JSON.stringify(props));
  const params = extractParams(rawSource);
  const spans = findComponentSpans(rawSource);
  const boardSpan = findBoardSpan(rawSource);

  let cj;
  try {
    cj = await evaluateToCircuitJson(rawSource, props);
  } catch (err) {
    return {
      ok: false,
      source_hash: sourceHash,
      title: "",
      params,
      board: null,
      pcb_svg: "",
      pcb_view_box: [0, 0, 800, 600],
      pcb_transform: null,
      schematic_svg: "",
      schematic_view_box: [0, 0, 1200, 600],
      schematic_transform: null,
      assembly_svg: "",
      assembly_view_box: [0, 0, 800, 600],
      assembly_transform: null,
      components: [],
      nets: [],
      bom: [],
      diagnostics: [
        {
          severity: "error",
          code: err.code || "E_COMPILE",
          message: err.message || String(err),
          line: err.line || 0,
          col: err.col || 0,
          hint: "",
        },
      ],
      trace_count: 0,
      via_count: 0,
      pad_count: 0,
    };
  }

  const pcbBoard = cj.find((x) => x.type === "pcb_board") || null;
  const boardInfo = pcbBoard
    ? {
        width: Number(pcbBoard.width ?? 0),
        height: Number(pcbBoard.height ?? 0),
        thickness: Number(pcbBoard.thickness ?? 1.6),
        num_layers: Number(pcbBoard.num_layers ?? 2),
        material: String(pcbBoard.material ?? "fr4"),
        center_x: Number(pcbBoard.center?.x ?? 0),
        center_y: Number(pcbBoard.center?.y ?? 0),
        line: boardSpan.line,
        span_start: boardSpan.spanStart,
        span_end: boardSpan.spanEnd,
      }
    : null;

  let rawPcbSvg = "";
  let rawSchSvg = "";
  let rawAsmSvg = "";
  try {
    rawPcbSvg = convertCircuitJsonToPcbSvg(cj, {
      matchBoardAspectRatio: true,
      drawPaddingOutsideBoard: true,
    });
  } catch (e) {
    console.error("PCB SVG render failed:", e?.message || e);
  }
  try {
    rawSchSvg = convertCircuitJsonToSchematicSvg(cj, { grid: true });
  } catch (e) {
    console.error("Schematic SVG render failed:", e?.message || e);
  }
  try {
    rawAsmSvg = convertCircuitJsonToAssemblySvg(cj);
  } catch (e) {
    console.error("Assembly SVG render failed:", e?.message || e);
  }

  const pcbSvgNorm = ensureSvgViewBox(rawPcbSvg);
  const schSvgNorm = ensureSvgViewBox(rawSchSvg);
  const asmSvgNorm = ensureSvgViewBox(rawAsmSvg);

  const pcbTransform = parseBoundaryTransform(pcbSvgNorm.svg, pcbBoard, "pcb-boundary");
  const schTransform = parseSchematicTransform(schSvgNorm.svg);
  const asmTransform = parseBoundaryTransform(asmSvgNorm.svg, pcbBoard, "assembly-boundary");

  // Build component list joining source_component + pcb_component + schematic_component
  const sourceById = new Map();
  for (const el of cj) {
    if (el.type === "source_component") sourceById.set(el.source_component_id, el);
  }
  const pcbBySource = new Map();
  for (const el of cj) {
    if (el.type === "pcb_component") pcbBySource.set(el.source_component_id, el);
  }
  const schBySource = new Map();
  for (const el of cj) {
    if (el.type === "schematic_component") schBySource.set(el.source_component_id, el);
  }

  let bomRows = [];
  try {
    bomRows = (await convertCircuitJsonToBomRows({ circuitJson: cj })) || [];
  } catch (e) {
    console.error("BOM conversion failed:", e?.message || e);
  }
  const bomByDesignator = new Map();
  for (const r of bomRows) {
    if (r?.designator) bomByDesignator.set(String(r.designator), r);
  }

  const components = [];
  for (const [sid, sc] of sourceById.entries()) {
    const pc = pcbBySource.get(sid);
    const sh = schBySource.get(sid);
    const name = String(sc.name ?? sid);
    const span = spans.get(name);
    const bom = bomByDesignator.get(name);
    components.push({
      id: sid,
      name,
      ftype: String(sc.ftype ?? span?.tag ?? "component"),
      value: formatComponentValue(sc) || String(bom?.value ?? bom?.comment ?? ""),
      footprint: String(bom?.footprint ?? ""),
      layer: String(pc?.layer ?? "top"),
      pcb_x: Number(pc?.center?.x ?? 0),
      pcb_y: Number(pc?.center?.y ?? 0),
      pcb_w: Number(pc?.width ?? 0),
      pcb_h: Number(pc?.height ?? 0),
      pcb_rotation: Number(pc?.rotation ?? 0),
      has_pcb: Boolean(pc),
      sch_x: Number(sh?.center?.x ?? 0),
      sch_y: Number(sh?.center?.y ?? 0),
      sch_w: Number(sh?.size?.width ?? 1.0),
      sch_h: Number(sh?.size?.height ?? 1.0),
      has_sch: Boolean(sh),
      mpn: String(sc.manufacturer_part_number ?? ""),
      line: span?.line ?? 0,
      span_start: span?.spanStart ?? 0,
      span_end: span?.spanEnd ?? 0,
    });
  }

  // Extract nets
  const netSet = new Map();
  for (const el of cj) {
    if (el.type === "source_net") {
      const n = String(el.name ?? el.source_net_id);
      netSet.set(n, (netSet.get(n) || 0) + 1);
    }
  }
  const nets = [...netSet.entries()].map(([name, connections]) => ({ name, connections }));

  // Collect diagnostics from Circuit JSON + @tscircuit/checks
  const diagnostics = [];
  const seenDiag = new Set();
  const pushDiag = (severity, code, message, line = 0, hint = "") => {
    const key = `${severity}|${code}|${message}`;
    if (seenDiag.has(key)) return;
    seenDiag.add(key);
    diagnostics.push({ severity, code, message, line, col: 0, hint });
  };

  for (const el of cj) {
    const t = String(el.type || "");
    if (t.endsWith("_error") || t.includes("error")) {
      const compName = el.source_component_id ? sourceById.get(el.source_component_id)?.name : null;
      const line = compName ? spans.get(compName)?.line ?? 0 : 0;
      pushDiag("error", String(el.error_type || t), String(el.message || t), line);
    } else if (t.endsWith("_warning") || t.includes("warning")) {
      const wtype = String(el.warning_type || t);
      const sev = ADVISORY_WARNING_TYPES.has(wtype) ? "info" : "warning";
      const compName = el.source_component_id ? sourceById.get(el.source_component_id)?.name : null;
      const line = compName ? spans.get(compName)?.line ?? 0 : 0;
      pushDiag(sev, wtype, String(el.message || wtype), line);
    }
  }

  try {
    const checks = (await runAllChecks(cj)) || [];
    for (const c of checks) {
      const t = String(c?.type || c?.error_type || "drc_check");
      const sev = t.includes("warning") ? "warning" : "error";
      pushDiag(sev, t, String(c?.message || t), 0);
    }
  } catch (e) {
    console.error("DRC checks failed:", e?.message || e);
  }

  const bom = bomRows.map((r) => ({
    designator: String(r?.designator ?? ""),
    value: String(r?.value ?? r?.comment ?? ""),
    footprint: String(r?.footprint ?? ""),
    comment: String(r?.comment ?? ""),
    quantity: Number(r?.quantity ?? 1),
  }));

  const traceCount = cj.filter((x) => x.type === "pcb_trace").length;
  const viaCount = cj.filter((x) => x.type === "pcb_via").length;
  const padCount = cj.filter((x) => x.type === "pcb_smtpad" || x.type === "pcb_plated_hole").length;

  return {
    ok: true,
    source_hash: sourceHash,
    title: extractTitle(rawSource, cj),
    params,
    board: boardInfo,
    pcb_svg: pcbSvgNorm.svg,
    pcb_view_box: pcbSvgNorm.viewBox,
    pcb_transform: pcbTransform,
    schematic_svg: schSvgNorm.svg,
    schematic_view_box: schSvgNorm.viewBox,
    schematic_transform: schTransform,
    assembly_svg: asmSvgNorm.svg,
    assembly_view_box: asmSvgNorm.viewBox,
    assembly_transform: asmTransform,
    components,
    nets,
    bom,
    diagnostics,
    trace_count: traceCount,
    via_count: viaCount,
    pad_count: padCount,
  };
}

async function buildGlbBuffer(rawSource, options = {}) {
  const props = options?.props && typeof options.props === "object" ? options.props : {};
  const cj = await evaluateToCircuitJson(rawSource, props);
  const glb = await convertCircuitJsonToGltf(cj, { format: "glb" });
  if (glb instanceof ArrayBuffer) return Buffer.from(glb);
  if (Buffer.isBuffer(glb)) return glb;
  if (glb instanceof Uint8Array) return Buffer.from(glb.buffer, glb.byteOffset, glb.byteLength);
  throw new Error("Unexpected GLB output type from circuit-json-to-gltf");
}

async function handleExport(req) {
  const source = String(req.source ?? "");
  const outPath = String(req.path ?? "");
  const format = String(req.format ?? "").toLowerCase();
  const options = req.options || {};
  const props = options?.props && typeof options.props === "object" ? options.props : {};
  if (!outPath) throw new Error("Export path is required");
  fs.mkdirSync(path.dirname(path.resolve(outPath)), { recursive: true });

  const cj = await evaluateToCircuitJson(source, props);

  if (format === "pcb-svg" || format === "svg") {
    const { svg } = ensureSvgViewBox(
      convertCircuitJsonToPcbSvg(cj, { matchBoardAspectRatio: true, drawPaddingOutsideBoard: true })
    );
    fs.writeFileSync(outPath, svg, "utf8");
  } else if (format === "schematic-svg" || format === "sch-svg") {
    const { svg } = ensureSvgViewBox(convertCircuitJsonToSchematicSvg(cj, { grid: true }));
    fs.writeFileSync(outPath, svg, "utf8");
  } else if (format === "assembly-svg") {
    const { svg } = ensureSvgViewBox(convertCircuitJsonToAssemblySvg(cj));
    fs.writeFileSync(outPath, svg, "utf8");
  } else if (format === "glb") {
    const buf = await buildGlbBuffer(source, options);
    fs.writeFileSync(outPath, buf);
  } else if (format === "gerbers" || format === "zip") {
    const gerbers = convertCircuitJsonToGerberFiles(cj);
    const zip = new JSZip();
    for (const [name, content] of Object.entries(gerbers)) {
      zip.file(name, String(content));
    }
    try {
      const pth = convertCircuitJsonToExcellonDrillCommands({ circuitJson: cj, is_plated: true });
      if (pth?.length) zip.file("drill-PTH.drl", stringifyExcellonDrill(pth));
      const npth = convertCircuitJsonToExcellonDrillCommands({ circuitJson: cj, is_plated: false });
      if (npth?.length) zip.file("drill-NPTH.drl", stringifyExcellonDrill(npth));
    } catch (e) {
      console.error("Drill export warning:", e?.message || e);
    }
    const buf = await zip.generateAsync({ type: "nodebuffer" });
    fs.writeFileSync(outPath, buf);
  } else if (format === "kicad-pcb" || format === "kicad_pcb") {
    const conv = new CircuitJsonToKicadPcbConverter(cj);
    conv.runUntilFinished();
    fs.writeFileSync(outPath, conv.getOutputString(), "utf8");
  } else if (format === "kicad-sch" || format === "kicad_sch") {
    const conv = new CircuitJsonToKicadSchConverter(cj);
    conv.runUntilFinished();
    fs.writeFileSync(outPath, conv.getOutputString(), "utf8");
  } else if (format === "bom" || format === "csv") {
    const rows = await convertCircuitJsonToBomRows({ circuitJson: cj });
    const csv = convertBomRowsToCsv(rows);
    fs.writeFileSync(outPath, csv, "utf8");
  } else if (format === "json" || format === "circuit-json") {
    fs.writeFileSync(outPath, JSON.stringify(cj, null, 2), "utf8");
  } else {
    throw new Error(`Unsupported export format: ${format}`);
  }

  return { path: path.resolve(outPath), format };
}

async function handleRequest(req) {
  const op = String(req.op || "");
  if (op === "ping") {
    return { pong: true, runtime: typeof Bun !== "undefined" ? "bun" : "node" };
  }
  if (op === "compile") {
    return await buildCompilePayload(String(req.source ?? ""), req.options || {});
  }
  if (op === "compile_glb") {
    const buf = await buildGlbBuffer(String(req.source ?? ""), req.options || {});
    return {
      glb_base64: buf.toString("base64"),
      byte_length: buf.length,
    };
  }
  if (op === "export") {
    return await handleExport(req);
  }
  throw new Error(`Unknown worker op: ${op}`);
}

const rl = readline.createInterface({ input: process.stdin, crlfDelay: Infinity });
let chain = Promise.resolve();

rl.on("line", (line) => {
  const trimmed = line.trim();
  if (!trimmed) return;
  chain = chain.then(async () => {
    let req;
    try {
      req = JSON.parse(trimmed);
    } catch (err) {
      writeLine({ id: 0, ok: false, error: `Invalid JSON request: ${err.message}` });
      return;
    }
    const id = req.id ?? 0;
    try {
      const data = await handleRequest(req);
      writeLine({ id, ok: true, data });
    } catch (err) {
      writeLine({ id, ok: false, error: err?.message || String(err) });
    }
  });
});

rl.on("close", () => {
  chain.finally(() => process.exit(0));
});

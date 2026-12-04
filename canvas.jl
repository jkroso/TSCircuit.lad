@use "github.com/jkroso/Prospects.jl" @def
@use "github.com/jkroso/MiniFB.jl" KeyPress KeyRelease MouseMove Keys onkey onmouse onscroll
@use "github.com/jkroso/MiniFB.jl/skia" sk_color measure_text
@use "github.com/jkroso/UI.jl" Box SemanticUI ConcreteRect GrowType width height px describe draw focus handled window_of ishovered cursor with_clip image_source skia_font onpinch MouseScroll Pinch
@use Skia
@use SHA: sha256
@use Colors: @colorant_str, RGBA
@use "./model" ComponentInfo CircuitResult
@use "./source_edit" can_move_component rewrite_component_pcb_pos rewrite_component_sch_pos snap_coord format_num
@use "./host" palette surface_back sans_font rasterize_svg forget_svg!

svg_cache_dir() = joinpath(tempdir(), "tscircuit_ladder_svg")
const SVG_BUCKETS = (1000, 1600, 2400, 3200)
const MAX_SVG_CACHE = 12
const FIT_PADDING = 20.0
const MIN_ZOOM = 0.2
const MAX_ZOOM = 16.0
const DOUBLE_CLICK_SEC = 0.35
const DRAG_PREVIEW_INTERVAL = 0.08
const HIT_MIN_PX = 12.0

const LINEAR_SAMPLING = Skia.sk_sampling_options_t(
  0, false, Skia.sk_cubic_resampler_t(0f0, 0f0),
  Skia.SK_FILTER_MODE_LINEAR, Skia.SK_MIPMAP_MODE_NONE,
)

px_val(v) = Float64(convert(px, v).value)
px_val(v::Real) = Float64(v)

@def mutable struct ComponentDrag
  comp::ComponentInfo = ComponentInfo()
  mode::Symbol = :pcb
  orig_source::String = ""
  orig_x::Float64 = 0.0
  orig_y::Float64 = 0.0
  cur_x::Float64 = 0.0
  cur_y::Float64 = 0.0
  start_screen::NTuple{2,Float64} = (0.0, 0.0)
  moved::Bool = false
  last_preview_at::Float64 = 0.0
  last_preview_src::String = ""
end

@def mutable struct CircuitCanvas <: SemanticUI
  result::Union{Nothing,CircuitResult} = nothing
  source::String = ""
  view_mode::Symbol = :pcb        # :pcb, :schematic, :assembly
  stale::Bool = false
  block_mode::Bool = false
  full::Bool = false
  pan_x::Float64 = 0.0
  pan_y::Float64 = 0.0
  zoom::Float64 = 1.0
  fit::Bool = true
  last_box::NTuple{4,Float64} = (0.0, 0.0, 0.0, 0.0)
  insets::NTuple{4,Float64} = (0.0, 0.0, 0.0, 0.0)
  selected_name::String = ""
  selected_board::Bool = false
  browser_hover_kind::Union{Nothing,Symbol} = nothing
  browser_hover_id::String = ""
  hover_comp::Union{Nothing,ComponentInfo} = nothing
  mouse_screen::NTuple{2,Float64} = (0.0, 0.0)
  drag::Union{Nothing,ComponentDrag} = nothing
  panning::Any = nothing
  last_click::NTuple{3,Float64} = (0.0, 0.0, 0.0)
  svg_file_key::String = ""
  svg_file_path::String = ""
  svg_files::Vector{String} = String[]
  svg_keys::Vector{String} = String[]
  on_select::Any = nothing
  on_jump_source::Any = nothing
  on_drag_preview::Any = nothing
  on_drag_commit::Any = nothing
end

# --- SVG rasterization cache -------------------------------------------------------------

bucket_side(req_px::Real) = begin
  r = Float64(req_px)
  for b in SVG_BUCKETS
    r <= b && return b
  end
  SVG_BUCKETS[end]
end

touch_lru!(list::Vector{String}, item::String, max_size::Int, on_evict) = begin
  idx = findfirst(==(item), list)
  idx !== nothing && deleteat!(list, idx)
  push!(list, item)
  while length(list) > max_size
    old = popfirst!(list)
    on_evict(old)
  end
  item
end

active_svg_and_box(res::Union{Nothing,CircuitResult}, mode::Symbol) = begin
  res === nothing && return ("", (0.0, 0.0, 800.0, 600.0), nothing)
  if mode === :schematic
    return (res.schematic_svg, res.schematic_view_box, res.schematic_transform)
  elseif mode === :assembly
    return (res.assembly_svg, res.assembly_view_box, res.assembly_transform)
  else
    return (res.pcb_svg, res.pcb_view_box, res.pcb_transform)
  end
end

ensure_svg_file!(c::CircuitCanvas, res::CircuitResult) = begin
  svg, _, _ = active_svg_and_box(res, c.view_mode)
  isempty(svg) && return ""
  h = (isempty(res.source_hash) ? bytes2hex(sha256(svg)) : res.source_hash) * ":" * String(c.view_mode)
  c.svg_file_key == h && isfile(c.svg_file_path) && return c.svg_file_path
  dir = svg_cache_dir()
  mkpath(dir)
  tag = first(bytes2hex(sha256(h)), 16)
  path = joinpath(dir, "circuit_$(string(objectid(c), base=16))_$(tag).svg")
  if !isfile(path)
    tmp = path * ".tmp.$(getpid())"
    write(tmp, svg)
    mv(tmp, path; force=true)
  end
  touch_lru!(c.svg_files, path, MAX_SVG_CACHE, old -> rm(old; force=true))
  c.svg_file_key = h
  c.svg_file_path = path
  path
end

svg_image_key(c::CircuitCanvas, res::CircuitResult, w_px::Real, h_px::Real) = begin
  path = ensure_svg_file!(c, res)
  isempty(path) && return nothing
  z = c.fit ? 1.0 : c.zoom
  side = bucket_side(max(Float64(w_px), Float64(h_px)) * z * 2.0)
  key = rasterize_svg(path, side)
  key === nothing && return nothing
  touch_lru!(c.svg_keys, String(key), MAX_SVG_CACHE, forget_svg!)
  key
end

set_canvas_result!(c::CircuitCanvas, res::Union{Nothing,CircuitResult}; stale::Bool=false) = begin
  if c.result !== res
    c.result = res
    c.hover_comp = nothing
  end
  c.stale = stale
  c
end

set_canvas_mode!(c::CircuitCanvas, mode::Symbol) = begin
  if c.view_mode !== mode
    c.view_mode = mode
    c.hover_comp = nothing
    c.drag = nothing
    c.fit = true
  end
  c
end

fit_view!(c::CircuitCanvas) = begin
  c.fit = true
  c.zoom = 1.0
  c.pan_x = 0.0
  c.pan_y = 0.0
  c
end

# --- Camera & coordinate transforms ------------------------------------------------------

svg_to_screen_transform(c::CircuitCanvas, bx::Float64, by::Float64, bw::Float64, bh::Float64) = begin
  _, vb, _ = active_svg_and_box(c.result, c.view_mode)
  vx, vy, vw, vh = vb
  vw <= 0.0 && (vw = 800.0)
  vh <= 0.0 && (vh = 600.0)
  top_in, right_in, bot_in, left_in = c.insets
  avail_x = bx + left_in + FIT_PADDING
  avail_y = by + top_in + FIT_PADDING
  avail_w = max(40.0, bw - left_in - right_in - 2.0 * FIT_PADDING)
  avail_h = max(40.0, bh - top_in - bot_in - 2.0 * FIT_PADDING)
  base_scale = min(avail_w / vw, avail_h / vh)
  cx = avail_x + avail_w / 2.0
  cy = avail_y + avail_h / 2.0
  if c.fit
    scale = base_scale
    ox = cx - (vw * scale) / 2.0
    oy = cy - (vh * scale) / 2.0
    return (scale, ox, oy, vx, vy, vw, vh)
  end
  scale = base_scale * c.zoom
  ox = cx - (vw * scale) / 2.0 + c.pan_x
  oy = cy - (vh * scale) / 2.0 + c.pan_y
  (scale, ox, oy, vx, vy, vw, vh)
end

world_to_svg(mat::NTuple{6,Float64}, wx::Float64, wy::Float64) =
  (mat[1] * wx + mat[3] * wy + mat[5], mat[2] * wx + mat[4] * wy + mat[6])

svg_to_world(mat::NTuple{6,Float64}, sx::Float64, sy::Float64) = begin
  det = mat[1] * mat[4] - mat[2] * mat[3]
  abs(det) < 1e-12 && return (0.0, 0.0)
  dx = sx - mat[5]
  dy = sy - mat[6]
  ((mat[4] * dx - mat[3] * dy) / det, (-mat[2] * dx + mat[1] * dy) / det)
end

world_to_screen(c::CircuitCanvas, mat::NTuple{6,Float64}, wx::Float64, wy::Float64, tr) = begin
  scale, ox, oy, vx, vy, _, _ = tr
  sx, sy = world_to_svg(mat, wx, wy)
  (ox + (sx - vx) * scale, oy + (sy - vy) * scale)
end

screen_to_world(c::CircuitCanvas, mat::NTuple{6,Float64}, px_x::Float64, px_y::Float64, tr) = begin
  scale, ox, oy, vx, vy, _, _ = tr
  sx = vx + (px_x - ox) / max(scale, 1e-9)
  sy = vy + (px_y - oy) / max(scale, 1e-9)
  svg_to_world(mat, sx, sy)
end

comp_screen_rect(c::CircuitCanvas, comp::ComponentInfo, mat::NTuple{6,Float64}, tr; override_pos=nothing) = begin
  scale = tr[1]
  wx, wy, ww, wh = if c.view_mode === :schematic
    comp.has_sch || return nothing
    x = override_pos === nothing ? comp.sch_x : override_pos[1]
    y = override_pos === nothing ? comp.sch_y : override_pos[2]
    (x, y, max(comp.sch_w, 0.5), max(comp.sch_h, 0.5))
  else
    comp.has_pcb || return nothing
    x = override_pos === nothing ? comp.pcb_x : override_pos[1]
    y = override_pos === nothing ? comp.pcb_y : override_pos[2]
    (x, y, max(comp.pcb_w, 0.8), max(comp.pcb_h, 0.8))
  end
  cx, cy = world_to_screen(c, mat, wx, wy, tr)
  rw = max(HIT_MIN_PX, abs(mat[1]) * ww * scale)
  rh = max(HIT_MIN_PX, abs(mat[4]) * wh * scale)
  (cx - rw / 2.0, cy - rh / 2.0, rw, rh)
end

hit_component(c::CircuitCanvas, sx::Float64, sy::Float64) = begin
  res = c.result
  res === nothing && return nothing
  _, _, mat = active_svg_and_box(res, c.view_mode)
  mat === nothing && return nothing
  bx, by, bw, bh = c.last_box
  (bw > 0.0 && bh > 0.0) || return nothing
  tr = svg_to_screen_transform(c, bx, by, bw, bh)
  best = nothing
  best_area = Inf
  for comp in res.components
    r = comp_screen_rect(c, comp, mat, tr)
    r === nothing && continue
    rx, ry, rw, rh = r
    pad = 4.0
    if rx - pad <= sx <= rx + rw + pad && ry - pad <= sy <= ry + rh + pad
      area = rw * rh
      if area < best_area
        best_area = area
        best = comp
      end
    end
  end
  best
end

zoom_at!(c::CircuitCanvas, factor::Real, mx::Float64, my::Float64) = begin
  bx, by, bw, bh = c.last_box
  (bw > 0.0 && bh > 0.0) || return c
  old_tr = svg_to_screen_transform(c, bx, by, bw, bh)
  old_scale, old_ox, old_oy, vx, vy, vw, vh = old_tr
  svg_x = vx + (mx - old_ox) / max(old_scale, 1e-9)
  svg_y = vy + (my - old_oy) / max(old_scale, 1e-9)

  new_zoom = clamp((c.fit ? 1.0 : c.zoom) * Float64(factor), MIN_ZOOM, MAX_ZOOM)
  c.fit = false
  c.zoom = new_zoom

  top_in, right_in, bot_in, left_in = c.insets
  avail_x = bx + left_in + FIT_PADDING
  avail_y = by + top_in + FIT_PADDING
  avail_w = max(40.0, bw - left_in - right_in - 2.0 * FIT_PADDING)
  avail_h = max(40.0, bh - top_in - bot_in - 2.0 * FIT_PADDING)
  base_scale = min(avail_w / vw, avail_h / vh)
  new_scale = base_scale * new_zoom
  cx = avail_x + avail_w / 2.0
  cy = avail_y + avail_h / 2.0
  base_ox = cx - (vw * new_scale) / 2.0
  base_oy = cy - (vh * new_scale) / 2.0
  c.pan_x = mx - (svg_x - vx) * new_scale - base_ox
  c.pan_y = my - (svg_y - vy) * new_scale - base_oy
  c
end

# --- Skia drawing helpers (matching ArchLang.lad) ----------------------------------------

sk_paint(colour, wide::Real=0.0) = begin
  p = Skia.sk_paint_new()
  Skia.sk_paint_set_antialias(p, true)
  Skia.sk_paint_set_color(p, sk_color(colour))
  Skia.sk_paint_set_style(p, wide > 0 ? Skia.SK_PAINT_STYLE_STROKE : Skia.SK_PAINT_STYLE_FILL)
  if wide > 0
    Skia.sk_paint_set_stroke_width(p, Float32(wide))
    Skia.sk_paint_set_stroke_join(p, Skia.SK_STROKE_JOIN_ROUND)
    Skia.sk_paint_set_stroke_cap(p, Skia.SK_STROKE_CAP_ROUND)
  end
  p
end

draw_round_rect(ctx, x, y, w, h, r; fill=nothing, stroke=nothing, wide=1.0, dashed=false) = begin
  path = Skia.sk_path_new()
  rect = Ref(Skia.sk_rect_t(Float32(x), Float32(y), Float32(x + w), Float32(y + h)))
  Skia.sk_path_add_rounded_rect(path, rect, Float32(r), Float32(r), Skia.SK_PATH_DIRECTION_CW)
  if fill !== nothing
    p = sk_paint(fill)
    Skia.sk_canvas_draw_path(ctx, path, p)
    Skia.sk_paint_delete(p)
  end
  if stroke !== nothing
    p = sk_paint(stroke, wide)
    if dashed
      dashes = Float32[6, 4]
      eff = Skia.sk_path_effect_create_dash(dashes, Cint(2), 0f0)
      Skia.sk_paint_set_path_effect(p, eff)
      Skia.sk_path_effect_unref(eff)
    end
    Skia.sk_canvas_draw_path(ctx, path, p)
    Skia.sk_paint_delete(p)
  end
  Skia.sk_path_delete(path)
end

draw_pill_badge(ctx, text::AbstractString, ax::Real, ay::Real, bounds::NTuple{4,Float64};
                bg=RGBA(0.11, 0.12, 0.14, 0.90), fg=colorant"white", font_size::Real=11.0) = begin
  isempty(text) && return
  sf = skia_font(sans_font(), px(font_size), "Semibold")
  tw = Float64(measure_text(sf, String(text))[1])
  pw = tw + 14.0
  ph = 21.0
  bx = clamp(Float64(ax) + 12.0, bounds[1] + 8.0, max(bounds[1] + 8.0, bounds[1] + bounds[3] - pw - 8.0))
  by = clamp(Float64(ay) - ph - 8.0, bounds[2] + 8.0, max(bounds[2] + 8.0, bounds[2] + bounds[4] - ph - 8.0))
  draw_round_rect(ctx, bx, by, pw, ph, 6.0; fill=bg)
  paint = sk_paint(fg)
  blob = Skia.sk_textblob_make_from_string(String(text), sf.raw, Skia.SK_TEXT_ENCODING_UTF8)
  if blob != C_NULL
    Skia.sk_canvas_draw_text_blob(ctx, blob, Float32(bx + 7.0), Float32(by + 14.5), paint)
    Skia.sk_textblob_unref(blob)
  end
  Skia.sk_paint_delete(paint)
end

draw_svg_image(ctx, img, src_w, src_h, dx, dy, dw, dh; alpha::UInt8=0xff) = begin
  paint = Skia.sk_paint_new()
  Skia.sk_paint_set_antialias(paint, true)
  alpha < 0xff && Skia.sk_paint_set_color(paint, sk_color(RGBA(1.0, 1.0, 1.0, Float64(alpha) / 255.0)))
  a = Ref(Skia.sk_rect_t(0f0, 0f0, Float32(src_w), Float32(src_h)))
  b = Ref(Skia.sk_rect_t(Float32(dx), Float32(dy), Float32(dx + dw), Float32(dy + dh)))
  Skia.sk_canvas_draw_image_rect(ctx, img, a, b, Ref(LINEAR_SAMPLING), paint, Skia.SRC_RECT_CONSTRAINT_FAST)
  Skia.sk_paint_delete(paint)
end

# --- UI.jl SemanticUI interface ----------------------------------------------------------

describe(::CircuitCanvas) = Box(width(grow=GrowType.Grow), height(grow=GrowType.Grow))

cursor(c::CircuitCanvas) = begin
  c.panning !== nothing && return :hand
  c.drag !== nothing && return :hand
  c.hover_comp !== nothing && return :hand
  :arrow
end

draw(ctx, size, ui::ConcreteRect, c::CircuitCanvas) = begin
  box = (px_val(ui.left), px_val(ui.top), px_val(ui.width), px_val(ui.height))
  c.last_box = box
  (box[3] > 0.0 && box[4] > 0.0) || return nothing
  pal = palette()

  with_clip(ctx, ui.left, ui.top, ui.width, ui.height) do
    draw_round_rect(ctx, box[1], box[2], box[3], box[4], 0.0; fill=surface_back())

    res = c.result
    if res === nothing
      sf = skia_font(sans_font(), 13px, "")
      msg = "Compiling circuit board…"
      tw = Float64(measure_text(sf, msg)[1])
      p = sk_paint(pal.dim)
      blob = Skia.sk_textblob_make_from_string(msg, sf.raw, Skia.SK_TEXT_ENCODING_UTF8)
      if blob != C_NULL
        Skia.sk_canvas_draw_text_blob(ctx, blob, Float32(box[1] + (box[3] - tw) / 2.0), Float32(box[2] + box[4] / 2.0), p)
        Skia.sk_textblob_unref(blob)
      end
      Skia.sk_paint_delete(p)
      return nothing
    end

    tr = svg_to_screen_transform(c, box[1], box[2], box[3], box[4])
    scale, ox, oy, _, _, vw, vh = tr
    dw = vw * scale
    dh = vh * scale

    key = svg_image_key(c, res, dw, dh)
    if key !== nothing
      src = image_source(key)
      if src !== nothing && src.raw != C_NULL
        draw_svg_image(ctx, src.raw, src.width, src.height, ox, oy, dw, dh;
                       alpha=c.stale ? UInt8(140) : UInt8(255))
      end
    end

    _, _, mat = active_svg_and_box(res, c.view_mode)
    if mat !== nothing
      hover_active = (window_of(c) === nothing || ishovered(c))
      acc = pal.accent

      # Highlight the board outline when hovered or selected in the browser (PCB / Assembly views)
      if c.view_mode in (:pcb, :assembly) && res.board !== nothing &&
         (c.browser_hover_kind === :board || c.selected_board)
        b = res.board
        bx1, by1 = world_to_screen(c, mat, b.center_x - b.width / 2.0, b.center_y + b.height / 2.0, tr)
        bx2, by2 = world_to_screen(c, mat, b.center_x + b.width / 2.0, b.center_y - b.height / 2.0, tr)
        rx, ry = min(bx1, bx2), min(by1, by2)
        rw, rh = abs(bx2 - bx1), abs(by2 - by1)
        is_bhov = c.browser_hover_kind === :board
        draw_round_rect(ctx, rx, ry, rw, rh, 3.0;
                        fill=RGBA(acc, is_bhov ? 0.12 : 0.06),
                        stroke=RGBA(acc, is_bhov ? 0.95 : 0.70),
                        wide=is_bhov ? 2.5 : 1.75)
      end

      browser_comp_rect = nothing
      browser_comp = nothing
      for comp in res.components
        is_sel = !isempty(c.selected_name) && comp.name == c.selected_name
        is_hov = hover_active && c.drag === nothing && c.hover_comp !== nothing && comp.name == c.hover_comp.name
        is_bhov = c.browser_hover_kind === :component && comp.name == c.browser_hover_id
        (is_sel || is_hov || is_bhov) || continue
        r = comp_screen_rect(c, comp, mat, tr)
        r === nothing && continue
        rx, ry, rw, rh = r
        pad = is_bhov ? 4.0 : 3.0
        draw_round_rect(ctx, rx - pad, ry - pad, rw + 2pad, rh + 2pad, 4.0;
                        fill=RGBA(acc, is_bhov ? 0.28 : is_sel ? 0.20 : 0.12),
                        stroke=RGBA(acc, (is_sel || is_bhov) ? 0.98 : 0.72),
                        wide=(is_sel || is_bhov) ? 2.2 : 1.4)
        if is_bhov
          browser_comp = comp
          browser_comp_rect = r
        end
      end

      d = c.drag
      if d !== nothing && d.moved
        r = comp_screen_rect(c, d.comp, mat, tr; override_pos=(d.cur_x, d.cur_y))
        if r !== nothing
          rx, ry, rw, rh = r
          draw_round_rect(ctx, rx - 2.0, ry - 2.0, rw + 4.0, rh + 4.0, 4.0;
                          fill=RGBA(acc, 0.18),
                          stroke=acc,
                          wide=2.0,
                          dashed=true)
          unit = d.mode === :pcb ? "mm" : ""
          lbl = "$(d.comp.name)  ($(format_num(d.cur_x))$(unit), $(format_num(d.cur_y))$(unit))"
          draw_pill_badge(ctx, lbl, c.mouse_screen[1], c.mouse_screen[2], box; bg=acc, fg=colorant"white")
        end
      elseif browser_comp !== nothing && browser_comp_rect !== nothing
        rx, ry, rw, _ = browser_comp_rect
        parts = String[browser_comp.name]
        isempty(browser_comp.value) || push!(parts, browser_comp.value)
        isempty(browser_comp.footprint) || push!(parts, "($(browser_comp.footprint))")
        draw_pill_badge(ctx, join(parts, " · "), rx + rw / 2.0, ry, box; bg=acc, fg=colorant"white")
      elseif hover_active && c.hover_comp !== nothing && c.panning === nothing
        hc = c.hover_comp
        parts = String[hc.name]
        isempty(hc.value) || push!(parts, hc.value)
        isempty(hc.footprint) || push!(parts, "($(hc.footprint))")
        draw_pill_badge(ctx, join(parts, " · "), c.mouse_screen[1], c.mouse_screen[2], box)
      end
    end
  end
  nothing
end

# --- Pointer & scroll interaction --------------------------------------------------------

pointer_down!(c::CircuitCanvas, sx::Float64, sy::Float64) = begin
  c.mouse_screen = (sx, sy)
  comp = hit_component(c, sx, sy)
  now = time()
  lt, lx, ly = c.last_click
  is_double = (now - lt) < DOUBLE_CLICK_SEC && hypot(sx - lx, sy - ly) < 6.0
  c.last_click = (now, sx, sy)

  if comp !== nothing
    c.selected_name = comp.name
    c.on_select !== nothing && c.on_select(comp)
    if is_double && comp.line > 0
      c.on_jump_source !== nothing && c.on_jump_source(comp.line)
      return true
    end
    if c.view_mode in (:pcb, :schematic) && can_move_component(c.source, comp)
      ox = c.view_mode === :schematic ? comp.sch_x : comp.pcb_x
      oy = c.view_mode === :schematic ? comp.sch_y : comp.pcb_y
      c.drag = ComponentDrag(
        comp = comp,
        mode = c.view_mode,
        orig_source = c.source,
        orig_x = ox,
        orig_y = oy,
        cur_x = ox,
        cur_y = oy,
        start_screen = (sx, sy),
      )
    end
    return true
  end

  c.panning = (sx, sy, c.fit ? 0.0 : c.pan_x, c.fit ? 0.0 : c.pan_y, 0.0)
  true
end

pointer_move!(c::CircuitCanvas, sx::Float64, sy::Float64; left_held::Bool=false, fine::Bool=false) = begin
  c.mouse_screen = (sx, sy)

  if c.drag !== nothing
    if !left_held
      pointer_up!(c; fine=fine)
      return true
    end
    d = c.drag
    _, _, mat = active_svg_and_box(c.result, d.mode)
    if mat !== nothing
      bx, by, bw, bh = c.last_box
      tr = svg_to_screen_transform(c, bx, by, bw, bh)
      wx0, wy0 = screen_to_world(c, mat, d.start_screen[1], d.start_screen[2], tr)
      wx1, wy1 = screen_to_world(c, mat, sx, sy, tr)
      nx = snap_coord(d.orig_x + (wx1 - wx0); fine=fine)
      ny = snap_coord(d.orig_y + (wy1 - wy0); fine=fine)
      hypot(sx - d.start_screen[1], sy - d.start_screen[2]) > 3.0 && (d.moved = true)
      d.cur_x = nx
      d.cur_y = ny
      if d.moved && time() - d.last_preview_at >= DRAG_PREVIEW_INTERVAL
        new_src = d.mode === :schematic ?
          rewrite_component_sch_pos(d.orig_source, d.comp, nx, ny; fine=fine) :
          rewrite_component_pcb_pos(d.orig_source, d.comp, nx, ny; fine=fine)
        if new_src !== nothing && new_src != d.last_preview_src
          d.last_preview_at = time()
          d.last_preview_src = new_src
          c.on_drag_preview !== nothing && c.on_drag_preview(new_src)
        end
      end
    end
    return true
  end

  if c.panning !== nothing
    if !left_held
      c.panning = nothing
      return true
    end
    x0, y0, px0, py0, max_d = c.panning
    new_max = max(max_d, hypot(sx - x0, sy - y0))
    c.panning = (x0, y0, px0, py0, new_max)
    if new_max >= 4.0
      c.fit = false
      c.pan_x = px0 + (sx - x0)
      c.pan_y = py0 + (sy - y0)
    end
    return true
  end

  c.hover_comp = hit_component(c, sx, sy)
  false
end

pointer_up!(c::CircuitCanvas; fine::Bool=false) = begin
  pan = c.panning
  c.panning = nothing
  if pan !== nothing && pan[5] < 4.0
    c.selected_name = ""
    c.on_select !== nothing && c.on_select(nothing)
  end
  if c.drag !== nothing
    d = c.drag
    c.drag = nothing
    if d.moved
      new_src = d.mode === :schematic ?
        rewrite_component_sch_pos(d.orig_source, d.comp, d.cur_x, d.cur_y; fine=fine) :
        rewrite_component_pcb_pos(d.orig_source, d.comp, d.cur_x, d.cur_y; fine=fine)
      if new_src !== nothing && new_src != d.orig_source
        c.on_drag_commit !== nothing && c.on_drag_commit(new_src)
      end
    end
  end
  nothing
end

onkey(c::CircuitCanvas, ev::KeyPress{Keys.mouse_left}) = begin
  focus(c)
  sx, sy = px_val(ev.window.mouse[1]), px_val(ev.window.mouse[2])
  pointer_down!(c, sx, sy)
  handled
end

onkey(c::CircuitCanvas, ev::KeyRelease{Keys.mouse_left}) = begin
  fine = Keys.shft in ev.window.keys
  pointer_up!(c; fine=fine)
  handled
end

onmouse(c::CircuitCanvas, ev::MouseMove) = begin
  sx, sy = px_val(ev.position[1]), px_val(ev.position[2])
  left_held = Keys.mouse_left in ev.window.keys
  fine = Keys.shft in ev.window.keys
  pointer_move!(c, sx, sy; left_held=left_held, fine=fine) ? handled : nothing
end

onscroll(c::CircuitCanvas, ev::MouseScroll) = begin
  w = ev.window
  cmd = Keys.cmd in w.keys
  dx, dy = px_val(ev.delta[1]), px_val(ev.delta[2])
  if cmd
    zoom_at!(c, exp(dy / 10.0), px_val(w.mouse[1]), px_val(w.mouse[2]))
    return handled
  end
  (c.block_mode && !c.full) && return nothing
  c.pan_x += 30.0 * dx
  c.pan_y += 30.0 * dy
  c.fit = false
  handled
end

onpinch(c::CircuitCanvas, ev::Pinch) = begin
  w = ev.window
  zoom_at!(c, ev.scale, px_val(w.mouse[1]), px_val(w.mouse[2]))
  handled
end

export CircuitCanvas, svg_cache_dir, fit_view!, zoom_at!, set_canvas_result!, set_canvas_mode!,
       pointer_down!, pointer_move!, pointer_up!

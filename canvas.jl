@use "github.com/jkroso/Prospects.jl" @def
@use "github.com/jkroso/MiniFB.jl" KeyPress KeyRelease MouseMove Keys onkey onmouse onscroll
@use "github.com/jkroso/MiniFB.jl/skia" sk_color measure_text
@use "github.com/jkroso/UI.jl" Box SemanticUI ConcreteRect GrowType width height px describe draw focus handled window_of ishovered cursor with_clip image_source skia_font onpinch MouseScroll Pinch
@use Skia
@use SHA: sha256
@use Colors: @colorant_str, RGBA
@use "./model" ComponentInfo CircuitResult
@use "./source_edit" can_move_component rewrite_component_pcb_pos rewrite_component_sch_pos snap_coord format_num
@use "./host" palette dark_theme surface_back sans_font rasterize_svg forget_svg!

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
    return (res.assembly_svg, res.assembly_view_box, nothing)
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

# Compute `(scale, ox, oy)` mapping SVG viewBox `(vx, vy)` -> screen `(ox + (vx - vb_x)*scale, oy + (vy - vb_y)*scale)`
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

# Map world (mm for PCB, schematic units for Schematic) -> SVG coordinates using 6-tuple matrix `[a, b, c, d, e, f]`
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

describe(c::CircuitCanvas) = Box(width(grow=GrowType.Grow), height(grow=GrowType.Grow))

cursor(c::CircuitCanvas) = begin
  c.panning !== nothing && return :hand
  c.drag !== nothing && return :hand
  c.hover_comp !== nothing && return :hand
  :arrow
end

draw_pill!(canvas, text::AbstractString, x::Float64, y::Float64, bg_col, fg_col) = begin
  f = skia_font(sans_font(), 11.5f0)
  tw = Float64(measure_text(f, String(text)))
  pw = tw + 14.0
  ph = 22.0
  paint = Skia.sk_paint_new()
  try
    Skia.sk_paint_set_antialias(paint, true)
    Skia.sk_paint_set_color(paint, sk_color(bg_col))
    rr = Ref(Skia.sk_rect_t(Float32(x), Float32(y), Float32(x + pw), Float32(y + ph)))
    Skia.sk_canvas_draw_round_rect(canvas, rr, 6f0, 6f0, paint)
    Skia.sk_paint_set_color(paint, sk_color(fg_col))
    bytes = Vector{UInt8}(codeunits(String(text)))
    Skia.sk_canvas_draw_simple_text(canvas, pointer(bytes), Csize_t(length(bytes)),
                                    Skia.UTF8_SK_TEXT_ENCODING, Float32(x + 7.0), Float32(y + 15.0), f, paint)
  finally
    Skia.sk_paint_delete(paint)
  end
  nothing
end

draw(c::CircuitCanvas, rect::ConcreteRect, canvas) = begin
  bx = px_val(rect.x)
  by = px_val(rect.y)
  bw = px_val(rect.w)
  bh = px_val(rect.h)
  c.last_box = (bx, by, bw, bh)
  (bw > 1.0 && bh > 1.0) || return nothing

  pal = palette()
  bg = c.view_mode === :pcb ? colorant"rgb(12,14,18)" :
       c.view_mode === :schematic ? colorant"rgb(245,241,237)" : surface_back()

  with_clip(canvas, rect) do
    paint = Skia.sk_paint_new()
    try
      Skia.sk_paint_set_antialias(paint, true)
      Skia.sk_paint_set_color(paint, sk_color(bg))
      Skia.sk_canvas_draw_rect(canvas, Ref(Skia.sk_rect_t(Float32(bx), Float32(by), Float32(bx + bw), Float32(by + bh))), paint)

      res = c.result
      if res !== nothing
        tr = svg_to_screen_transform(c, bx, by, bw, bh)
        scale, ox, oy, _, _, vw, vh = tr
        dw = vw * scale
        dh = vh * scale
        key = svg_image_key(c, res, dw, dh)
        if key !== nothing
          src = image_source(key)
          if src !== nothing && src.raw != C_NULL
            Skia.sk_paint_set_alphaf(paint, c.stale ? 0.55f0 : 1.0f0)
            dst = Ref(Skia.sk_rect_t(Float32(ox), Float32(oy), Float32(ox + dw), Float32(oy + dh)))
            Skia.sk_canvas_draw_image_rect(canvas, src.raw, C_NULL, dst, Ref(LINEAR_SAMPLING), paint,
                                           Skia.STRICT_SK_SRC_RECT_CONSTRAINT)
            Skia.sk_paint_set_alphaf(paint, 1.0f0)
          end
        end

        _, _, mat = active_svg_and_box(res, c.view_mode)
        if mat !== nothing
          # Highlight hovered & selected components
          for comp in res.components
            is_sel = !isempty(c.selected_name) && comp.name == c.selected_name
            is_hov = c.hover_comp !== nothing && comp.name == c.hover_comp.name
            (is_sel || is_hov) || continue
            r = comp_screen_rect(c, comp, mat, tr)
            r === nothing && continue
            rx, ry, rw, rh = r
            pad = 3.0
            rr = Ref(Skia.sk_rect_t(Float32(rx - pad), Float32(ry - pad), Float32(rx + rw + pad), Float32(ry + rh + pad)))
            Skia.sk_paint_set_style(paint, Skia.FILL_SK_PAINT_STYLE)
            Skia.sk_paint_set_color(paint, sk_color(is_sel ? RGBA(0.24, 0.54, 1.0, 0.22) : RGBA(0.24, 0.54, 1.0, 0.12)))
            Skia.sk_canvas_draw_round_rect(canvas, rr, 4f0, 4f0, paint)
            Skia.sk_paint_set_style(paint, Skia.STROKE_SK_PAINT_STYLE)
            Skia.sk_paint_set_stroke_width(paint, is_sel ? 2.0f0 : 1.25f0)
            Skia.sk_paint_set_color(paint, sk_color(is_sel ? colorant"rgb(66,148,255)" : RGBA(0.35, 0.65, 1.0, 0.85)))
            Skia.sk_canvas_draw_round_rect(canvas, rr, 4f0, 4f0, paint)
          end

          # Live drag ghost + coordinate readout
          d = c.drag
          if d !== nothing && d.moved
            r = comp_screen_rect(c, d.comp, mat, tr; override_pos=(d.cur_x, d.cur_y))
            if r !== nothing
              rx, ry, rw, rh = r
              rr = Ref(Skia.sk_rect_t(Float32(rx - 2), Float32(ry - 2), Float32(rx + rw + 2), Float32(ry + rh + 2)))
              Skia.sk_paint_set_style(paint, Skia.FILL_SK_PAINT_STYLE)
              Skia.sk_paint_set_color(paint, sk_color(RGBA(0.22, 0.78, 0.52, 0.28)))
              Skia.sk_canvas_draw_round_rect(canvas, rr, 4f0, 4f0, paint)
              Skia.sk_paint_set_style(paint, Skia.STROKE_SK_PAINT_STYLE)
              Skia.sk_paint_set_stroke_width(paint, 2.0f0)
              Skia.sk_paint_set_color(paint, sk_color(colorant"rgb(52,211,153)"))
              Skia.sk_canvas_draw_round_rect(canvas, rr, 4f0, 4f0, paint)
              unit = d.mode === :pcb ? "mm" : ""
              lbl = "$(d.comp.name)  ($(format_num(d.cur_x))$(unit), $(format_num(d.cur_y))$(unit))"
              draw_pill!(canvas, lbl, clamp(rx, bx + 8, bx + bw - 180), max(by + 8, ry - 28.0),
                         colorant"rgb(24,28,36)", colorant"rgb(240,244,248)")
            end
          elseif c.hover_comp !== nothing && c.panning === nothing
            hc = c.hover_comp
            parts = String[hc.name]
            isempty(hc.value) || push!(parts, hc.value)
            isempty(hc.footprint) || push!(parts, "($(hc.footprint))")
            lbl = join(parts, " · ")
            px_x = clamp(c.mouse_screen[1] + 12.0, bx + 8.0, bx + bw - 220.0)
            px_y = clamp(c.mouse_screen[2] - 28.0, by + 8.0, by + bh - 30.0)
            draw_pill!(canvas, lbl, px_x, px_y, RGBA(0.11, 0.13, 0.17, 0.92), colorant"rgb(240,244,248)")
          end
        end
      end
    finally
      Skia.sk_paint_delete(paint)
    end
  end
  nothing
end

onmouse(c::CircuitCanvas, e::MouseMove) = begin
  mx, my = Float64(e.x), Float64(e.y)
  c.mouse_screen = (mx, my)

  if c.panning !== nothing
    sx, sy, ox, oy = c.panning
    c.fit = false
    c.pan_x = ox + (mx - sx)
    c.pan_y = oy + (my - sy)
    return handled
  end

  if c.drag !== nothing
    d = c.drag
    _, _, mat = active_svg_and_box(c.result, d.mode)
    if mat !== nothing
      bx, by, bw, bh = c.last_box
      tr = svg_to_screen_transform(c, bx, by, bw, bh)
      wx0, wy0 = screen_to_world(c, mat, d.start_screen[1], d.start_screen[2], tr)
      wx1, wy1 = screen_to_world(c, mat, mx, my, tr)
      fine = e.window !== nothing && hasproperty(e.window, :keys) && (Keys.shft in e.window.keys)
      nx = snap_coord(d.orig_x + (wx1 - wx0); fine=fine)
      ny = snap_coord(d.orig_y + (wy1 - wy0); fine=fine)
      if hypot(mx - d.start_screen[1], my - d.start_screen[2]) > 3.0
        d.moved = true
      end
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
    return handled
  end

  c.hover_comp = hit_component(c, mx, my)
  handled
end

onkey(c::CircuitCanvas, e::KeyPress{Keys.mouse_left}) = begin
  mx, my = c.mouse_screen
  focus(c)
  comp = hit_component(c, mx, my)
  now = time()
  lt, lx, ly = c.last_click
  is_double = (now - lt) < DOUBLE_CLICK_SEC && hypot(mx - lx, my - ly) < 6.0
  c.last_click = (now, mx, my)

  if comp !== nothing
    c.selected_name = comp.name
    c.on_select !== nothing && c.on_select(comp)
    if is_double && comp.line > 0
      c.on_jump_source !== nothing && c.on_jump_source(comp.line)
      return handled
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
        start_screen = (mx, my),
      )
    end
    return handled
  end

  # Background click clears selection and begins panning
  c.selected_name = ""
  c.on_select !== nothing && c.on_select(nothing)
  c.panning = (mx, my, c.fit ? 0.0 : c.pan_x, c.fit ? 0.0 : c.pan_y)
  handled
end

onkey(c::CircuitCanvas, e::KeyRelease{Keys.mouse_left}) = begin
  if c.panning !== nothing
    c.panning = nothing
    return handled
  end
  if c.drag !== nothing
    d = c.drag
    c.drag = nothing
    if d.moved
      fine = e.window !== nothing && hasproperty(e.window, :keys) && (Keys.shft in e.window.keys)
      new_src = d.mode === :schematic ?
        rewrite_component_sch_pos(d.orig_source, d.comp, d.cur_x, d.cur_y; fine=fine) :
        rewrite_component_pcb_pos(d.orig_source, d.comp, d.cur_x, d.cur_y; fine=fine)
      if new_src !== nothing && new_src != d.orig_source
        c.on_drag_commit !== nothing && c.on_drag_commit(new_src)
      end
    end
    return handled
  end
  nothing
end

onkey(c::CircuitCanvas, e::KeyPress{Keys.mouse_middle}) = begin
  mx, my = c.mouse_screen
  c.panning = (mx, my, c.fit ? 0.0 : c.pan_x, c.fit ? 0.0 : c.pan_y)
  handled
end

onkey(c::CircuitCanvas, ::KeyRelease{Keys.mouse_middle}) = begin
  c.panning = nothing
  handled
end

onscroll(c::CircuitCanvas, e::MouseScroll) = begin
  has_cmd = e.window !== nothing && hasproperty(e.window, :keys) && (Keys.cmd in e.window.keys)
  # In embedded Markdown blocks (not fullscreen), let plain scroll scroll the page unless ⌘ is held
  if c.block_mode && !c.full && !has_cmd
    return nothing
  end
  dy = Float64(e.y)
  abs(dy) < 1e-6 && return handled
  factor = exp(clamp(dy, -8.0, 8.0) * 0.08)
  zoom_at!(c, factor, c.mouse_screen[1], c.mouse_screen[2])
  handled
end

onpinch(c::CircuitCanvas, e::Pinch) = begin
  factor = exp(clamp(Float64(e.scale), -0.5, 0.5))
  zoom_at!(c, factor, c.mouse_screen[1], c.mouse_screen[2])
  handled
end

export CircuitCanvas, svg_cache_dir, fit_view!, zoom_at!, set_canvas_result!, set_canvas_mode!

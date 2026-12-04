@use "github.com/jkroso/UI.jl" Text WrapMode px image_source forget_image!
@use "github.com/jkroso/UI.jl/Interface/objc" libobjc cls sel msg nsstring jstring with_pool
@use "github.com/jkroso/MiniFB.jl" Keys
@use Skia
@use Colors: @colorant_str, RGBA

const LADDER = Ref{Any}(nothing)

set_ladder!(L) = (LADDER[] = L)
has_ladder() = LADDER[] !== nothing
ladder() = (L = LADDER[]; L === nothing ? error("TSCircuit.lad not started with Ladder") : L)

# Compatible with Ladder's ext_cache `host.jl` loader (`host.ladder[] = _LADDER`)
Base.getindex(::typeof(ladder)) = LADDER[]
Base.setindex!(::typeof(ladder), L) = set_ladder!(L)

const FALLBACK_PALETTE = (
  bg = colorant"rgb(255,255,255)",
  ink = colorant"rgb(36,36,36)",
  dim = colorant"rgb(120,120,120)",
  faint = colorant"rgb(178,178,178)",
  marker = colorant"rgb(140,140,140)",
  line = colorant"rgb(224,224,224)",
  chip = colorant"rgb(243,243,243)",
  chip_line = colorant"rgb(226,226,226)",
  block = colorant"rgb(246,246,246)",
  head = colorant"rgb(244,244,244)",
  stripe = colorant"rgb(250,250,250)",
  accent = colorant"rgb(22,100,210)",
  select = RGBA(0.26, 0.52, 0.96, 0.28),
  panel = colorant"rgb(246,246,246)",
  hover = colorant"rgb(236,236,236)",
  active = colorant"rgb(226,226,226)",
  float = colorant"rgb(255,255,255)",
  shade = RGBA(0, 0, 0, 0.16),
  added = colorant"rgb(40,128,56)",
  removed = colorant"rgb(186,52,40)",
)

const DEFAULT_SANS = isfile("/System/Library/Fonts/SFNS.ttf") ? ".SF NS" : "Helvetica"
const DEFAULT_MONO = isfile("/System/Library/Fonts/SFNSMono.ttf") ? ".SF NS Mono" : "Menlo"

palette() = has_ladder() ? ladder().colours : FALLBACK_PALETTE
dark_theme() = has_ladder() ? Bool(ladder().dark_page()) : false
surface_back() = has_ladder() ? ladder().takeoff_back() : FALLBACK_PALETTE.bg
sans_font() = has_ladder() ? ladder().SANS : DEFAULT_SANS
mono_font() = has_ladder() ? ladder().codefont() : DEFAULT_MONO

ui_label(s, size=13px; color=palette().ink, weight="") =
  has_ladder() ?
    ladder().label(String(s), size; color=color, weight=weight) :
    Text(String(s), size=size, family=sans_font(), subfamily=weight, color=color, wrap=WrapMode.none)

host_editor(node) = begin
  has_ladder() || return nothing
  try ladder().editor(node) catch; nothing end
end

rasterize_svg(path::AbstractString, side::Integer) = begin
  (has_ladder() && isfile(path)) || return nothing
  try ladder().picture(String(path), Int(side)) catch; nothing end
end

parse_svg(svg::AbstractString) = begin
  (has_ladder() && !isempty(svg)) || return nothing
  L = ladder()
  isdefined(L, :parse_svg) || return nothing
  try L.parse_svg(String(svg)) catch; nothing end
end

draw_svg(ctx, parsed, x, y, w, h; alpha::Real=1.0) = begin
  (has_ladder() && parsed !== nothing) || return false
  L = ladder()
  isdefined(L, :draw_svg) || return false
  L.draw_svg(ctx, parsed, x, y, w, h; alpha=alpha)
  true
end

forget_svg!(key::AbstractString) = begin
  isempty(key) && return nothing
  if has_ladder()
    L = ladder()
    if isdefined(L, :forget_picture)
      try L.forget_picture(String(key)) catch end
      return nothing
    end
  end
  try forget_image!(String(key)) catch end
  nothing
end

notify_news!(key, title::AbstractString, words::AbstractString=""; in_window=nothing) = begin
  has_ladder() || return nothing
  try ladder().news!(key, String(title), String(words); in_window=in_window) catch end
  nothing
end

notify_toast!(key, title::AbstractString, words::AbstractString=""; kind::Symbol=:error, in_window=nothing) = begin
  has_ladder() || return nothing
  try ladder().toast!(key, String(title), String(words); kind=kind, in_window=in_window) catch end
  nothing
end

notify_untoast!(key; in_window=nothing) = begin
  has_ladder() || return nothing
  try ladder().untoast!(key; in_window=in_window) catch end
  nothing
end

"Ladder's own field of code, holding `text`, or nothing outside Ladder."
code_input(text::AbstractString; workspace=nothing) =
  (has_ladder() && isdefined(ladder(), :code_field)) ? ladder().code_field(String(text); workspace=workspace) : nothing
input_code(box) = ladder().field_code(box)
set_input_code!(box, text::AbstractString) = (ladder().set_field_code!(box, String(text)); box)

choose_save_path(w, default_name::AbstractString; dir::AbstractString="") = begin
  (Sys.isapple() && w !== nothing && hasproperty(w, :glfw) && !isempty(w.glfw)) || return nothing
  path = try
    with_pool() do
      panel = msg(cls("NSSavePanel"), "savePanel")
      isempty(default_name) || msg(panel, "setNameFieldStringValue:", nsstring(String(default_name)))
      if !isempty(dir) && isdir(dir)
        msg(panel, "setDirectoryURL:", msg(cls("NSURL"), "fileURLWithPath:", nsstring(abspath(String(dir)))))
      end
      ccall((:objc_msgSend, libobjc), Int, (Ptr{Cvoid}, Ptr{Cvoid}), panel, sel("runModal")) == 1 || return nothing
      jstring(msg(msg(panel, "URL"), "path"))
    end
  catch
    nothing
  end
  if hasproperty(w, :keys) && (Keys.mouse_left in w.keys)
    w.keys ⊻= Keys.mouse_left
  end
  path
end

save_host_page!(node) = begin
  has_ladder() || return false
  host = host_editor(node)
  host === nothing && return false
  L = ladder()
  isdefined(L, :save_page!) || return false
  L.save_page!(host)
  true
end

toggle_fullscreen!(v, on::Bool) = begin
  if has_ladder()
    L = ladder()
    if host_editor(v) !== nothing
      return L.full!(v, on)
    end
  end
  v.full = on
  nothing
end

export_png_fallback(svg_path::AbstractString, out_path::AbstractString; side::Integer=2400) = begin
  key = rasterize_svg(svg_path, side)
  key === nothing && error("PNG export requires macOS SVG rasterization")
  try
    src = image_source(key)
    (src === nothing || src.raw == C_NULL) && error("Could not rasterize SVG for PNG export")
    data = Skia.sk_encode_png(C_NULL, src.raw, Int32(6))
    data == C_NULL && error("Skia failed to encode PNG")
    try
      len = Skia.sk_data_get_size(data)
      ptr = Ptr{UInt8}(Skia.sk_data_get_data(data))
      bytes = copy(unsafe_wrap(Array, ptr, Int(len)))
      mkpath(dirname(abspath(out_path)))
      write(out_path, bytes)
    finally
      Skia.sk_data_unref(data)
    end
  finally
    forget_svg!(key)
  end
  out_path
end

export LADDER, set_ladder!, has_ladder, ladder, FALLBACK_PALETTE,
       palette, dark_theme, surface_back, sans_font, mono_font, ui_label,
       host_editor, rasterize_svg, forget_svg!, parse_svg, draw_svg,
       notify_news!, notify_toast!, notify_untoast!,
       choose_save_path, save_host_page!, toggle_fullscreen!, export_png_fallback,
       code_input, input_code, set_input_code!

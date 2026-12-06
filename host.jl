@use "github.com/jkroso/UI.jl" Text WrapMode px forget_image!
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

kit_has(sym::Symbol) = has_ladder() && isdefined(ladder(), sym)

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
  (kit_has(:parse_svg) && !isempty(svg)) || return nothing
  try ladder().parse_svg(String(svg)) catch; nothing end
end

draw_svg(ctx, parsed, x, y, w, h; alpha::Real=1.0) = begin
  (kit_has(:draw_svg) && parsed !== nothing) || return false
  ladder().draw_svg(ctx, parsed, x, y, w, h; alpha=alpha)
  true
end

forget_svg!(key::AbstractString) = begin
  isempty(key) && return nothing
  if kit_has(:forget_picture)
    try ladder().forget_picture(String(key)) catch end
    return nothing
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

"""
Ladder's field of Julia code holding `text`, or nothing when Ladder has none.
What ⌘Return makes of its code hangs `below` under its text, over what's
there, so it takes none of the text's room. A Ladder from before Dec 2026
puts it after the code.
"""
code_input(text::AbstractString; workspace=nothing, below=8px) = begin
  kit_has(:code_field) || return nothing
  L = ladder()
  hang = hasfield(L.CodeField, :below) ? (below=below,) : NamedTuple()
  L.code_field(String(text); workspace=workspace, hang...)
end
input_code(box) = ladder().field_code(box)
set_input_code!(box, text::AbstractString) = (ladder().set_field_code!(box, String(text)); box)

choose_save_path(w, default_name::AbstractString; dir::AbstractString="") =
  kit_has(:choose_save_path) ? ladder().choose_save_path(w, default_name; dir=dir) : nothing

save_host_page!(node) =
  kit_has(:save_host_page!) ? ladder().save_host_page!(ladder(), node) : false

toggle_fullscreen!(v, on::Bool) =
  kit_has(:toggle_fullscreen!) ? ladder().toggle_fullscreen!(ladder(), v, on) : (v.full = on; nothing)

export_png_fallback(svg_path::AbstractString, out_path::AbstractString; side::Integer=2400) = begin
  kit_has(:export_svg_png) || error("PNG export requires macOS SVG rasterization")
  ladder().export_svg_png(svg_path, out_path; side=side, rasterize=rasterize_svg, forget=forget_svg!)
end

touch_lru!(list::Vector{T}, item::T, max_size::Int, on_evict=nothing) where T =
  ladder().touch_lru!(list, item, max_size, on_evict)

fit_transform(vb, bx, by, bw, bh; kwargs...) = ladder().fit_transform(vb, bx, by, bw, bh; kwargs...)
zoom_viewport!(v, factor, sx, sy, vb; kwargs...) = ladder().zoom_viewport!(v, factor, sx, sy, vb; kwargs...)
fit_viewport!(v) = ladder().fit_viewport!(v)
sk_paint(colour, wide::Real=0.0) = ladder().sk_paint(colour, wide)
draw_round_rect(ctx, x, y, w, h, r; kwargs...) = ladder().draw_round_rect(ctx, x, y, w, h, r; kwargs...)
draw_pill_badge(ctx, text, ax, ay, bounds; kwargs...) =
  ladder().draw_pill_badge(ctx, text, ax, ay, bounds; font_family=sans_font(), kwargs...)

export LADDER, set_ladder!, has_ladder, ladder, FALLBACK_PALETTE,
       palette, dark_theme, surface_back, sans_font, mono_font, ui_label,
       host_editor, rasterize_svg, forget_svg!, parse_svg, draw_svg,
       notify_news!, notify_toast!, notify_untoast!,
       choose_save_path, save_host_page!, toggle_fullscreen!, export_png_fallback,
       code_input, input_code, set_input_code!,
       touch_lru!, fit_transform, zoom_viewport!, fit_viewport!,
       sk_paint, draw_round_rect, draw_pill_badge

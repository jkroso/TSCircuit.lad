# Floating panels, ribbon tabs, buttons, tooltips, and menus matching Ladder's native look.

@use "github.com/jkroso/Prospects.jl" @def
@use "github.com/jkroso/MiniFB.jl" KeyPress KeyRelease MouseMove Keys onkey onmouse
@use "github.com/jkroso/UI.jl" Box Column Row Icon SemanticUI GrowType Alignment width height padding background border radius shadow px describe handled window_of ishovered cursor rect click_starts! click_ends! popup! close_popup! show_tooltip! hide_tooltip! drag_window!
@use Colors: @colorant_str, RGBA, red, green, blue, alpha
@use "./host" palette dark_theme ui_label

const GROW = GrowType.Grow
const CLEAR = RGBA(0.0, 0.0, 0.0, 0.0)
const RIBBON_ROW = 28px
const TIP_INK = colorant"rgb(236,236,238)"

faded(c, a) = (x = convert(RGBA{Float64}, c); RGBA(red(x), green(x), blue(x), alpha(x) * a))

mixed(a, b, t) = begin
  x, y = convert(RGBA{Float64}, a), convert(RGBA{Float64}, b)
  RGBA(red(x) + (red(y) - red(x)) * t, green(x) + (green(y) - green(x)) * t,
       blue(x) + (blue(y) - blue(x)) * t, alpha(x) + (alpha(y) - alpha(x)) * t)
end

panel_colour(pal=palette()) = faded(pal.float, 0.97)

panel_look(round=9px; pal=palette()) =
  (background(panel_colour(pal)), round isa Tuple ? radius(round...) : radius(round),
   border(1px, :solid, pal.line),
   shadow(0, 3, 14, RGBA(0, 0, 0, dark_theme() ? 0.35 : 0.12)))

@def mutable struct Press <: SemanticUI
  look::Any = nothing
  act::Any = nothing
  twice::Any = nothing
  tip::String = ""
  off::Bool = false
  clicked::Float64 = 0.0
  quiet::Bool = false
end

describe(p::Press) = (ishovered(p) || (p.quiet = false); p.look(ishovered(p) && !p.off))
cursor(p::Press) = p.off ? :arrow : :hand

onkey(p::Press, e::KeyPress{Keys.mouse_left}) = begin
  p.quiet = true
  e.window === nothing || hide_tooltip!(e.window)
  click_starts!(p, e)
  handled
end
onkey(p::Press, e::KeyRelease{Keys.mouse_left}) = begin
  click_ends!(p, e) do
    p.off && return nothing
    now = time()
    twice = p.twice !== nothing && now - p.clicked < 0.4
    p.clicked = twice ? 0.0 : now
    twice ? p.twice(e) : p.act === nothing || p.act(e)
    nothing
  end
  handled
end

show_tip!(window, n, tip) =
  (isempty(tip) || window === nothing || rect(n) === nothing) ||
    show_tooltip!(window, Box(padding(10px, 7px), ui_label(tip, 12px; color=TIP_INK)), n, placement=:bottom, gap=6px)

onmouse(p::Press, e::MouseMove) = (p.quiet || show_tip!(e.window, p, p.tip); handled)

@def mutable struct Card <: SemanticUI
  look::Any = nothing
end
describe(c::Card) = c.look()
onkey(::Card, ::KeyPress{Keys.mouse_left}) = handled
onkey(::Card, ::KeyPress{Keys.mouse_right}) = handled
onkey(::Card, ::KeyRelease{Keys.mouse_left}) = handled
onmouse(::Card, ::MouseMove) = handled

@def mutable struct Grip <: SemanticUI
  inside::Any = nothing
  drags::Bool = false
end
describe(g::Grip) = Box(width(grow=GROW), height(RIBBON_ROW), Alignment.Center, justify=Alignment.Center, g.inside)
onkey(g::Grip, ::KeyPress{Keys.mouse_left}) = (g.drags && (w = window_of(g); w === nothing || drag_window!(w)); handled)

icon_look(icon; hovered=false, on=false, off=false, size=15px, color=nothing) = begin
  pal = palette()
  ink = off ? faded(pal.dim, 0.5) : on ? pal.accent : something(color, pal.dim)
  Box(width(28px), height(28px), radius(6px), Alignment.Center, justify=Alignment.Center,
      background(on ? pal.active : hovered ? pal.hover : CLEAR),
    Icon(icon, size=size, color=ink))
end

tab_look(name; hovered=false, on=false, round=6px) = begin
  pal = palette()
  Box(padding(0px, 1px),
    Box(height(RIBBON_ROW - 2px), padding(10px, 0px), radius(round), Alignment.Center,
        background(on ? pal.active : hovered ? pal.hover : CLEAR),
      ui_label(name, 12.5px; color=pal.ink, weight=on ? "Semibold" : "")))
end

tool_look(icon, name; hovered=false, on=false, off=false, color=nothing, note="", menu=false) = begin
  pal = palette()
  ink = off ? faded(pal.dim, 0.5) : something(color, pal.ink)
  words = off ? faded(pal.dim, 0.6) : pal.ink
  Row(height(RIBBON_ROW), padding(0px, menu ? 7px : 9px, 0px, 8px), radius(6px), child_gap=6px, Alignment.Center,
      background(on ? pal.active : hovered ? pal.hover : CLEAR),
    Icon(icon, size=15px, color=ink),
    Box(ui_label(name, 12px; color=words)),
    (isempty(note) ? () : (Box(ui_label(note, 11.5px; color=ink, weight="Semibold")),))...,
    (menu ? (Icon("chevron-down", size=10px, color=pal.dim),) : ())...)
end

word_look(words; hovered=false, strong=false, danger=false, off=false, grow=false) = begin
  pal = palette()
  red_ = pal.removed
  bg = off ? CLEAR :
       strong ? (hovered ? mixed(pal.accent, pal.ink, 0.12) : pal.accent) :
       danger ? (hovered ? red_ : faded(red_, dark_theme() ? 0.18 : 0.1)) :
       hovered ? pal.active : pal.hover
  ink = off ? faded(pal.dim, 0.6) : strong ? pal.bg : danger ? (hovered ? pal.bg : red_) : pal.ink
  Row((grow ? (width(grow=GROW),) : ())..., height(28px), padding(12px, 0px), radius(6px), Alignment.Center, justify=Alignment.Center,
      (strong || danger ? () : (border(1px, :solid, faded(pal.line, 0.9)),))..., background(bg),
    Box(ui_label(words, 12px; color=ink, weight="Medium")))
end

divider(tall=18px) = Box(height(RIBBON_ROW), Alignment.Center, Box(width(1px), height(tall), background(faded(palette().line, 0.8))))

const MENU_KEY = :tscircuit_menu

@def mutable struct Menu <: SemanticUI
  rows::Vector{Any} = Any[]
  min_width::px = 190px
end

describe(m::Menu) =
  Column(width(min=m.min_width, grow=GROW), padding(4px), child_gap=1px, panel_look(8px)..., m.rows...)

@def mutable struct MenuItem <: SemanticUI
  icon::String = ""
  words::String = ""
  note::String = ""
  checked::Bool = false
  act::Any = nothing
end

describe(m::MenuItem) = begin
  pal = palette()
  Row(width(grow=GROW), height(28px), padding(10px, 0px), radius(6px), child_gap=8px, Alignment.Center,
      background(ishovered(m) ? pal.hover : CLEAR),
    (isempty(m.icon) ? () : (Icon(m.icon, size=14px, color=pal.dim),))...,
    Box(width(grow=GROW), ui_label(m.words, 12px; color=pal.ink, weight=m.checked ? "Semibold" : "")),
    (isempty(m.note) ? () : (Box(ui_label(m.note, 11px; color=pal.dim)),))...,
    (m.checked ? (Icon("check2", size=13px, color=pal.accent),) : ())...)
end
cursor(::MenuItem) = :hand
onkey(m::MenuItem, e::KeyPress{Keys.mouse_left}) = (click_starts!(m, e); handled)
onkey(m::MenuItem, e::KeyRelease{Keys.mouse_left}) = begin
  click_ends!(m, e) do
    e.window === nothing || close_popup!(e.window, MENU_KEY)
    m.act === nothing || m.act()
    nothing
  end
  handled
end

menu_width(anchor, fallback=140px) = begin
  r = anchor === nothing ? nothing : rect(anchor)
  r === nothing ? fallback : max(r.width, fallback)
end

menu!(w, anchor, items; min_width=190px, now::Int=0) = begin
  w === nothing && return nothing
  m = Menu(min_width=min_width)
  for (i, it) in enumerate(items)
    row = MenuItem(icon=it[1], words=it[2], note=(length(it) >= 4 ? it[3] : ""),
                   checked=(i == now), act=it[end])
    setfield!(row, :parent, m)
    push!(m.rows, row)
  end
  hide_tooltip!(w)
  popup!(w, m; anchor=something(anchor, w.mouse), placement=:below, gap=6px, width=min_width, key=MENU_KEY)
  m
end

export RIBBON_ROW, faded, mixed, panel_colour, panel_look, Press, Card, Grip,
       icon_look, tab_look, tool_look, word_look, divider, menu!, menu_width, show_tip!

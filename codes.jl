# The code in a field of the Properties panel
#
# A number in a field is Julia code, like `-5mm`, `1cm + 2mm`, `45°` or `π/4*rad`.
# Julia works out what it comes to, with the units of Units.jl. A plain number is
# millimetres for a place or a size, and degrees for a turn.
#
# The circuit's file is TSX, which tscircuit reads, not Julia, so it keeps the code
# only as tscircuit can read it. tscircuit reads one amount with its own name for
# the unit, so `1cm` goes in as `pcbX="1cm"` and `45°` as `pcbRotation="45deg"`.
# Other code goes in as the number that Julia got from it, with a comment after
# it that holds the code and that number again, as ArchLang.lad's comments do:
#
#     pcbRotation={45 /* π/4*rad = 45 */}
#
# The field shows the code again while the number is still the one in the
# comment, and tscircuit still gets it. A number changed by hand shows as itself.
# Code in the file is only read: only what's typed in a field runs.

@use "github.com/jkroso/Units.jl" => Units
@use "github.com/jkroso/Units.jl/Imperial" => Imperial
@use "./source_edit" format_num

const made = Ref{Any}(nothing)

"""
A module that has every unit of Units.jl, in which the code of a field runs, as
in ArchLang.lad. It's made when it's first needed: a module made while Julia
compiles this file couldn't have names put in it.
"""
workspace() = begin
  made[] === nothing || return made[]
  units = Module(:CircuitUnits)
  seen = Set{Symbol}()
  for src in (Units, Imperial), n in names(src; all=true)
    s = string(n)
    (n === nameof(src) || n in seen || n in (:eval, :include) || startswith(s, "#") || startswith(s, "include") ||
     !isdefined(src, n) || Base.isexported(Base, n)) && continue
    push!(seen, n)
    Core.eval(units, :(const $n = $(QuoteNode(getfield(src, n)))))
  end
  Core.eval(units, Expr(:export, seen...))
  m = Module(:CircuitFields)
  Core.eval(m, :(const CircuitUnits = $units))
  Core.eval(m, :(using .CircuitUnits))
  made[] = m
end

"What went wrong, in one line"
why(err) = begin
  lines = split(sprint(showerror, err), '\n')
  # A parse error says what's wrong on its last line, under a picture of where it is
  i = findlast(l -> occursin("──", l), lines)
  i === nothing ? String(strip(first(lines))) : "ParseError: " * strip(last(split(lines[i], "──")))
end

"What each field's code must come to"
const WANTS = Dict(:pcb_x => :length, :pcb_y => :length, :width => :length, :height => :length,
                   :rotation => :angle, :sch_x => :number, :sch_y => :number, :default_value => :number)

"""
What the code `code` comes to, as the number the circuit's file takes for
`want`: millimetres for a `:length`, degrees for an `:angle`, or a plain
number. A String says why there's no number.
"""
amount(code, want::Symbol) = begin
  x = code
  if code isa AbstractString
    isempty(strip(code)) && return "The field is empty"
    x = try
      Base.include_string(workspace(), String(code), "field")
    catch err
      return why(err isa LoadError ? err.error : err)
    end
  end
  x isa Units.ScalingUnit && (x = Float64(x))
  n = x isa Units.Length && want !== :angle ? Float64(convert(Units.mm, x).value) :
      x isa Units.Angle && want === :angle ? Float64(convert(Units.Degree, x).value) :
      x isa Real && !(x isa Bool) && !(x isa Units.Unit) ? Float64(x) :
      nothing
  n === nothing && return "It comes to $(sprint(show, x)), which isn't " *
                          (want === :length ? "a length" : want === :angle ? "an angle" : "a number")
  isfinite(n) ? n : "It comes to $n"
end

"""
Each unit that both Julia and tscircuit know: its name in Julia, its name in
tscircuit, what it measures, and how many millimetres or degrees it is
"""
const UNITS = (("μm", "μm", :length, 0.001), ("mm", "mm", :length, 1.0), ("cm", "cm", :length, 10.0),
               ("m", "m", :length, 1000.0), ("km", "km", :length, 1e6), ("inch", "in", :length, 25.4),
               ("ft", "ft", :length, 304.8), ("yard", "yd", :length, 914.4), ("mile", "mi", :length, 1609344.0),
               ("°", "deg", :angle, 1.0), ("rad", "rad", :angle, 180 / π))

"A number, then the name of a unit with nothing between them, like `-12.5mm`"
const ONE_AMOUNT = r"^([+-]?\d+(?:\.\d+)?)([^\s\d.+-]\S*)$"
const PLAIN_NUMBER = r"^[+-]?\d+(?:\.\d+)?$"

"`x` as the file writes it: degrees from 0 up to 360, and no more figures than a field needs"
file_number(x::Real, want::Symbol) = format_num(want === :angle ? mod(x, 360) : x; digits=4)

"""
The attribute that the circuit's file gets for the code `code` of a field, which
came to `value`: the code itself when tscircuit can read it, like `"1cm"` or
`"45deg"`, or else the number with the code and the number in a comment, like
`{45 /* π/4*rad = 45 */}`. Code that a comment can't hold goes in as the number only.
"""
attr_for(code::AbstractString, want::Symbol, value::Real) = begin
  c = strip(String(code))
  n = file_number(value, want)
  occursin(PLAIN_NUMBER, c) && return "{$n}"
  m = match(ONE_AMOUNT, c)
  if m !== nothing
    i = findfirst(u -> u[1] == m.captures[2] && u[3] === want, UNITS)
    i === nothing || return "\"$(m.captures[1])$(UNITS[i][2])\""
  end
  any(s -> occursin(s, c), ("*/", "{", "}", "<", ">", "\n")) && return "{$n}"
  "{$n /* $c = $n */}"
end
attr_for(value::Real, want::Symbol) = "{$(file_number(value, want))}"

"""
The code that a field shows for `raw`, the text of an attribute in the circuit's
file (`{…}`, `"…"` or `'…'`), while tscircuit still gets `now` from it. Nothing
when the attribute holds no code of a field, or has changed since.
"""
code_from_attr(raw, want::Symbol, now::Real) = begin
  raw === nothing && return nothing
  near(x) = want === :angle ? (d = mod(x - now, 360); min(d, 360 - d) < 0.01) : abs(x - now) < 0.01
  s = strip(String(raw))
  if length(s) >= 2 && first(s) in ('"', '\'') && last(s) == first(s)
    m = match(ONE_AMOUNT, strip(s[nextind(s, 1):prevind(s, lastindex(s))]))
    m === nothing && return nothing
    i = findfirst(u -> u[2] == m.captures[2] && u[3] === want, UNITS)
    i === nothing && return nothing
    near(parse(Float64, m.captures[1]) * UNITS[i][4]) || return nothing
    return m.captures[1] * UNITS[i][1]
  end
  m = match(r"^\{\s*([+-]?\d+(?:\.\d+)?)\s*/\*\s*(.*)\s=\s([+-]?\d+(?:\.\d+)?)\s*\*/\s*\}$"s, s)
  (m === nothing || m.captures[1] != m.captures[3] || !near(parse(Float64, m.captures[1]))) && return nothing
  String(strip(m.captures[2]))
end

export workspace, WANTS, amount, attr_for, code_from_attr

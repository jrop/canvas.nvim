--- Checking option tables against what a call accepts.
---
--- Every public call that takes options checks them once, at its entry, so a
--- misspelled key or value raises an error naming what is allowed. Without
--- the check, an unknown value falls through to a default branch:
--- `mode = 'multiply'` would quietly draw as `'replace'`, and
--- `line_width = 6` would quietly draw a 1-pixel line.
---
--- A spec maps each option name to a validator, which also carries the
--- option's default. Checking returns a new table with the defaults filled in,
--- so the code behind a call reads every option directly and no default is
--- written twice.

local M = {}

--- One option's rule, as data: what it accepts, how to say so in an error, and
--- the value it takes when omitted. Rules are data read by one `accepts`
--- rather than a closure each, so checking stays one call site LuaJIT can
--- compile once instead of one per option.
--- @class canvas.Validator
--- @field kind 'number'|'enum'|'instance'
--- @field min? number
--- @field max? number
--- @field above? number
--- @field allowed? table<string, true>
--- @field is? fun(v: any): boolean
--- @field expects string Completes "<name> must be ...".
--- @field default any

--- @alias canvas.OptionSpec table<string, canvas.Validator>

--- A finite number in a range: `min` and `max` are inclusive, `above` is
--- exclusive. NaN and infinities are rejected.
--- @param r { min?: number, max?: number, above?: number, default?: number }
--- @return canvas.Validator
function M.number(r)
  local expects = 'a number'
  if r.min and r.max then
    expects = ('a number in %s..%s'):format(r.min, r.max)
  elseif r.min then
    expects = ('a number >= %s'):format(r.min)
  elseif r.above then
    expects = ('a number > %s'):format(r.above)
  end
  return {
    kind = 'number',
    min = r.min,
    max = r.max,
    above = r.above,
    expects = expects,
    default = r.default,
  }
end

--- One of a fixed list of strings.
--- @param list string[]
--- @param default? string
--- @return canvas.Validator
function M.enum(list, default)
  local quoted, allowed = {}, {}
  for i, v in ipairs(list) do
    quoted[i], allowed[v] = ("'%s'"):format(v), true
  end
  return {
    kind = 'enum',
    allowed = allowed,
    expects = 'one of ' .. table.concat(quoted, ', '),
    default = default,
  }
end

--- An object of one kind, recognized by its module's `is`.
--- @param is fun(v: any): boolean
--- @param what string e.g. "a transform from canvas.transform()".
--- @param default? any
--- @return canvas.Validator
function M.instance(is, what, default)
  return { kind = 'instance', is = is, expects = what, default = default }
end

--- Whether `v` satisfies `rule`.
--- @param rule canvas.Validator
--- @param v any
--- @return boolean
local function accepts(rule, v)
  local kind = rule.kind
  if kind == 'enum' then
    return (rule.allowed --[[@as table]])[v] == true
  end
  if kind == 'instance' then
    return (rule.is --[[@as function]])(v)
  end
  if type(v) ~= 'number' or v ~= v or math.abs(v) == math.huge then return false end
  if rule.min and v < rule.min then return false end
  if rule.max and v > rule.max then return false end
  if rule.above and v <= rule.above then return false end
  return true
end

--- A spec holding every entry of each spec given, later ones winning.
--- @param ... canvas.OptionSpec
--- @return canvas.OptionSpec
function M.extend(...)
  local out = {}
  for i = 1, select('#', ...) do
    for k, v in pairs((select(i, ...))) do
      out[k] = v
    end
  end
  return out
end

--- How an error message shows a value it rejects: numbers as themselves,
--- strings quoted, anything else by its type.
--- @param v any
--- @return string
local function describe(v)
  if type(v) == 'number' then return tostring(v) end
  if type(v) == 'string' then return ('%q'):format(v) end
  return 'a ' .. type(v)
end

--- Check `opts` against `spec` and return a new table with every option set,
--- defaults filled in. Errors name `where` and are raised at the caller of the
--- public call, i.e. two levels up from here.
--- @param opts? table
--- @param spec canvas.OptionSpec
--- @param where string The public call's name, e.g. "image:fill_path".
--- @return table
function M.check(opts, spec, where)
  if opts ~= nil and type(opts) ~= 'table' then
    error(('%s: options must be a table, got %s'):format(where, type(opts)), 3)
  end
  local out = {}
  for key, value in pairs(opts or {}) do
    local rule = spec[key]
    if rule == nil then
      local names = {}
      for name in pairs(spec) do
        names[#names + 1] = name
      end
      table.sort(names)
      error(
        ('%s: unknown option "%s"; expected one of: %s'):format(
          where,
          tostring(key),
          table.concat(names, ', ')
        ),
        3
      )
    end
    if not accepts(rule, value) then
      error(('%s: %s must be %s, got %s'):format(where, key, rule.expects, describe(value)), 3)
    end
    out[key] = value
  end
  for key, rule in pairs(spec) do
    if out[key] == nil then out[key] = rule.default end
  end
  return out
end

--- Raise unless `w` and `h` are positive integers: the check for the size of
--- a new image or mask.
--- @param where string
--- @param w any
--- @param h any
function M.size(where, w, h)
  for _, n in ipairs { w, h } do
    if type(n) ~= 'number' or n < 1 or n % 1 ~= 0 then
      error(where .. ': width and height must be positive integers', 3)
    end
  end
end

--- Raise unless every argument is a finite number: the check for builder
--- calls whose arguments are all coordinates, sizes, or angles.
--- @param where string
--- @param ... any
function M.numbers(where, ...)
  for i = 1, select('#', ...) do
    local v = select(i, ...)
    if type(v) ~= 'number' or v ~= v or math.abs(v) == math.huge then
      error(('%s: expected numbers, got %s for argument %d'):format(where, describe(v), i), 3)
    end
  end
end

return M

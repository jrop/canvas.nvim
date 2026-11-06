--- @diagnostic disable: assign-type-mismatch
--- @diagnostic disable: call-non-callable
--- @diagnostic disable: duplicate-require
--- @diagnostic disable: need-check-nil
--- @diagnostic disable: param-type-mismatch
--- @diagnostic disable: return-type-mismatch
--- @diagnostic disable: type-not-found
--- @diagnostic disable: undefined-field
--- @diagnostic disable: unused

--[[
Math - vectors, matrices, and the camera the scenes see

A 3D vector is stored as four numbers and a 3D transform as a four-by-four
matrix, because that is what lets translation be a matrix multiply rather than a
special case. An example of why that matters: a camera that both turns and moves
is one matrix, so every point goes through the same transform, and there is no
second code path for "and then add the position".

Transforms chain, and each call post-multiplies, i.e., `m:scale(s):rotate(a)`
builds `S * R`, so a point is rotated first and scaled second. Reading the chain
in the reverse order of writing is the cost of a fluent API; the alternative is
that `m:rotate(a):scale(s)` means the same thing as the other order, which is
worse.

Coordinates are right-handed with column vectors: +x right, +y up, +z toward the
viewer. Angles are radians and counter-clockwise looking down the axis toward
the origin.
--]]

local Math = {}

--------------------------------------------------------------------------------
-- Vec3
--------------------------------------------------------------------------------

--- @class canvas.Vec3
--- @field x number
--- @field y number
--- @field z number
--- @field w number Fourth component: 1 for a point, 0 for a direction.
local Vec3 = {}
Vec3.__index = Vec3

Math.Vec3 = Vec3

--- @param x? number
--- @param y? number
--- @param z? number
--- @param w? number 1 for a point (the default), 0 for a direction.
--- @return canvas.Vec3
function Vec3.new(x, y, z, w)
  return setmetatable({ x = x or 0, y = y or 0, z = z or 0, w = w or 1 }, Vec3)
end

--- @param v canvas.Vec3
--- @return canvas.Vec3
function Vec3:add(v) return Vec3.new(self.x + v.x, self.y + v.y, self.z + v.z, self.w) end

--- @param v canvas.Vec3
--- @return canvas.Vec3
function Vec3:sub(v) return Vec3.new(self.x - v.x, self.y - v.y, self.z - v.z, self.w) end

--- @param s number
--- @return canvas.Vec3
function Vec3:scale(s) return Vec3.new(self.x * s, self.y * s, self.z * s, self.w) end

--- @param v canvas.Vec3
--- @return number
function Vec3:dot(v) return self.x * v.x + self.y * v.y + self.z * v.z end

--- @param v canvas.Vec3
--- @return canvas.Vec3
function Vec3:cross(v)
  return Vec3.new(
    self.y * v.z - self.z * v.y,
    self.z * v.x - self.x * v.z,
    self.x * v.y - self.y * v.x,
    0
  )
end

--- @return number
function Vec3:length()
  local x, y, z = self.x, self.y, self.z
  return math.sqrt(x * x + y * y + z * z)
end

--- Unit vector in the same direction. A zero vector has no direction, so it
--- comes back unchanged rather than producing nan.
--- @return canvas.Vec3
function Vec3:normalize()
  local len = self:length()
  if len == 0 then return Vec3.new(0, 0, 0, self.w) end
  return self:scale(1 / len)
end

--- The three basis axes, as directions.
---
--- These exist so a rotation names its axis with a value rather than a letter:
--- `m:rotate(a, Vec3.Y)` reads as math, while `m:rotate(a, 'y')` needed a string
--- branch inside `rotate` and a separate Rodrigues path for everything else. As a
--- direction, an axis carries w = 0, so translating along it is not expressible.
---
--- They are shared constants handed to every call site in the process, so
--- nothing may write to them. `rotate` only reads, which is what makes that safe.
--- @type canvas.Vec3
Vec3.X = Vec3.new(1, 0, 0, 0)
--- @type canvas.Vec3
Vec3.Y = Vec3.new(0, 1, 0, 0)
--- @type canvas.Vec3
Vec3.Z = Vec3.new(0, 0, 1, 0)

--------------------------------------------------------------------------------
-- Matrix3
--------------------------------------------------------------------------------

-- Stored row-major as sixteen numbers, m[1] through m[16]. Row r, column c is
-- m[(r - 1) * 4 + c]. Translation sits in the fourth column (m[4], m[8], m[12]),
-- which is what makes `transform` a single multiply for points and directions
-- alike: a direction carries w = 0, so the translation column multiplies out.

--- @class canvas.Matrix3
--- @field m number[] Sixteen numbers, row-major.
local Matrix3 = {}
Matrix3.__index = Matrix3

Math.Matrix3 = Matrix3

--- @return canvas.Matrix3
function Matrix3.new()
  return setmetatable({
    m = { 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 },
  }, Matrix3)
end

--- Return this matrix to the identity.
--- @return canvas.Matrix3 self
function Matrix3:reset()
  local m = self.m
  m[1], m[2], m[3], m[4] = 1, 0, 0, 0
  m[5], m[6], m[7], m[8] = 0, 1, 0, 0
  m[9], m[10], m[11], m[12] = 0, 0, 1, 0
  m[13], m[14], m[15], m[16] = 0, 0, 0, 1
  return self
end

--- Post-multiply by `other`, i.e., self = self * other.
--- @param other canvas.Matrix3
--- @return canvas.Matrix3 self
function Matrix3:multiply(other)
  local a, b = self.m, other.m
  local r = {}
  for row = 0, 3 do
    local i = row * 4
    local a1, a2, a3, a4 = a[i + 1], a[i + 2], a[i + 3], a[i + 4]
    r[i + 1] = a1 * b[1] + a2 * b[5] + a3 * b[9] + a4 * b[13]
    r[i + 2] = a1 * b[2] + a2 * b[6] + a3 * b[10] + a4 * b[14]
    r[i + 3] = a1 * b[3] + a2 * b[7] + a3 * b[11] + a4 * b[15]
    r[i + 4] = a1 * b[4] + a2 * b[8] + a3 * b[12] + a4 * b[16]
  end
  for i = 1, 16 do
    a[i] = r[i]
  end
  return self
end

--- Scale by a factor per axis. A missing axis keeps its factor at 1, so
--- `:scale(2)` scales uniformly.
--- @param sx number
--- @param sy? number
--- @param sz? number
--- @return canvas.Matrix3 self
function Matrix3:scale(sx, sy, sz)
  return self:multiply(setmetatable({
    m = { sx, 0, 0, 0, 0, sy or sx, 0, 0, 0, 0, sz or sx, 0, 0, 0, 0, 1 },
  }, Matrix3))
end

--- Move by an offset.
--- @param x number
--- @param y number
--- @param z number
--- @return canvas.Matrix3 self
function Matrix3:translate(x, y, z)
  return self:multiply(setmetatable({
    m = { 1, 0, 0, x, 0, 1, 0, y, 0, 0, 1, z, 0, 0, 0, 1 },
  }, Matrix3))
end

--- Rotate by `angle` radians about an axis.
---
--- `axis` is any `Vec3`; the common cases are the statics, so x, y, and z are
--- `Vec3.X`, `Vec3.Y`, and `Vec3.Z`. An example of why the general form earns its
--- keep: rotating about `Vec3.new(1, 1, 1)` spins a shape around its diagonal,
--- which no single basis axis can express.
---
--- Defaults to `Vec3.Z`, which is the axis a 2D caller means when it says
--- "rotate" and names nothing.
---
--- The axis is normalized here, so callers need not pre-normalize: an axis is
--- only ever used to pick a direction.
--- @param angle number Radians.
--- @param axis? canvas.Vec3
--- @return canvas.Matrix3 self
function Matrix3:rotate(angle, axis)
  axis = axis or Vec3.Z
  -- A string axis was accepted once. Failing here names the contract; without the
  -- check the string would reach `normalize` below and report a nil method call,
  -- which points at the wrong place.
  assert(type(axis) == 'table' and axis.normalize, 'rotate: axis must be a Vec3, e.g. Vec3.Y')

  local c, s = math.cos(angle), math.sin(angle)
  -- Rodrigues: for a unit axis n, R = I + sin(t) [n]x + (1 - cos(t)) [n]x^2.
  local n = axis:normalize()
  local x, y, z = n.x, n.y, n.z
  local t = 1 - c
  local m = {
    c + x * x * t,
    x * y * t - z * s,
    x * z * t + y * s,
    0,
    y * x * t + z * s,
    c + y * y * t,
    y * z * t - x * s,
    0,
    z * x * t - y * s,
    z * y * t + x * s,
    c + z * z * t,
    0,
    0,
    0,
    0,
    1,
  }
  return self:multiply(setmetatable({ m = m }, Matrix3))
end

--- Transform a point or direction, returning three numbers.
---
--- Returns numbers rather than a `Vec3` so it can be called once per pixel
--- without allocating; a per-pixel table would turn a frame into tens of
--- thousands of short-lived objects. Pass `w` as 0 for a direction, which
--- ignores the translation column.
--- @param x number
--- @param y number
--- @param z number
--- @param w? number 1 for a point (the default), 0 for a direction.
--- @return number x
--- @return number y
--- @return number z
--- @return number w
function Matrix3:transform(x, y, z, w)
  w = w or 1
  local m = self.m
  return m[1] * x + m[2] * y + m[3] * z + m[4] * w,
    m[5] * x + m[6] * y + m[7] * z + m[8] * w,
    m[9] * x + m[10] * y + m[11] * z + m[12] * w,
    m[13] * x + m[14] * y + m[15] * z + m[16] * w
end

--- Invert a rigid transform, i.e. one built only from rotations and
--- translations.
---
--- A camera pose is exactly that kind of transform, and its inverse is cheap
--- because a rotation's inverse is its transpose. An example of why this exists:
--- moving the camera right by one unit must make the world appear one unit to the
--- left, so the view matrix is the *inverse* of the camera's pose, and applying
--- the pose directly would move the world instead of the eye.
---
--- The upper-left 3x3 must be orthonormal -- no scale, no shear -- because that
--- is the property that makes the transpose the inverse.
--- @return canvas.Matrix3 self
function Matrix3:invert_rigid()
  local m = self.m
  -- The translation is read before the column is overwritten.
  local tx, ty, tz = m[4], m[8], m[12]
  -- Transpose the rotation block in place: new (i,j) is old (j,i).
  m[2], m[5] = m[5], m[2]
  m[3], m[9] = m[9], m[3]
  m[7], m[10] = m[10], m[7]
  -- The translation column becomes -R^T * t, using the transposed rows.
  m[4] = -(m[1] * tx + m[2] * ty + m[3] * tz)
  m[8] = -(m[5] * tx + m[6] * ty + m[7] * tz)
  m[12] = -(m[9] * tx + m[10] * ty + m[11] * tz)
  return self
end

--------------------------------------------------------------------------------
-- Camera
--------------------------------------------------------------------------------

-- A camera is a pose plus the numbers a perspective divide needs. It exists
-- because every scene that draws a 3D thing repeats the same three steps: turn
-- world coordinates into camera space, divide by depth, and map the result onto
-- the canvas. Putting those in one place states the convention for "+y is up"
-- and "the eye looks down -z" once instead of once per scene.

--- @class canvas.Camera
--- @field pose canvas.Matrix3 Where the eye is and which way it faces, in world space.
--- @field view canvas.Matrix3 World to camera space: the inverse of `pose`.
--- @field w integer Viewport width in pixels.
--- @field h integer Viewport height in pixels.
--- @field focal number Focal length in pixels.
--- @field near number Depths at or below this count as behind the eye.
local Camera = {}
Camera.__index = Camera

Math.Camera = Camera

--- @param w integer
--- @param h integer
--- @return canvas.Camera
function Camera.new(w, h)
  return setmetatable({
    pose = Matrix3.new(),
    view = Matrix3.new(),
    w = w,
    h = h,
    -- A 50mm-equivalent lens on a viewport this size: long enough that straight
    -- edges stay straight and short enough that the scene fills the frame.
    focal = h * 1.25,
    near = 0.05,
  }, Camera)
end

--- Recompute the view from the pose.
---
--- The pose says where the eye is; the view says how to undo that. Keeping both
--- is what lets a scene move the camera with ordinary `translate`/`rotate` calls
--- without thinking in inverted coordinates.
--- @return canvas.Camera self
function Camera:sync()
  local m = self.view.m
  local p = self.pose.m
  for i = 1, 16 do
    m[i] = p[i]
  end
  self.view:invert_rigid()
  return self
end

--- Return the camera to the origin looking down -z, keeping viewport and lens.
--- @return canvas.Camera self
function Camera:reset()
  self.pose:reset()
  return self:sync()
end

--- @param w integer
--- @param h integer
--- @return canvas.Camera self
function Camera:resize(w, h)
  self.w, self.h = w, h
  self.focal = h * 1.25
  return self
end

--- Move the eye. Chainable, like the pose matrix it drives.
--- @param x number
--- @param y number
--- @param z number
--- @return canvas.Camera self
function Camera:translate(x, y, z)
  self.pose:translate(x, y, z)
  return self:sync()
end

--- Turn the eye.
--- @param angle number Radians.
--- @param axis? canvas.Vec3 One of `Vec3.X`, `Vec3.Y`, `Vec3.Z`, or any axis. Defaults to `Vec3.Z`.
--- @return canvas.Camera self
function Camera:rotate(angle, axis)
  self.pose:rotate(angle, axis)
  return self:sync()
end

--- Rotate a direction into camera space. Directions ignore translation, so this
--- is the call for ray directions and surface normals.
--- @param x number
--- @param y number
--- @param z number
--- @return number x
--- @return number y
--- @return number z
function Camera:direction(x, y, z)
  local cx, cy, cz = self.view:transform(x, y, z, 0)
  return cx, cy, cz
end

--- Project a world point onto the canvas.
---
--- Returns nil for the screen coordinates when the point is behind the eye: a
--- divide by a non-positive depth mirrors the point through the center, which
--- draws geometry that should be invisible.
---
--- Camera space has +y up and the canvas has +y down, so the screen y is flipped
--- here. Doing it in one place is why scenes do not each carry a minus sign.
--- @param x number
--- @param y number
--- @param z number
--- @return number? sx Screen column in pixels.
--- @return number? sy Screen row in pixels.
--- @return number depth Depth in camera space, positive in front of the eye.
function Camera:project(x, y, z)
  local cx, cy, cz = self.view:transform(x, y, z, 1)
  -- The eye looks down -z, so a point in front has a negative camera-space z.
  local depth = -cz
  if depth <= self.near then return nil, nil, 0 end
  local inv = self.focal / depth
  return self.w * 0.5 + cx * inv, self.h * 0.5 - cy * inv, depth
end

return Math

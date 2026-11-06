--- @diagnostic disable: assign-type-mismatch
--- @diagnostic disable: call-non-callable
--- @diagnostic disable: duplicate-require
--- @diagnostic disable: duplicate-set-field
--- @diagnostic disable: missing-fields
--- @diagnostic disable: need-check-nil
--- @diagnostic disable: param-type-mismatch
--- @diagnostic disable: return-type-mismatch
--- @diagnostic disable: type-not-found
--- @diagnostic disable: undefined-field
--- @diagnostic disable: unresolved-require
--- @diagnostic disable: unused

--- Tests for the canvas math layer: Vec3, Matrix3, and Camera.
---
--- Runs in-process (host) nvim: these are pure functions over numbers, so there
--- is no terminal, buffer, or timing involved. The camera assertions use known
--- projections rather than observed values, so a sign flip or a transposed
--- matrix fails here instead of showing up as a subtly wrong picture.

local Math = require 'canvas.math'

local Vec3 = Math.Vec3
local Matrix3 = Math.Matrix3
local Camera = Math.Camera

--- Compare numbers to within a tolerance. Matrix products accumulate rounding,
--- so exact equality would fail on correct arithmetic.
--- @param a number
--- @param b number
--- @param tol? number
local function near(a, b, tol)
  tol = tol or 1e-9
  if math.abs(a - b) > tol then
    error(('expected %.12f to be within %g of %.12f'):format(a, tol, b), 2)
  end
end

describe('canvas: Vec3', function()
  it('defaults to a point and zero components', function()
    local v = Vec3.new()
    assert.are.same(0, v.x)
    assert.are.same(0, v.y)
    assert.are.same(0, v.z)
    assert.are.same(1, v.w, 'w defaults to 1 so it is a point')
  end)

  it('keeps w through arithmetic, so a direction stays a direction', function()
    -- The fourth component is what makes a direction ignore translation later.
    -- Losing it in `add` would silently turn every direction into a point.
    local d = Vec3.new(1, 0, 0, 0)
    assert.are.same(0, d:add(Vec3.new(1, 1, 1)).w)
    assert.are.same(0, d:scale(3).w)
  end)

  it('adds, subtracts, and scales componentwise', function()
    local a = Vec3.new(1, 2, 3)
    local b = Vec3.new(4, 5, 6)
    local sum = a:add(b)
    assert.are.same(5, sum.x)
    assert.are.same(7, sum.y)
    assert.are.same(9, sum.z)
    local diff = b:sub(a)
    assert.are.same(3, diff.x)
    assert.are.same(3, diff.y)
    assert.are.same(3, diff.z)
    local scaled = a:scale(2)
    assert.are.same(2, scaled.x)
    assert.are.same(4, scaled.y)
    assert.are.same(6, scaled.z)
  end)

  it('computes dot and cross products', function()
    local a, b = Vec3.new(1, 0, 0), Vec3.new(0, 1, 0)
    assert.are.same(0, a:dot(b))
    local c = a:cross(b)
    -- Right-handed: x cross y is +z.
    assert.are.same(0, c.x)
    assert.are.same(0, c.y)
    assert.are.same(1, c.z)
    assert.are.same(0, c.w, 'a cross product is a direction')
  end)

  it('normalizes to unit length and leaves a zero vector alone', function()
    local n = Vec3.new(3, 4, 0):normalize()
    near(n:length(), 1)
    near(n.x, 0.6)
    near(n.y, 0.8)
    -- A zero vector has no direction; returning nan would poison every
    -- subsequent sum it touches, so it comes back as zero.
    local z = Vec3.new(0, 0, 0):normalize()
    assert.are.same(0, z.x)
    assert.are.same(0, z.y)
    assert.are.same(0, z.z)
  end)
end)

describe('canvas: Matrix3', function()
  it('starts as the identity', function()
    local m = Matrix3.new()
    local x, y, z = m:transform(3, -4, 5)
    assert.are.same(3, x)
    assert.are.same(-4, y)
    assert.are.same(5, z)
  end)

  it('translates a point but not a direction', function()
    -- This is the whole reason for a 4x4: w selects whether the translation
    -- column applies, so points and directions share one multiply.
    local m = Matrix3.new():translate(10, 20, 30)
    local x, y, z = m:transform(1, 2, 3, 1)
    assert.are.same(11, x)
    assert.are.same(22, y)
    assert.are.same(33, z)
    local dx, dy, dz = m:transform(1, 2, 3, 0)
    assert.are.same(1, dx)
    assert.are.same(2, dy)
    assert.are.same(3, dz)
  end)

  it('scales per axis, defaulting the others to the same factor', function()
    local uniform = Matrix3.new():scale(2)
    assert.are.same(6, select(1, uniform:transform(3, 4, 5)))
    assert.are.same(8, select(2, uniform:transform(3, 4, 5)))
    assert.are.same(10, select(3, uniform:transform(3, 4, 5)))

    local per_axis = Matrix3.new():scale(2, 3, 4)
    assert.are.same(6, select(1, per_axis:transform(3, 4, 5)))
    assert.are.same(12, select(2, per_axis:transform(3, 4, 5)))
    assert.are.same(20, select(3, per_axis:transform(3, 4, 5)))
  end)

  it('exposes the three basis axes as statics', function()
    -- The statics are what call sites pass instead of the string 'x'/'y'/'z',
    -- so they have to be ordinary Vec3s that the Rodrigues form accepts. An axis
    -- is a direction, not a point, so w is 0 and translation cannot apply.
    assert.are.same(1, Vec3.X.x)
    assert.are.same(0, Vec3.X.y)
    assert.are.same(0, Vec3.X.z)
    assert.are.same(0, Vec3.X.w, 'an axis is a direction')

    assert.are.same(1, Vec3.Y.y)
    assert.are.same(1, Vec3.Z.z)

    -- Rotating about a static must not consume or mutate it: the same constant is
    -- handed to every call site in the process.
    local before = { x = Vec3.Y.x, y = Vec3.Y.y, z = Vec3.Y.z, w = Vec3.Y.w }
    Matrix3.new():rotate(math.pi / 3, Vec3.Y)
    assert.are.same(before.x, Vec3.Y.x)
    assert.are.same(before.y, Vec3.Y.y)
    assert.are.same(before.z, Vec3.Y.z)
    assert.are.same(before.w, Vec3.Y.w)
  end)

  it('rotates about each axis in the right direction', function()
    -- Counter-clockwise looking from the positive end of the axis toward the
    -- origin, which is the usual convention and easy to get backwards.
    local x = select(1, Matrix3.new():rotate(math.pi / 2, Vec3.X):transform(0, 1, 0))
    near(x, 0)
    local y = select(2, Matrix3.new():rotate(math.pi / 2, Vec3.X):transform(0, 1, 0))
    near(y, 0)
    local z = select(3, Matrix3.new():rotate(math.pi / 2, Vec3.X):transform(0, 1, 0))
    near(z, 1)

    -- About y, +z goes to +x.
    local rx = select(1, Matrix3.new():rotate(math.pi / 2, Vec3.Y):transform(0, 0, 1))
    near(rx, 1)

    -- About z, +x goes to +y.
    local zy = select(2, Matrix3.new():rotate(math.pi / 2, Vec3.Z):transform(1, 0, 0))
    near(zy, 1)
  end)

  it('rejects a string axis instead of failing deep in normalize', function()
    -- Strings used to be accepted here. Silently throwing "attempt to call
    -- method 'normalize' (a nil value)" from inside the Rodrigues branch points
    -- at the wrong place, so the axis is checked where the contract is stated.
    assert.has_error(
      function() Matrix3.new():rotate(math.pi / 2, 'y') end,
      'rotate: axis must be a Vec3, e.g. Vec3.Y'
    )
  end)

  it('rotates about z when no axis is given', function()
    -- The default is Vec3.Z, so the shortest call keeps the old meaning.
    local y = select(2, Matrix3.new():rotate(math.pi / 2):transform(1, 0, 0))
    near(y, 1)
  end)

  it('rotates about an arbitrary axis', function()
    -- A full turn about any axis is the identity, whatever the axis.
    local m = Matrix3.new():rotate(2 * math.pi, Vec3.new(1, 2, 3))
    local x, y, z = m:transform(1, 2, 3)
    near(x, 1, 1e-9)
    near(y, 2, 1e-9)
    near(z, 3, 1e-9)
  end)

  it('chains transforms in the order they are written', function()
    -- Post-multiply means each call applies its transform *after* the ones
    -- already in the matrix. So `:translate(1):scale(2)` is T*S: a point at
    -- (1,0,0) is scaled first to (2,0,0) and then translated to (3,0,0).
    -- Writing the calls the other way round gives S*T, which lands at (4,0,0),
    -- and the two differing is what makes the order observable.
    local translate_then_scale =
      select(1, Matrix3.new():translate(1, 0, 0):scale(2):transform(1, 0, 0))
    local scale_then_translate =
      select(1, Matrix3.new():scale(2):translate(1, 0, 0):transform(1, 0, 0))
    assert.are.same(3, translate_then_scale)
    assert.are.same(4, scale_then_translate)
  end)

  it('multiplies in place without corrupting the operands', function()
    local a = Matrix3.new():translate(1, 0, 0)
    local b = Matrix3.new():scale(2)
    a:multiply(b)
    -- b must be untouched: it is a value, not a scratch buffer.
    local x, y = b:transform(1, 1, 1)
    assert.are.same(2, x)
    assert.are.same(2, y)
  end)

  it('resets back to the identity', function()
    local m = Matrix3.new():translate(5, 6, 7):scale(3):reset()
    local x, y, z = m:transform(1, 2, 3)
    assert.are.same(1, x)
    assert.are.same(2, y)
    assert.are.same(3, z)
  end)
end)

describe('canvas: Camera', function()
  it('projects a point in front of the eye to the center of the view', function()
    -- Identity view: the eye sits at the origin looking down -z, so a point on
    -- the axis lands in the middle of the canvas at any depth.
    local cam = Camera.new(100, 50)
    local sx, sy, depth = cam:project(0, 0, -10)
    assert.are.same(50, sx)
    assert.are.same(25, sy)
    assert.are.same(10, depth)
  end)

  it('returns nil for points behind the eye', function()
    -- A negative depth would mirror the point through the center and draw
    -- geometry that should not be visible at all.
    local cam = Camera.new(100, 50)
    local sx, sy = cam:project(0, 0, 10)
    assert.is_nil(sx)
    assert.is_nil(sy)
  end)

  it('flips y so that up in the world is up on screen', function()
    -- The canvas counts rows downward and camera space counts y upward, so this
    -- conversion exists exactly once, here.
    local cam = Camera.new(100, 50)
    local _, above = cam:project(0, 1, -10)
    local _, below = cam:project(0, -1, -10)
    assert.is_true(above < below, 'positive world y must be higher on screen')
  end)

  it('shrinks with distance, which is what makes it a perspective camera', function()
    local cam = Camera.new(100, 100)
    local near_x = cam:project(1, 0, -5)
    local far_x = cam:project(1, 0, -50)
    local center = 50
    assert.is_true(math.abs(near_x - center) > math.abs(far_x - center))
  end)

  it('moves the view when translated, and leaves directions alone', function()
    local cam = Camera.new(100, 50):translate(1, 0, 0)
    -- The eye moved right by 1, so a point at the world origin now appears left
    -- of center.
    local sx = cam:project(0, 0, -10)
    assert.is_true(sx < 50, 'the point should sit left of center')
    -- A direction has w = 0, so the same translation does not touch it.
    local dx, dy, dz = cam:direction(0, 0, -1)
    assert.are.same(0, dx)
    assert.are.same(0, dy)
    assert.are.same(-1, dz)
  end)

  it('turns the view when rotated', function()
    -- Turning the camera a quarter turn about y brings the world's -x side into
    -- view: the point that was to the camera's left is now straight ahead.
    local cam = Camera.new(100, 50):rotate(math.pi / 2, Vec3.Y)
    local sx = cam:project(-10, 0, 0)
    near(sx, 50, 1e-6)
  end)

  it('recomputes the lens when resized', function()
    local cam = Camera.new(100, 50)
    local short_focal = cam.focal
    cam:resize(200, 100)
    local long_focal = cam.focal
    assert.are.same(2 * short_focal, long_focal, 'focal scales with the viewport')
    assert.are.same(100, select(1, cam:project(0, 0, -10)))
  end)

  it('builds the view as the inverse of the pose', function()
    -- The view must undo the pose, or moving the camera would move the world.
    -- Composing the two has to be the identity.
    local cam = Camera.new(100, 50):translate(3, -2, 5):rotate(0.7, Vec3.Y):rotate(0.3, Vec3.X)
    local pose = cam.pose
    local view = cam.view
    local identity = Matrix3.new()
    identity:multiply(pose)
    identity:multiply(view)
    for i = 1, 16 do
      near(identity.m[i], Matrix3.new().m[i], 1e-9)
    end
  end)

  it('lets a scene place the eye in world coordinates', function()
    -- A camera backed off along +z looking at the origin: with the eye at
    -- z = +8 the world origin is 8 units away and centered.
    local cam = Camera.new(100, 50):translate(0, 0, 8)
    local sx, sy, depth = cam:project(0, 0, 0)
    near(sx, 50)
    near(sy, 25)
    near(depth, 8)
  end)
end)

describe('canvas: camera wiring', function()
  local Canvas = require 'canvas'

  it('gives every canvas a camera sized to it', function()
    -- Scenes receive the canvas and load no modules, so the camera has to live
    -- on it. Taking the size from the buffer is what stops a scene from
    -- hard-coding a viewport that disagrees with the picture.
    local c = Canvas.new(200, 100)
    assert.is_not_nil(c.camera)
    assert.are.same(200, c.camera.w)
    assert.are.same(100, c.camera.h)
  end)

  it('keeps the camera in step with a resize', function()
    -- The lens is derived from the height, so a resized canvas that kept the old
    -- focal length would render the same object at a different size than the
    -- buffer implies.
    local c = Canvas.new(100, 50)
    local short_focal = c.camera.focal
    c:resize(200, 100)
    assert.are.same(200, c.camera.w)
    assert.are.same(100, c.camera.h)
    local long_focal = c.camera.focal
    assert.are.same(2 * short_focal, long_focal)
  end)

  it('exposes the math types for scene code', function()
    -- Scenes are loaded with dofile and never require modules, so the library is
    -- their only route to the math types.
    assert.is_not_nil(Canvas.Math, 'Canvas.Math reaches Vec3 and Camera')
    assert.is_not_nil(Canvas.Math.Vec3)
    assert.is_not_nil(Canvas.Math.Matrix3)
    assert.is_not_nil(Canvas.Math.Camera)
  end)

  it('projects through the canvas camera at its own viewport center', function()
    local c = Canvas.new(80, 40)
    local sx, sy = c.camera:project(0, 0, -7)
    assert.are.same(40, sx)
    assert.are.same(20, sy)
  end)
end)

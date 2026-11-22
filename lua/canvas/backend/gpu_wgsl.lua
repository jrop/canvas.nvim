--- The GPU backend's compute shader, as WGSL source.
---
--- A frame's commands are drawn together, in a fixed number of passes rather
--- than a few per command, so the GPU always has many threads to run:
---
--- 1. `deposit_main`, one thread per edge of every command at once. Each edge
---    adds the signed area it sweeps, row by row, into its command's own
---    region of the accumulation buffer, as `raster.lua`'s `deposit` does. A
---    region is the command's bounding box, so commands never share cells.
---    Edges in one region do share cells, so the adds are atomic, and atomics
---    on a GPU are integers: areas are fixed point, `SCALE` units per pixel.
--- 2. `scan_narrow_main` and `scan_main`, every command's rows at once: each
---    row's running sum becomes coverage under the fill rule, stored back in
---    place as a float's bits. A narrow command's rows get a thread each. A
---    wide command's rows get a workgroup each, because one thread walking a
---    2000-pixel row cell by cell leaves the frame waiting on it: the row goes
---    through shared memory a block at a time, each thread sums its own run of
---    the block, those totals become running totals, and each thread walks its
---    run again from its total. Text has no edges: instead, `glyphs_main`,
---    once per font, covers every text command in it at once, one workgroup
---    per 16x16 tile of a command's box that glyphs reach. Each thread stores the area of the set
---    glyph cells over its pixel, capped at 1, which is what the CPU's
---    exact-area rasterizer gives those cells' rectangles. It loops over only
---    the glyphs its tile lists, rather than every glyph of the command.
--- 3. `composite_main` (images) or `mask_main` (masks), once per run of
---    commands drawing into the same target. One workgroup per 16x16 tile and
---    one thread per pixel (per 4 pixels of a mask): the thread reads its pixel
---    once, applies the commands listed for its tile in order, each with
---    the CPU backend's blend formulas, and writes the pixel once.
---
--- Integer sums do not depend on the order of the adds, so the coverage is the
--- same however the threads run. An image surface is an `array<u32>` of packed
--- RGBA, red in the low byte, the byte order the CPU stores. A mask surface
--- packs four coverage bytes per word, its rows padded to whole words.
-- A level-one long string, because the WGSL itself contains `]]`.
return [=[
// 2^24 fixed-point units per pixel of area. A cell's sum stays within an
// i32 for up to 128 windings, and rounding each deposit to 2^-24 keeps a
// row's accumulated error far below one level of an 8-bit channel.
const SCALE: f32 = 16777216.0;
// Below 1/1000 of a pixel nothing would change once rounded to a byte.
const MIN_COVERAGE: f32 = 0.001;
const TILE: u32 = 16u;

// One command. Must match canvas_gpu_cmd in gpu.lua, field for field.
struct Cmd {
  // The bounding box in target pixels: the columns and rows it can reach.
  bx0: u32, by0: u32, bx1: u32, by1: u32,
  // Its region: the first cell, the cells per row (box width + 2), its first
  // row in the scan's numbering, and its rows (0 when it has no region).
  acc: u32, cw: u32, row: u32, rows: u32,
  // 1 when every pixel of the box is fully covered (a whole-target paint).
  full: u32,
  rule: u32, mode: u32, paint: u32,
  opacity: f32, cr: f32, cg: f32, cb: f32, ca: f32,
  inv: u32, ma: f32, mb: f32, mc: f32, md: f32, me: f32, mf: f32,
  gkind: u32, lut: u32, gx: f32, gy: f32, gdx: f32, gdy: f32, gr: f32,
  sx: u32, sy: u32, sw: u32, sh: u32, sstride: u32, nearest: u32,
  x0: f32, y0: f32, stepx: f32, stepy: f32,
  // 1 when the run's clip mask limits it.
  clip: u32,
  // Text: the size of one glyph pixel.
  gscale: f32,
}

// One run of commands drawing into one target. Must match canvas_gpu_run.
struct Run {
  tx: u32, ty: u32, tw: u32, th: u32,
  // The target surface's row length: words for an image, bytes for a mask.
  stride: u32,
  // The tile grid: its origin in target pixels, its size in tiles, and its
  // first entry in `ranges`.
  ox: u32, oy: u32, tiles_x: u32, tiles_y: u32, tiles: u32,
  // The clip mask's row length in bytes, for the commands that use it.
  cstride: u32,
  pad0: u32, pad1: u32, pad2: u32, pad3: u32, pad4: u32,
}

struct Batch {
  cmds: u32, rows: u32, edges: u32,
  // Rows of narrow commands, numbered first, and the entries of `order`.
  narrow: u32, ordered: u32,
  pad0: u32, pad1: u32, pad2: u32,
}

@group(0) @binding(0) var<storage, read> cmds: array<Cmd>;
@group(0) @binding(1) var<storage, read> edges: array<vec4<f32>>;
@group(0) @binding(2) var<storage, read> edge_cmd: array<u32>;
@group(0) @binding(3) var<storage, read_write> acc: array<atomic<i32>>;
@group(0) @binding(4) var<uniform> batch: Batch;
@group(0) @binding(5) var<storage, read_write> dst: array<u32>;
@group(0) @binding(6) var<storage, read> lut: array<u32>;
@group(0) @binding(7) var<storage, read> src: array<u32>;
@group(0) @binding(8) var<storage, read> clipm: array<u32>;
@group(0) @binding(9) var<uniform> run: Run;
@group(0) @binding(10) var<storage, read> ranges: array<vec2<u32>>;
@group(0) @binding(11) var<storage, read> tile_cmds: array<u32>;
// Each placed glyph: its bitmap's top-left corner in target pixels, and its
// index in `font`, as a float.
@group(0) @binding(12) var<storage, read> glyph_at: array<vec4<f32>>;
// A font's bitmaps: per glyph, four words (where its rows start, its width,
// its height, unused), then every glyph's rows, one word each, the leftmost
// pixel in the highest of `width` bits.
@group(0) @binding(13) var<storage, read> font: array<u32>;
// The tiles of the text commands' boxes that glyphs reach, in one font: the
// command, the tile's number in its box, row by row, and the first and count
// of the glyphs in `glyph_at` that reach it.
@group(0) @binding(14) var<storage, read> glyph_tiles: array<vec4<u32>>;
// The commands with rows, in the order of their rows: narrow ones first.
@group(0) @binding(15) var<storage, read> order: array<u32>;

// ---------------------------------------------------------------------------
// Pass 1: deposits
// ---------------------------------------------------------------------------

fn put(i: i32, v: f32) {
  atomicAdd(&acc[i], i32(round(v * SCALE)));
}

// raster.lua's deposit, in command `c`'s region: one edge's signed area, row
// by row, x already within 0..box width.
fn deposit(c: Cmd, ax0: f32, ay0: f32, ax1: f32, ay1: f32) {
  if (ay0 == ay1) { return; }
  var x0 = ax0; var y0 = ay0; var x1 = ax1; var y1 = ay1;
  var dir = 1.0;
  if (y0 > y1) {
    dir = -1.0;
    x0 = ax1; y0 = ay1; x1 = ax0; y1 = ay0;
  }
  let dxdy = (x1 - x0) / (y1 - y0);
  let xlo = min(x0, x1);
  let xhi = max(x0, x1);
  if (y0 < 0.0) {
    x0 = x0 - y0 * dxdy;
    y0 = 0.0;
  }
  y1 = min(y1, f32(c.by1 - c.by0));
  if (y0 >= y1) { return; }
  let cw = i32(c.cw);
  let base = i32(c.acc);
  var x = x0;
  for (var y = i32(floor(y0)); y < i32(ceil(y1)); y++) {
    let fy = f32(y);
    let dy = min(fy + 1.0, y1) - max(fy, y0);
    let xnext = min(max(x + dxdy * dy, xlo), xhi);
    let d = dy * dir;
    let xa = min(x, xnext);
    let xb = max(x, xnext);
    let fa = floor(xa);
    let ia = i32(fa);
    let ib = i32(ceil(xb));
    let row = base + y * cw;
    if (ib <= ia + 1) {
      let xm = 0.5 * (x + xnext) - fa;
      put(row + ia, d - d * xm);
      put(row + ia + 1, d * xm);
    } else {
      let s = 1.0 / (xb - xa);
      let x0f = xa - fa;
      let a0 = 0.5 * s * (1.0 - x0f) * (1.0 - x0f);
      let x1f = xb - f32(ib) + 1.0;
      let am = 0.5 * s * x1f * x1f;
      put(row + ia, d * a0);
      if (ib == ia + 2) {
        put(row + ia + 1, d * (1.0 - a0 - am));
      } else {
        let a1 = s * (1.5 - x0f);
        put(row + ia + 1, d * (a1 - a0));
        for (var xi = ia + 2; xi <= ib - 2; xi++) {
          put(row + xi, d * s);
        }
        let a2 = a1 + f32(ib - ia - 3) * s;
        put(row + ib - 1, d * (1.0 - a2 - am));
      }
      put(row + ib, d * am);
    }
    x = xnext;
  }
}

// A point at `t` along the edge, landing exactly on x = 0 or x = bw where the
// edge crosses one, as raster.lua's split does.
fn at(s: vec4<f32>, t: f32, t0: f32, tw: f32, bw: f32) -> vec2<f32> {
  if (t <= 0.0) { return s.xy; }
  if (t >= 1.0) { return s.zw; }
  var x = s.x + (s.z - s.x) * t;
  if (t == t0) { x = 0.0; } else if (t == tw) { x = bw; }
  return vec2<f32>(x, s.y + (s.w - s.y) * t);
}

// raster.lua's segment, in the command's box: split where the edge strictly
// crosses x = 0 or x = bw, flatten the parts outside onto that side, and
// deposit each part.
@compute @workgroup_size(64)
fn deposit_main(@builtin(global_invocation_id) id: vec3<u32>) {
  if (id.x >= batch.edges) { return; }
  let c = cmds[edge_cmd[id.x]];
  let o = vec2<f32>(f32(c.bx0), f32(c.by0));
  let e = edges[id.x];
  let s = vec4<f32>(e.xy - o, e.zw - o);
  let bw = f32(c.bx1 - c.bx0);
  var t0 = 2.0;
  var tw = 2.0;
  if (s.x * s.z < 0.0) { t0 = -s.x / (s.z - s.x); }
  if ((s.x - bw) * (s.z - bw) < 0.0) { tw = (bw - s.x) / (s.z - s.x); }
  let ta = min(min(t0, tw), 1.0);
  let tb = min(max(t0, tw), 1.0);
  var cuts = array<f32, 4>(0.0, ta, tb, 1.0);
  for (var k = 0; k < 3; k++) {
    if (cuts[k + 1] > cuts[k]) {
      let a = at(s, cuts[k], t0, tw, bw);
      let b = at(s, cuts[k + 1], t0, tw, bw);
      deposit(c, clamp(a.x, 0.0, bw), a.y, clamp(b.x, 0.0, bw), b.y);
    }
  }
}

// ---------------------------------------------------------------------------
// Pass 2: coverage
// ---------------------------------------------------------------------------

// Threads per row in `scan_main`.
const SCAN: u32 = 64u;
// The most workgroups a dispatch may have along one dimension; rows past it
// wrap into the next one.
const WRAP: u32 = 65535u;

// Cells each thread scans per block in `scan_main`, and so the block's size.
const PER: u32 = 8u;
const BLOCK: u32 = 512u;

var<workgroup> tile: array<i32, 512>;
var<workgroup> partial: array<i32, 64>;

// Coverage from winding `sum` under command `c`'s fill rule.
fn rule_of(c: Cmd, sum: i32) -> f32 {
  var cov = abs(f32(sum)) / SCALE;
  if (c.rule == 1u) {
    cov = cov % 2.0;
    if (cov > 1.0) { cov = 2.0 - cov; }
    return cov;
  }
  return min(cov, 1.0);
}

// The command whose rows hold row g: the last in `order` starting at or
// before it.
fn row_cmd(g: u32) -> Cmd {
  var lo = 0u;
  var hi = batch.ordered;
  while (lo + 1u < hi) {
    let mid = (lo + hi) / 2u;
    if (cmds[order[mid]].row <= g) { lo = mid; } else { hi = mid; }
  }
  return cmds[order[lo]];
}

// The rows of narrow commands, one thread a row: a short row is over before
// splitting it would pay for the barriers.
@compute @workgroup_size(64)
fn scan_narrow_main(@builtin(global_invocation_id) id: vec3<u32>) {
  let g = id.y * WRAP * SCAN + id.x;
  if (g >= batch.narrow) { return; }
  let c = row_cmd(g);
  let base = c.acc + (g - c.row) * c.cw;
  var sum: i32 = 0;
  for (var x = 0u; x < c.bx1 - c.bx0; x++) {
    sum += atomicLoad(&acc[base + x]);
    atomicStore(&acc[base + x], bitcast<i32>(rule_of(c, sum)));
  }
}

// The rows of wide commands, a workgroup a row.
@compute @workgroup_size(64)
fn scan_main(
  @builtin(workgroup_id) wg: vec3<u32>,
  @builtin(local_invocation_id) l: vec3<u32>,
) {
  // The early return depends only on the row, which the whole workgroup
  // shares, as the barriers below require.
  let g = batch.narrow + wg.y * WRAP + wg.x;
  if (g >= batch.rows) { return; }
  let c = row_cmd(g);
  let base = c.acc + (g - c.row) * c.cw;
  let w = c.bx1 - c.bx0;

  // The row goes in blocks. A block moves between the buffer and the tile
  // with the threads on adjacent cells, i.e. thread l takes cells l, l + 64,
  // and so on, because the GPU fetches adjacent cells together and far-apart
  // ones one by one. In the tile, each thread then scans its own PER adjacent
  // cells. `carry` is the winding the row's earlier blocks leave.
  var carry: i32 = 0;
  for (var start = 0u; start < w; start += BLOCK) {
    for (var k = 0u; k < PER; k++) {
      let x = start + k * SCAN + l.x;
      var v: i32 = 0;
      if (x < w) { v = atomicLoad(&acc[base + x]); }
      tile[k * SCAN + l.x] = v;
    }
    workgroupBarrier();

    // Each thread's total, then the running totals of the threads': Hillis-
    // Steele, 6 rounds for 64 threads. The sums are integers, so their order
    // cannot change them.
    var total: i32 = 0;
    for (var k = 0u; k < PER; k++) {
      total += tile[l.x * PER + k];
    }
    partial[l.x] = total;
    workgroupBarrier();
    for (var step = 1u; step < SCAN; step = step * 2u) {
      var add: i32 = 0;
      if (l.x >= step) { add = partial[l.x - step]; }
      workgroupBarrier();
      partial[l.x] = partial[l.x] + add;
      workgroupBarrier();
    }

    var sum = carry;
    if (l.x > 0u) { sum += partial[l.x - 1u]; }
    for (var k = 0u; k < PER; k++) {
      sum += tile[l.x * PER + k];
      tile[l.x * PER + k] = bitcast<i32>(rule_of(c, sum));
    }
    carry += partial[SCAN - 1u];
    workgroupBarrier();

    for (var k = 0u; k < PER; k++) {
      let x = start + k * SCAN + l.x;
      if (x < w) { atomicStore(&acc[base + x], tile[k * SCAN + l.x]); }
    }
    // The next block reuses the tile and the totals.
    workgroupBarrier();
  }
}

// Text commands' coverage: one workgroup per tile in `glyph_tiles`, and one
// thread per pixel of it, summing the glyphs the tile lists. Glyph cells do
// not overlap within a glyph, and where glyphs overlap the areas add, then
// saturate, as the CPU's rasterizer sums and caps the rectangles' areas.
@compute @workgroup_size(TILE, TILE)
fn glyphs_main(
  @builtin(workgroup_id) wg: vec3<u32>,
  @builtin(local_invocation_id) l: vec3<u32>,
) {
  // The dispatch wraps into rows of WRAP workgroups, so the last row can run
  // past the list.
  let i = wg.y * WRAP + wg.x;
  if (i >= arrayLength(&glyph_tiles)) { return; }
  let t = glyph_tiles[i];
  let c = cmds[t.x];
  let cols = (c.bx1 - c.bx0 + TILE - 1u) / TILE;
  let x = c.bx0 + t.y % cols * TILE + l.x;
  let y = c.by0 + t.y / cols * TILE + l.y;
  if (x >= c.bx1 || y >= c.by1) { return; }
  let s = c.gscale;
  var cov = 0.0;
  for (var k = t.z; k < t.z + t.w; k++) {
    let g = glyph_at[k];
    let info = u32(g.z) * 4u;
    let rows = font[info];
    let gw = font[info + 1u];
    let gh = font[info + 2u];
    // The pixel's left and top edges relative to the glyph's corner.
    let px = f32(x) - g.x;
    let py = f32(y) - g.y;
    if (px + 1.0 <= 0.0 || py + 1.0 <= 0.0 || px >= f32(gw) * s || py >= f32(gh) * s) {
      continue;
    }
    let c0 = u32(max(0.0, floor(px / s)));
    let c1 = min(gw - 1u, u32(floor((px + 1.0) / s)));
    let r0 = u32(max(0.0, floor(py / s)));
    let r1 = min(gh - 1u, u32(floor((py + 1.0) / s)));
    for (var r = r0; r <= r1; r++) {
      let bits = font[rows + r];
      let oy = min(py + 1.0, f32(r + 1u) * s) - max(py, f32(r) * s);
      if (bits == 0u || oy <= 0.0) { continue; }
      for (var col = c0; col <= c1; col++) {
        if ((bits & (1u << (gw - 1u - col))) == 0u) { continue; }
        let ox = min(px + 1.0, f32(col + 1u) * s) - max(px, f32(col) * s);
        if (ox > 0.0) { cov += ox * oy; }
      }
    }
  }
  atomicStore(&acc[c.acc + (y - c.by0) * c.cw + (x - c.bx0)], bitcast<i32>(min(cov, 1.0)));
}

// The coverage command `c` gives pixel x, y of the target.
fn coverage(c: Cmd, x: u32, y: u32) -> f32 {
  if (c.full == 1u) { return 1.0; }
  return bitcast<f32>(atomicLoad(&acc[c.acc + (y - c.by0) * c.cw + (x - c.bx0)]));
}

fn inside(c: Cmd, x: u32, y: u32) -> bool {
  return x >= c.bx0 && x < c.bx1 && y >= c.by0 && y < c.by1;
}

// ---------------------------------------------------------------------------
// Pass 3: compositing
// ---------------------------------------------------------------------------

fn unpack(v: u32) -> vec4<f32> {
  return vec4<f32>(f32(v & 255u), f32((v >> 8u) & 255u), f32((v >> 16u) & 255u), f32(v >> 24u));
}

// Channels already rounded, as the CPU's math.floor(x + 0.5) leaves them.
fn pack(c: vec4<f32>) -> u32 {
  let q = vec4<u32>(clamp(c, vec4<f32>(0.0), vec4<f32>(255.0)));
  return q.x | (q.y << 8u) | (q.z << 16u) | (q.w << 24u);
}

fn round_half_up(v: vec4<f32>) -> vec4<f32> {
  return floor(v + 0.5);
}

fn texel(c: Cmd, x: u32, y: u32) -> vec4<f32> {
  return unpack(src[(c.sy + y) * c.sstride + c.sx + x]);
}

// the CPU backend's bilinear: each corner weighted by its alpha as well as its
// distance, so a transparent neighbor lowers coverage without darkening.
fn bilinear(c: Cmd, fx: f32, fy: f32) -> vec4<f32> {
  let w = i32(c.sw) - 1;
  let h = i32(c.sh) - 1;
  let x0 = i32(floor(fx));
  let y0 = i32(floor(fy));
  let tx = fx - f32(x0);
  let ty = fy - f32(y0);
  let x1 = u32(clamp(x0 + 1, 0, w));
  let y1 = u32(clamp(y0 + 1, 0, h));
  let ux0 = u32(clamp(x0, 0, w));
  let uy0 = u32(clamp(y0, 0, h));
  let p00 = texel(c, ux0, uy0);
  let p10 = texel(c, x1, uy0);
  let p01 = texel(c, ux0, y1);
  let p11 = texel(c, x1, y1);
  let w00 = (1.0 - tx) * (1.0 - ty) * p00.w;
  let w10 = tx * (1.0 - ty) * p10.w;
  let w01 = (1.0 - tx) * ty * p01.w;
  let w11 = tx * ty * p11.w;
  let a = w00 + w10 + w01 + w11;
  if (a <= 0.0) { return vec4<f32>(0.0); }
  let rgb = (p00.xyz * w00 + p10.xyz * w10 + p01.xyz * w01 + p11.xyz * w11) / a;
  return vec4<f32>(rgb, a);
}

// the CPU backend's color_at for pixel x, y of the target.
fn paint_at(c: Cmd, x: u32, y: u32) -> vec4<f32> {
  if (c.paint == 0u) { return vec4<f32>(c.cr, c.cg, c.cb, c.ca); }
  var lx = f32(x) + 0.5;
  var ly = f32(y) + 0.5;
  if (c.inv == 1u) {
    let nx = c.ma * lx + c.mc * ly + c.me;
    let ny = c.mb * lx + c.md * ly + c.mf;
    lx = nx;
    ly = ny;
  }
  if (c.paint == 1u) {
    var t: f32;
    if (c.gkind == 0u) {
      t = (lx - c.gx) * c.gdx + (ly - c.gy) * c.gdy;
    } else {
      let dx = lx - c.gx;
      let dy = ly - c.gy;
      t = sqrt(dx * dx + dy * dy) / c.gr;
    }
    t = clamp(t, 0.0, 1.0);
    return unpack(lut[c.lut + u32(floor(t * 255.0 + 0.5))]);
  }
  let fx = (lx - c.x0) * c.stepx;
  let fy = (ly - c.y0) * c.stepy;
  if (c.nearest == 0u) { return bilinear(c, fx - 0.5, fy - 0.5); }
  let nx = u32(floor(clamp(fx, 0.0, f32(c.sw - 1u))));
  let ny = u32(floor(clamp(fy, 0.0, f32(c.sh - 1u))));
  return texel(c, nx, ny);
}

// the CPU backend's composite: blend color s into pixel d at coverage cov in `mode`,
// and return the new pixel's channels, rounded.
fn composite(d: vec4<f32>, cov: f32, mode: u32, s: vec4<f32>) -> vec4<f32> {
  let da = d.w / 255.0;
  if (mode == 2u) {
    if (cov >= 1.0) { return round_half_up(s); }
    let ks = s.w / 255.0 * cov;
    let kd = da * (1.0 - cov);
    let oa = ks + kd;
    if (oa <= 0.0) { return vec4<f32>(0.0); }
    return round_half_up(vec4<f32>((s.xyz * ks + d.xyz * kd) / oa, oa * 255.0));
  }
  let sa = s.w * cov / 255.0;
  if (sa <= 0.0) { return d; }
  if (mode == 1u) {
    let oa = min(1.0, sa + da);
    return round_half_up(vec4<f32>(min(vec3<f32>(255.0), s.xyz * sa + d.xyz * da) / oa, oa * 255.0));
  }
  if (sa >= 1.0) { return round_half_up(vec4<f32>(s.xyz, 255.0)); }
  let k = da * (1.0 - sa);
  let oa = sa + k;
  return round_half_up(vec4<f32>((s.xyz * sa + d.xyz * k) / oa, oa * 255.0));
}

fn mask_at(x: u32, y: u32) -> f32 {
  let i = y * run.cstride + x;
  return f32((clipm[i / 4u] >> ((i % 4u) * 8u)) & 255u);
}

@compute @workgroup_size(16, 16)
fn composite_main(
  @builtin(workgroup_id) wg: vec3<u32>,
  @builtin(local_invocation_id) l: vec3<u32>,
) {
  let x = run.ox + wg.x * TILE + l.x;
  let y = run.oy + wg.y * TILE + l.y;
  if (x >= run.tw || y >= run.th) { return; }
  let r = ranges[run.tiles + wg.y * run.tiles_x + wg.x];
  if (r.y == 0u) { return; }
  let i = (run.ty + y) * run.stride + run.tx + x;
  var d = unpack(dst[i]);
  for (var k = r.x; k < r.x + r.y; k++) {
    let c = cmds[tile_cmds[k]];
    if (!inside(c, x, y)) { continue; }
    // the CPU backend's fill: coverage times opacity, then the clip, each step
    // skipped below what a byte could show.
    var a = coverage(c, x, y) * c.opacity;
    if (a <= MIN_COVERAGE) { continue; }
    if (c.clip == 1u) {
      a = a * mask_at(x, y) / 255.0;
      if (a <= MIN_COVERAGE) { continue; }
    }
    d = composite(d, a, c.mode, paint_at(c, x, y));
  }
  dst[i] = pack(d);
}

// A mask's run: each thread owns one word, i.e. four pixels of one row, so no
// two threads write the same word. the CPU backend's fill_mask: each command raises
// the coverage to the union with its own.
@compute @workgroup_size(4, 16)
fn mask_main(
  @builtin(workgroup_id) wg: vec3<u32>,
  @builtin(local_invocation_id) l: vec3<u32>,
) {
  let x0 = run.ox + wg.x * TILE + l.x * 4u;
  let y = run.oy + wg.y * TILE + l.y;
  if (x0 >= run.tw || y >= run.th) { return; }
  let r = ranges[run.tiles + wg.y * run.tiles_x + wg.x];
  if (r.y == 0u) { return; }
  let w = (y * run.stride + x0) / 4u;
  var word = dst[w];
  for (var j = 0u; j < 4u; j++) {
    let x = x0 + j;
    if (x >= run.tw) { break; }
    let shift = j * 8u;
    var v = f32((word >> shift) & 255u);
    for (var k = r.x; k < r.x + r.y; k++) {
      let c = cmds[tile_cmds[k]];
      if (!inside(c, x, y)) { continue; }
      let cov = coverage(c, x, y);
      if (cov > 0.0) {
        v = floor((cov + v / 255.0 * (1.0 - cov)) * 255.0 + 0.5);
      }
    }
    word = (word & ~(255u << shift)) | (u32(v) << shift);
  }
  dst[w] = word;
}
]=]

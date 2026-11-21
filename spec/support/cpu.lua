--- Draw on the CPU, whose output the exact specs check to the byte. Each spec
--- that checks exact pixels requires this, rather than relying on
--- `CANVAS_BACKEND`, so that it holds wherever the spec runs, e.g. alone in
--- an isolated worker, where nothing else has chosen the backend.
assert(require('canvas').backend._use 'cpu')

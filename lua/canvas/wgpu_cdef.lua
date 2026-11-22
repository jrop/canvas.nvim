--- The slice of wgpu-native's C API that a compute backend uses, declared for
--- LuaJIT's FFI, and the enum and flag values it needs as Lua numbers.
---
--- The declarations are copied from the headers of the release `canvas.wgpu`
--- pins (`webgpu.h` and wgpu-native's own `wgpu.h`), with comments and
--- attribute macros removed and nothing else changed. They have to match that
--- library exactly: the FFI cannot check a struct against the library, so a
--- field out of place passes garbage silently. Bumping `canvas.wgpu.VERSION`
--- means copying them again from the new headers.
---
--- Types used only through a pointer this slice always passes as NULL, e.g.
--- `WGPULimits`, are declared opaque, and enums are declared as `uint32_t`, the
--- size the headers force on them.

local ffi = require 'ffi'

ffi.cdef [[
typedef uint64_t WGPUFlags;
typedef uint32_t WGPUBool;
typedef WGPUFlags WGPUBufferUsage;
typedef WGPUFlags WGPUMapMode;
typedef uint64_t WGPUSubmissionIndex;

typedef uint32_t WGPUBackendType;
typedef uint32_t WGPUCallbackMode;
typedef uint32_t WGPUDeviceLostReason;
typedef uint32_t WGPUErrorFilter;
typedef uint32_t WGPUErrorType;
typedef uint32_t WGPUFeatureLevel;
typedef uint32_t WGPUFeatureName;
typedef uint32_t WGPUInstanceFeatureName;
typedef uint32_t WGPUMapAsyncStatus;
typedef uint32_t WGPUPopErrorScopeStatus;
typedef uint32_t WGPUPowerPreference;
typedef uint32_t WGPUQueueWorkDoneStatus;
typedef uint32_t WGPURequestAdapterStatus;
typedef uint32_t WGPURequestDeviceStatus;
typedef uint32_t WGPUSType;

typedef struct WGPUAdapterImpl* WGPUAdapter;
typedef struct WGPUBindGroupImpl* WGPUBindGroup;
typedef struct WGPUBindGroupLayoutImpl* WGPUBindGroupLayout;
typedef struct WGPUBufferImpl* WGPUBuffer;
typedef struct WGPUCommandBufferImpl* WGPUCommandBuffer;
typedef struct WGPUCommandEncoderImpl* WGPUCommandEncoder;
typedef struct WGPUComputePassEncoderImpl* WGPUComputePassEncoder;
typedef struct WGPUComputePipelineImpl* WGPUComputePipeline;
typedef struct WGPUDeviceImpl* WGPUDevice;
typedef struct WGPUInstanceImpl* WGPUInstance;
typedef struct WGPUPipelineLayoutImpl* WGPUPipelineLayout;
typedef struct WGPUQueueImpl* WGPUQueue;
typedef struct WGPUSamplerImpl* WGPUSampler;
typedef struct WGPUShaderModuleImpl* WGPUShaderModule;
typedef struct WGPUSurfaceImpl* WGPUSurface;
typedef struct WGPUTextureViewImpl* WGPUTextureView;

typedef struct WGPUInstanceLimits WGPUInstanceLimits;
typedef struct WGPULimits WGPULimits;
typedef struct WGPUPassTimestampWrites WGPUPassTimestampWrites;

typedef struct WGPUStringView {
  char const * data;
  size_t length;
} WGPUStringView;

typedef struct WGPUChainedStruct {
  struct WGPUChainedStruct * next;
  WGPUSType sType;
} WGPUChainedStruct;

typedef struct WGPUFuture {
  uint64_t id;
} WGPUFuture;

typedef struct WGPUInstanceDescriptor {
  WGPUChainedStruct * nextInChain;
  size_t requiredFeatureCount;
  WGPUInstanceFeatureName const * requiredFeatures;
  WGPUInstanceLimits const * requiredLimits;
} WGPUInstanceDescriptor;

typedef struct WGPURequestAdapterOptions {
  WGPUChainedStruct * nextInChain;
  WGPUFeatureLevel featureLevel;
  WGPUPowerPreference powerPreference;
  WGPUBool forceFallbackAdapter;
  WGPUBackendType backendType;
  WGPUSurface compatibleSurface;
} WGPURequestAdapterOptions;

typedef void (*WGPURequestAdapterCallback)(WGPURequestAdapterStatus status, WGPUAdapter adapter, WGPUStringView message, void* userdata1, void* userdata2);
typedef struct WGPURequestAdapterCallbackInfo {
  WGPUChainedStruct * nextInChain;
  WGPUCallbackMode mode;
  WGPURequestAdapterCallback callback;
  void* userdata1;
  void* userdata2;
} WGPURequestAdapterCallbackInfo;

typedef struct WGPUQueueDescriptor {
  WGPUChainedStruct * nextInChain;
  WGPUStringView label;
} WGPUQueueDescriptor;

typedef void (*WGPUDeviceLostCallback)(WGPUDevice const * device, WGPUDeviceLostReason reason, WGPUStringView message, void* userdata1, void* userdata2);
typedef struct WGPUDeviceLostCallbackInfo {
  WGPUChainedStruct * nextInChain;
  WGPUCallbackMode mode;
  WGPUDeviceLostCallback callback;
  void* userdata1;
  void* userdata2;
} WGPUDeviceLostCallbackInfo;

typedef void (*WGPUUncapturedErrorCallback)(WGPUDevice const * device, WGPUErrorType type, WGPUStringView message, void* userdata1, void* userdata2);
typedef struct WGPUUncapturedErrorCallbackInfo {
  WGPUChainedStruct * nextInChain;
  WGPUUncapturedErrorCallback callback;
  void* userdata1;
  void* userdata2;
} WGPUUncapturedErrorCallbackInfo;

typedef struct WGPUDeviceDescriptor {
  WGPUChainedStruct * nextInChain;
  WGPUStringView label;
  size_t requiredFeatureCount;
  WGPUFeatureName const * requiredFeatures;
  WGPULimits const * requiredLimits;
  WGPUQueueDescriptor defaultQueue;
  WGPUDeviceLostCallbackInfo deviceLostCallbackInfo;
  WGPUUncapturedErrorCallbackInfo uncapturedErrorCallbackInfo;
} WGPUDeviceDescriptor;

typedef void (*WGPURequestDeviceCallback)(WGPURequestDeviceStatus status, WGPUDevice device, WGPUStringView message, void* userdata1, void* userdata2);
typedef struct WGPURequestDeviceCallbackInfo {
  WGPUChainedStruct * nextInChain;
  WGPUCallbackMode mode;
  WGPURequestDeviceCallback callback;
  void* userdata1;
  void* userdata2;
} WGPURequestDeviceCallbackInfo;

typedef struct WGPUBufferDescriptor {
  WGPUChainedStruct * nextInChain;
  WGPUStringView label;
  WGPUBufferUsage usage;
  uint64_t size;
  WGPUBool mappedAtCreation;
} WGPUBufferDescriptor;

typedef void (*WGPUBufferMapCallback)(WGPUMapAsyncStatus status, WGPUStringView message, void* userdata1, void* userdata2);
typedef struct WGPUBufferMapCallbackInfo {
  WGPUChainedStruct * nextInChain;
  WGPUCallbackMode mode;
  WGPUBufferMapCallback callback;
  void* userdata1;
  void* userdata2;
} WGPUBufferMapCallbackInfo;

typedef void (*WGPUQueueWorkDoneCallback)(WGPUQueueWorkDoneStatus status, WGPUStringView message, void* userdata1, void* userdata2);
typedef struct WGPUQueueWorkDoneCallbackInfo {
  WGPUChainedStruct * nextInChain;
  WGPUCallbackMode mode;
  WGPUQueueWorkDoneCallback callback;
  void* userdata1;
  void* userdata2;
} WGPUQueueWorkDoneCallbackInfo;

typedef void (*WGPUPopErrorScopeCallback)(WGPUPopErrorScopeStatus status, WGPUErrorType type, WGPUStringView message, void* userdata1, void* userdata2);
typedef struct WGPUPopErrorScopeCallbackInfo {
  WGPUChainedStruct * nextInChain;
  WGPUCallbackMode mode;
  WGPUPopErrorScopeCallback callback;
  void* userdata1;
  void* userdata2;
} WGPUPopErrorScopeCallbackInfo;

typedef struct WGPUShaderModuleDescriptor {
  WGPUChainedStruct * nextInChain;
  WGPUStringView label;
} WGPUShaderModuleDescriptor;

typedef struct WGPUShaderSourceWGSL {
  WGPUChainedStruct chain;
  WGPUStringView code;
} WGPUShaderSourceWGSL;

typedef struct WGPUConstantEntry {
  WGPUChainedStruct * nextInChain;
  WGPUStringView key;
  double value;
} WGPUConstantEntry;

typedef struct WGPUComputeState {
  WGPUChainedStruct * nextInChain;
  WGPUShaderModule module;
  WGPUStringView entryPoint;
  size_t constantCount;
  WGPUConstantEntry const * constants;
} WGPUComputeState;

typedef struct WGPUComputePipelineDescriptor {
  WGPUChainedStruct * nextInChain;
  WGPUStringView label;
  WGPUPipelineLayout layout;
  WGPUComputeState compute;
} WGPUComputePipelineDescriptor;

typedef struct WGPUBindGroupEntry {
  WGPUChainedStruct * nextInChain;
  uint32_t binding;
  WGPUBuffer buffer;
  uint64_t offset;
  uint64_t size;
  WGPUSampler sampler;
  WGPUTextureView textureView;
} WGPUBindGroupEntry;

typedef struct WGPUBindGroupDescriptor {
  WGPUChainedStruct * nextInChain;
  WGPUStringView label;
  WGPUBindGroupLayout layout;
  size_t entryCount;
  WGPUBindGroupEntry const * entries;
} WGPUBindGroupDescriptor;

typedef struct WGPUCommandEncoderDescriptor {
  WGPUChainedStruct * nextInChain;
  WGPUStringView label;
} WGPUCommandEncoderDescriptor;

typedef struct WGPUComputePassDescriptor {
  WGPUChainedStruct * nextInChain;
  WGPUStringView label;
  WGPUPassTimestampWrites const * timestampWrites;
} WGPUComputePassDescriptor;

typedef struct WGPUCommandBufferDescriptor {
  WGPUChainedStruct * nextInChain;
  WGPUStringView label;
} WGPUCommandBufferDescriptor;

WGPUInstance wgpuCreateInstance(WGPUInstanceDescriptor const * descriptor);
WGPUFuture wgpuInstanceRequestAdapter(WGPUInstance instance, WGPURequestAdapterOptions const * options, WGPURequestAdapterCallbackInfo callbackInfo);
void wgpuInstanceProcessEvents(WGPUInstance instance);
WGPUFuture wgpuAdapterRequestDevice(WGPUAdapter adapter, WGPUDeviceDescriptor const * descriptor, WGPURequestDeviceCallbackInfo callbackInfo);
WGPUQueue wgpuDeviceGetQueue(WGPUDevice device);
void wgpuDevicePushErrorScope(WGPUDevice device, WGPUErrorFilter filter);
WGPUFuture wgpuDevicePopErrorScope(WGPUDevice device, WGPUPopErrorScopeCallbackInfo callbackInfo);
WGPUBuffer wgpuDeviceCreateBuffer(WGPUDevice device, WGPUBufferDescriptor const * descriptor);
void wgpuQueueWriteBuffer(WGPUQueue queue, WGPUBuffer buffer, uint64_t bufferOffset, void const * data, size_t size);
WGPUFuture wgpuQueueOnSubmittedWorkDone(WGPUQueue queue, WGPUQueueWorkDoneCallbackInfo callbackInfo);
WGPUFuture wgpuBufferMapAsync(WGPUBuffer buffer, WGPUMapMode mode, size_t offset, size_t size, WGPUBufferMapCallbackInfo callbackInfo);
void const * wgpuBufferGetConstMappedRange(WGPUBuffer buffer, size_t offset, size_t size);
void wgpuBufferUnmap(WGPUBuffer buffer);
WGPUShaderModule wgpuDeviceCreateShaderModule(WGPUDevice device, WGPUShaderModuleDescriptor const * descriptor);
WGPUComputePipeline wgpuDeviceCreateComputePipeline(WGPUDevice device, WGPUComputePipelineDescriptor const * descriptor);
WGPUBindGroupLayout wgpuComputePipelineGetBindGroupLayout(WGPUComputePipeline computePipeline, uint32_t groupIndex);
WGPUBindGroup wgpuDeviceCreateBindGroup(WGPUDevice device, WGPUBindGroupDescriptor const * descriptor);
WGPUCommandEncoder wgpuDeviceCreateCommandEncoder(WGPUDevice device, WGPUCommandEncoderDescriptor const * descriptor);
WGPUComputePassEncoder wgpuCommandEncoderBeginComputePass(WGPUCommandEncoder commandEncoder, WGPUComputePassDescriptor const * descriptor);
void wgpuComputePassEncoderSetPipeline(WGPUComputePassEncoder computePassEncoder, WGPUComputePipeline pipeline);
void wgpuComputePassEncoderSetBindGroup(WGPUComputePassEncoder computePassEncoder, uint32_t groupIndex, WGPUBindGroup group, size_t dynamicOffsetCount, uint32_t const * dynamicOffsets);
void wgpuComputePassEncoderDispatchWorkgroups(WGPUComputePassEncoder computePassEncoder, uint32_t workgroupCountX, uint32_t workgroupCountY, uint32_t workgroupCountZ);
void wgpuComputePassEncoderEnd(WGPUComputePassEncoder computePassEncoder);
void wgpuCommandEncoderClearBuffer(WGPUCommandEncoder commandEncoder, WGPUBuffer buffer, uint64_t offset, uint64_t size);
void wgpuCommandEncoderCopyBufferToBuffer(WGPUCommandEncoder commandEncoder, WGPUBuffer source, uint64_t sourceOffset, WGPUBuffer destination, uint64_t destinationOffset, uint64_t size);
WGPUCommandBuffer wgpuCommandEncoderFinish(WGPUCommandEncoder commandEncoder, WGPUCommandBufferDescriptor const * descriptor);
void wgpuQueueSubmit(WGPUQueue queue, size_t commandCount, WGPUCommandBuffer const * commands);
WGPUSubmissionIndex wgpuQueueSubmitForIndex(WGPUQueue queue, size_t commandCount, WGPUCommandBuffer const *commands);
WGPUBool wgpuDevicePoll(WGPUDevice device, WGPUBool wait, WGPUSubmissionIndex const *submissionIndex);
uint32_t wgpuGetVersion(void);

void wgpuInstanceRelease(WGPUInstance instance);
void wgpuAdapterRelease(WGPUAdapter adapter);
void wgpuDeviceRelease(WGPUDevice device);
void wgpuQueueRelease(WGPUQueue queue);
void wgpuBufferRelease(WGPUBuffer buffer);
void wgpuShaderModuleRelease(WGPUShaderModule shaderModule);
void wgpuComputePipelineRelease(WGPUComputePipeline computePipeline);
void wgpuBindGroupLayoutRelease(WGPUBindGroupLayout bindGroupLayout);
void wgpuBindGroupRelease(WGPUBindGroup bindGroup);
void wgpuCommandEncoderRelease(WGPUCommandEncoder commandEncoder);
void wgpuComputePassEncoderRelease(WGPUComputePassEncoder computePassEncoder);
void wgpuCommandBufferRelease(WGPUCommandBuffer commandBuffer);
]]

-- LuaJIT cannot create a callback that takes a struct by value, and every
-- callback above takes its message as a `WGPUStringView`, a pointer and a
-- length. So each callback is declared again here, with the view spelled the
-- way the platform's calling convention passes it, and a Lua function is cast
-- to this type, then to the real one when it is stored in a callback info.
--
-- On arm64, and on x86-64 outside Windows, a 16-byte struct of two integers
-- travels in two registers, exactly as a pointer argument followed by a size
-- argument would. Windows on x86-64 passes it as a pointer to a copy.
local BY_POINTER = jit.os == 'Windows' and jit.arch == 'x64'
local MESSAGE = BY_POINTER and 'WGPUStringView const * message'
  or 'char const * message_data, size_t message_length'
local CALLBACKS = [[
typedef void (*canvas_wgpu_RequestAdapterCallback)(WGPURequestAdapterStatus status, WGPUAdapter adapter, MESSAGE, void* userdata1, void* userdata2);
typedef void (*canvas_wgpu_RequestDeviceCallback)(WGPURequestDeviceStatus status, WGPUDevice device, MESSAGE, void* userdata1, void* userdata2);
typedef void (*canvas_wgpu_UncapturedErrorCallback)(WGPUDevice const * device, WGPUErrorType type, MESSAGE, void* userdata1, void* userdata2);
typedef void (*canvas_wgpu_BufferMapCallback)(WGPUMapAsyncStatus status, MESSAGE, void* userdata1, void* userdata2);
typedef void (*canvas_wgpu_QueueWorkDoneCallback)(WGPUQueueWorkDoneStatus status, MESSAGE, void* userdata1, void* userdata2);
typedef void (*canvas_wgpu_PopErrorScopeCallback)(WGPUPopErrorScopeStatus status, WGPUErrorType type, MESSAGE, void* userdata1, void* userdata2);
]]
-- The outer parentheses keep gsub's second result, a count, out of cdef.
ffi.cdef((CALLBACKS:gsub('MESSAGE', MESSAGE)))

local STRLEN = ffi.cast('size_t', -1)

--- The enum and flag values this slice uses, by their header names without the
--- `WGPU` prefix, and `message`.
local M = {
  BufferUsage_MapRead = 0x1,
  BufferUsage_CopySrc = 0x4,
  BufferUsage_CopyDst = 0x8,
  BufferUsage_Storage = 0x80,
  BufferUsage_Uniform = 0x40,
  CallbackMode_AllowProcessEvents = 0x2,
  ErrorFilter_Validation = 0x1,
  ErrorFilter_OutOfMemory = 0x2,
  ErrorType_NoError = 0x1,
  MapAsyncStatus_Success = 0x1,
  MapMode_Read = 0x1,
  PopErrorScopeStatus_Success = 0x1,
  QueueWorkDoneStatus_Success = 0x1,
  RequestAdapterStatus_Success = 0x1,
  RequestDeviceStatus_Success = 0x1,
  SType_ShaderSourceWGSL = 0x2,
}

--- A callback's message as a Lua string, from the one or two arguments the
--- platform passes it as (see above). A length of `WGPU_STRLEN` means the
--- data is NUL-terminated.
--- @param a any The data, or on Windows x64 a pointer to the view.
--- @param b? any The length, absent on Windows x64.
--- @return string
function M.message(a, b)
  local data, length = a, b
  if BY_POINTER then
    data, length = a.data, a.length
  end
  if data == nil then return '' end
  if length == STRLEN then return ffi.string(data) end
  return ffi.string(data, length)
end

return M

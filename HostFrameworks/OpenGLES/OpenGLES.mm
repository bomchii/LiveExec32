#define GLES_SILENCE_DEPRECATION 1

#import <CoreGraphics/CoreGraphics.h>
#import <OpenGLES/EAGL.h>
#import <OpenGLES/ES1/gl.h>
#import <OpenGLES/ES1/glext.h>
#import <OpenGLES/ES2/gl.h>
#import <OpenGLES/ES2/glext.h>
#import <OpenGLES/ES3/gl.h>
#import <OpenGLES/ES3/glext.h>
#import <QuartzCore/CAEAGLLayer.h>
#import <QuartzCore/CATransaction.h>
#import <objc/runtime.h>
#include <climits>
#include <dirent.h>
#include <dlfcn.h>
#include <pthread.h>
#include <strings.h>
#include <unistd.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <limits>
#include <mutex>
#include <new>
#include <string>
#include <thread>
#include <unordered_map>
#include <unordered_set>
#include <vector>

#include "bridge.h"
#include "dynarmic.h"
#include "host_selector_hooks.h"
#include "lc32_profile.h"
#include "../../GuestFrameworks/OpenGLES/LC32OpenGLESBridge.h"

extern "C" uint32_t LC32GetGuestExecutableSDKVersion(void);

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

@interface EAGLContext (LC32EAGLCompatibility)
- (instancetype)lc32_initWithAPI:(EAGLRenderingAPI)api;
- (instancetype)lc32_initWithAPI:(EAGLRenderingAPI)api
                      sharegroup:(EAGLSharegroup *)sharegroup;
- (BOOL)lc32_renderbufferStorage:(NSUInteger)target
                    fromDrawable:(id<EAGLDrawable>)drawable;
- (BOOL)lc32_presentRenderbuffer:(NSUInteger)target;
- (BOOL)renderbufferStorageEveryplay:(NSUInteger)target
                        fromDrawable:(id<EAGLDrawable>)drawable;
- (BOOL)presentRenderbufferEveryplay:(NSUInteger)target;
@end

@interface LC32EAGLContextStateLifetime : NSObject {
@public
    uintptr_t _contextKey;
}
@end

@interface LC32EAGLSharegroupStateLifetime : NSObject {
@public
    uintptr_t _sharegroupKey;
}
@end

namespace {

constexpr size_t kMaximumTransfer = 256u * 1024u * 1024u;
constexpr size_t kMaximumString = 16u * 1024u * 1024u;

constexpr GLenum kGlHalfFloat = 0x140Bu;
constexpr GLenum kGlHalfFloatOes = 0x8D61u;
constexpr GLenum kGlRgb8Oes = 0x8051u;
constexpr GLenum kGlRgba8Oes = 0x8058u;
constexpr GLenum kGlDepthStencil = 0x84F9u;
constexpr GLenum kGlDepthComponent32F = 0x8CACu;
constexpr GLenum kGlRgba16F = 0x881Au;
constexpr GLenum kGlRgb16F = 0x881Bu;
constexpr GLenum kGlR16F = 0x822Du;
constexpr GLenum kGlRg16F = 0x822Fu;
constexpr GLenum kGlRgba32F = 0x8814u;
constexpr GLenum kGlRgb32F = 0x8815u;
constexpr GLenum kGlR32F = 0x822Eu;
constexpr GLenum kGlRg32F = 0x8230u;
constexpr GLenum kGlBgraExt = 0x80E1u;
constexpr GLenum kGlSrgbExt = 0x8C40u;
constexpr GLenum kGlSrgb8 = 0x8C41u;
constexpr GLenum kGlSrgbAlphaExt = 0x8C42u;
constexpr GLenum kGlSrgb8Alpha8 = 0x8C43u;
constexpr GLenum kGlRed = 0x1903u;
constexpr GLenum kGlRg = 0x8227u;
constexpr GLenum kGlTextureCompareModeExt = 0x884Cu;
constexpr GLenum kGlTextureCompareFuncExt = 0x884Du;
constexpr GLenum kGlGenerateMipmap = 0x8191u;

thread_local GLenum bridgeError = GL_NO_ERROR;

void SetBridgeError(GLenum error) {
    if(bridgeError == GL_NO_ERROR) bridgeError = error;
}

bool GuestRangeValid(uint32_t guestAddress, size_t byteCount) {
    return static_cast<uint64_t>(byteCount) <=
        (UINT64_C(1) << 32) - static_cast<uint64_t>(guestAddress);
}

bool ReadCall(uint32_t guestAddress, LC32OpenGLESCall &call) {
    constexpr uint32_t slotsOffset =
        static_cast<uint32_t>(offsetof(LC32OpenGLESCall, slots));
    static_assert(slotsOffset == 8, "unexpected LC32OpenGLESCall header size");
    if(!guestAddress) {
        SetBridgeError(GL_INVALID_OPERATION);
        return false;
    }

    // Fast path: epoch-protected contiguous span lookup avoids mutex/copy overhead.
    const uint8_t *hdrSpan = nullptr;
    if(Dynarmic_direct_read_page_span(guestAddress, slotsOffset, &hdrSpan) &&
       hdrSpan != nullptr) {
        uint32_t version = 0;
        uint32_t slotCount = 0;
        memcpy(&version, hdrSpan, sizeof(version));
        memcpy(&slotCount, hdrSpan + sizeof(version), sizeof(slotCount));
        if(version != LC32OpenGLESABIVersion ||
           slotCount > LC32OpenGLESMaxSlots) {
            SetBridgeError(GL_INVALID_OPERATION);
            return false;
        }
        const size_t byteCount = slotCount * sizeof(call.slots[0]);
        if(byteCount == 0) {
            call.version = version;
            call.slotCount = 0;
            return true;
        }
        const uint8_t *fullSpan = nullptr;
        if(Dynarmic_direct_read_page_span(guestAddress, slotsOffset + byteCount,
                                          &fullSpan) && fullSpan != nullptr) {
            call.version = version;
            call.slotCount = slotCount;
            memcpy(call.slots, fullSpan + slotsOffset, byteCount);
            return true;
        }
    }

    struct {
        uint32_t version;
        uint32_t slotCount;
    } header = {};
    if(!GuestRangeValid(guestAddress, sizeof(header)) ||
       !Dynarmic_read_guest_memory_checked(guestAddress, sizeof(header),
                                           &header) ||
       header.version != LC32OpenGLESABIVersion ||
       header.slotCount > LC32OpenGLESMaxSlots) {
        SetBridgeError(GL_INVALID_OPERATION);
        return false;
    }

    call.version = header.version;
    call.slotCount = header.slotCount;
    const size_t byteCount = header.slotCount * sizeof(call.slots[0]);
    if(byteCount &&
       (!GuestRangeValid(guestAddress, slotsOffset + byteCount) ||
        !Dynarmic_read_guest_memory_checked(guestAddress + slotsOffset,
                                            byteCount, call.slots))) {
        SetBridgeError(GL_INVALID_OPERATION);
        return false;
    }
    return true;
}

bool GLZeroCopyClientArraysEnabled() {
    static const bool enabled = []() {
        const char *env = getenv("LC32_GL_ZERO_COPY");
        return !(env && strcmp(env, "0") == 0);
    }();
    return enabled;
}

const char *ContiguousGuestReadSpan(uint32_t guestAddress, size_t byteCount) {
    const uint8_t *hostPtr = nullptr;
    if(Dynarmic_direct_read_page_span(guestAddress, byteCount, &hostPtr)) {
        return reinterpret_cast<const char *>(hostPtr);
    }
    return nullptr;
}

bool RequireSlots(const LC32OpenGLESCall &call, uint32_t count) {
    if(call.slotCount == count) return true;
    SetBridgeError(GL_INVALID_OPERATION);
    return false;
}

uint32_t SlotU32(const LC32OpenGLESCall &call, size_t index) {
    return static_cast<uint32_t>(call.slots[index]);
}

uint64_t SlotU64(const LC32OpenGLESCall &call, size_t index) {
    return call.slots[index];
}

int32_t SlotI32(const LC32OpenGLESCall &call, size_t index) {
    return static_cast<int32_t>(call.slots[index]);
}

GLfloat SlotFloat(const LC32OpenGLESCall &call, size_t index) {
    uint32_t bits = SlotU32(call, index);
    GLfloat value;
    static_assert(sizeof(value) == sizeof(bits));
    memcpy(&value, &bits, sizeof(value));
    return value;
}

bool CheckedByteCount(size_t count, size_t elementSize, size_t &bytes) {
    if(elementSize && count > kMaximumTransfer / elementSize) return false;
    bytes = count * elementSize;
    return bytes <= kMaximumTransfer;
}

template<typename T>
bool ReadGuestArray(uint32_t guestAddress, size_t count,
                    std::vector<T> &values) {
    size_t byteCount;
    if(!CheckedByteCount(count, sizeof(T), byteCount) ||
       !GuestRangeValid(guestAddress, byteCount) ||
       (byteCount && !guestAddress)) {
        SetBridgeError(GL_INVALID_VALUE);
        return false;
    }
    values.resize(count);
    if(byteCount && Dynarmic_mem_1read(guestAddress, byteCount,
            reinterpret_cast<char *>(values.data())) != 0) {
        SetBridgeError(GL_INVALID_OPERATION);
        return false;
    }
    return true;
}

template<typename T>
bool WriteGuestArray(uint32_t guestAddress, const T *values, size_t count) {
    size_t byteCount;
    if(!CheckedByteCount(count, sizeof(T), byteCount) ||
       !GuestRangeValid(guestAddress, byteCount) ||
       (byteCount && !guestAddress)) {
        SetBridgeError(GL_INVALID_VALUE);
        return false;
    }
    if(byteCount && Dynarmic_mem_1write(guestAddress, byteCount,
            reinterpret_cast<char *>(const_cast<T *>(values))) != 0) {
        SetBridgeError(GL_INVALID_OPERATION);
        return false;
    }
    return true;
}

bool ReadGuestBytes(uint32_t guestAddress, size_t byteCount,
                    std::vector<uint8_t> &bytes) {
    if(byteCount > kMaximumTransfer ||
       !GuestRangeValid(guestAddress, byteCount) ||
       (byteCount && !guestAddress)) {
        SetBridgeError(GL_INVALID_VALUE);
        return false;
    }
    bytes.resize(byteCount);
    if(byteCount && Dynarmic_mem_1read(guestAddress, byteCount,
            reinterpret_cast<char *>(bytes.data())) != 0) {
        SetBridgeError(GL_INVALID_OPERATION);
        return false;
    }
    return true;
}

bool WriteGuestBytes(uint32_t guestAddress, const void *bytes,
                     size_t byteCount) {
    if(byteCount > kMaximumTransfer ||
       !GuestRangeValid(guestAddress, byteCount) ||
       (byteCount && !guestAddress)) {
        SetBridgeError(GL_INVALID_VALUE);
        return false;
    }
    if(byteCount && Dynarmic_mem_1write(guestAddress, byteCount,
            reinterpret_cast<char *>(const_cast<void *>(bytes))) != 0) {
        SetBridgeError(GL_INVALID_OPERATION);
        return false;
    }
    return true;
}

bool ReadGuestCString(uint32_t guestAddress, std::string &string) {
    if(!guestAddress) {
        SetBridgeError(GL_INVALID_VALUE);
        return false;
    }

    string.clear();
    char chunk[256];
    while(string.size() < kMaximumString) {
        if(string.size() > UINT32_MAX - guestAddress) {
            SetBridgeError(GL_INVALID_OPERATION);
            return false;
        }
        const uint32_t currentAddress =
            guestAddress + static_cast<uint32_t>(string.size());
        size_t amount = std::min(sizeof(chunk),
            kMaximumString - string.size());
        size_t pageRemaining = DYN_PAGE_SIZE -
            (currentAddress & DYN_PAGE_MASK);
        amount = std::min(amount, pageRemaining);
        if(Dynarmic_mem_1read(currentAddress, amount, chunk) != 0) {
            SetBridgeError(GL_INVALID_OPERATION);
            return false;
        }
        const char *terminator = static_cast<const char *>(
            memchr(chunk, '\0', amount));
        size_t used = terminator ? static_cast<size_t>(terminator - chunk)
                                 : amount;
        string.append(chunk, used);
        if(terminator) return true;
    }
    SetBridgeError(GL_INVALID_VALUE);
    return false;
}

size_t StateElementCount(GLenum pname) {
    switch(pname) {
        case GL_MODELVIEW_MATRIX:
        case GL_PROJECTION_MATRIX:
        case GL_TEXTURE_MATRIX:
#ifdef GL_MODELVIEW_MATRIX_FLOAT_AS_INT_BITS_OES
        case GL_MODELVIEW_MATRIX_FLOAT_AS_INT_BITS_OES:
        case GL_PROJECTION_MATRIX_FLOAT_AS_INT_BITS_OES:
        case GL_TEXTURE_MATRIX_FLOAT_AS_INT_BITS_OES:
#endif
            return 16;
        case GL_CURRENT_NORMAL:
        case GL_POINT_DISTANCE_ATTENUATION:
            return 3;
        case GL_CURRENT_COLOR:
        case GL_CURRENT_TEXTURE_COORDS:
        case GL_FOG_COLOR:
        case GL_LIGHT_MODEL_AMBIENT:
            return 4;
        case GL_SMOOTH_LINE_WIDTH_RANGE:
        case GL_SMOOTH_POINT_SIZE_RANGE:
            return 2;
        case GL_ALIASED_LINE_WIDTH_RANGE:
        case GL_ALIASED_POINT_SIZE_RANGE:
        case GL_DEPTH_RANGE:
        case GL_MAX_VIEWPORT_DIMS:
            return 2;
        case GL_BLEND_COLOR:
        case GL_COLOR_CLEAR_VALUE:
        case GL_COLOR_WRITEMASK:
        case GL_SCISSOR_BOX:
        case GL_VIEWPORT:
            return 4;
        case GL_COMPRESSED_TEXTURE_FORMATS: {
            GLint count = 0;
            glGetIntegerv(GL_NUM_COMPRESSED_TEXTURE_FORMATS, &count);
            return count >= 0 && count < 4096
                ? static_cast<size_t>(count)
                : std::numeric_limits<size_t>::max();
        }
        case GL_SHADER_BINARY_FORMATS:
            return 0;
#ifdef GL_PROGRAM_BINARY_FORMATS
        case GL_PROGRAM_BINARY_FORMATS:
            return 0;
#endif
        case GL_ACTIVE_TEXTURE:
        case GL_ALPHA_TEST:
        case GL_ALPHA_TEST_FUNC:
        case GL_ALPHA_TEST_REF:
        case GL_ALPHA_BITS:
        case GL_ARRAY_BUFFER_BINDING:
        case GL_BLEND:
        case GL_BLEND_DST:
        case GL_BLEND_DST_ALPHA:
        case GL_BLEND_DST_RGB:
        case GL_BLEND_EQUATION_ALPHA:
        case GL_BLEND_EQUATION_RGB:
        case GL_BLEND_SRC_ALPHA:
        case GL_BLEND_SRC_RGB:
        case GL_BLEND_SRC:
        case GL_BLUE_BITS:
        case GL_CLIENT_ACTIVE_TEXTURE:
        case GL_CLIP_PLANE0:
        case GL_CLIP_PLANE1:
        case GL_CLIP_PLANE2:
        case GL_CLIP_PLANE3:
        case GL_CLIP_PLANE4:
        case GL_CLIP_PLANE5:
        case GL_COLOR_ARRAY:
        case GL_COLOR_ARRAY_BUFFER_BINDING:
        case GL_COLOR_ARRAY_SIZE:
        case GL_COLOR_ARRAY_STRIDE:
        case GL_COLOR_ARRAY_TYPE:
        case GL_COLOR_LOGIC_OP:
        case GL_COLOR_MATERIAL:
        case GL_CULL_FACE:
        case GL_CULL_FACE_MODE:
        case GL_CURRENT_PROGRAM:
        case GL_DEPTH_BITS:
        case GL_DEPTH_CLEAR_VALUE:
        case GL_DEPTH_FUNC:
        case GL_DEPTH_TEST:
        case GL_DEPTH_WRITEMASK:
        case GL_DITHER:
        case GL_ELEMENT_ARRAY_BUFFER_BINDING:
        case GL_FRAMEBUFFER_BINDING:
        case GL_FRONT_FACE:
        case GL_FOG:
        case GL_FOG_DENSITY:
        case GL_FOG_END:
        case GL_FOG_HINT:
        case GL_FOG_MODE:
        case GL_FOG_START:
        case GL_GENERATE_MIPMAP_HINT:
        case GL_GREEN_BITS:
        case GL_IMPLEMENTATION_COLOR_READ_FORMAT:
        case GL_IMPLEMENTATION_COLOR_READ_TYPE:
        case GL_LINE_WIDTH:
        case GL_LINE_SMOOTH:
        case GL_LINE_SMOOTH_HINT:
        case GL_LIGHTING:
        case GL_LIGHT_MODEL_TWO_SIDE:
        case GL_LIGHT0:
        case GL_LIGHT1:
        case GL_LIGHT2:
        case GL_LIGHT3:
        case GL_LIGHT4:
        case GL_LIGHT5:
        case GL_LIGHT6:
        case GL_LIGHT7:
        case GL_LOGIC_OP_MODE:
        case GL_MATRIX_MODE:
        case GL_MAX_COMBINED_TEXTURE_IMAGE_UNITS:
        case GL_MAX_CLIP_PLANES:
        case GL_MAX_CUBE_MAP_TEXTURE_SIZE:
        case GL_MAX_FRAGMENT_UNIFORM_VECTORS:
        case GL_MAX_RENDERBUFFER_SIZE:
        case GL_MAX_LIGHTS:
        case GL_MAX_MODELVIEW_STACK_DEPTH:
        case GL_MAX_PROJECTION_STACK_DEPTH:
#ifdef GL_MAX_SAMPLES_APPLE
        case GL_MAX_SAMPLES_APPLE:
#endif
        case GL_MAX_TEXTURE_IMAGE_UNITS:
        case GL_MAX_TEXTURE_SIZE:
        case GL_MAX_TEXTURE_STACK_DEPTH:
        case GL_MAX_TEXTURE_UNITS:
        case GL_MAX_VARYING_VECTORS:
        case GL_MAX_VERTEX_ATTRIBS:
        case GL_MAX_VERTEX_TEXTURE_IMAGE_UNITS:
        case GL_MAX_VERTEX_UNIFORM_VECTORS:
        case GL_NUM_COMPRESSED_TEXTURE_FORMATS:
        case GL_NUM_SHADER_BINARY_FORMATS:
        case GL_MODELVIEW_STACK_DEPTH:
        case GL_PROJECTION_STACK_DEPTH:
        case GL_MULTISAMPLE:
        case GL_NORMAL_ARRAY:
        case GL_NORMAL_ARRAY_BUFFER_BINDING:
        case GL_NORMAL_ARRAY_STRIDE:
        case GL_NORMAL_ARRAY_TYPE:
        case GL_NORMALIZE:
        case GL_PACK_ALIGNMENT:
        case GL_PERSPECTIVE_CORRECTION_HINT:
        case GL_POINT_FADE_THRESHOLD_SIZE:
        case GL_POINT_SIZE:
        case GL_POINT_SIZE_MAX:
        case GL_POINT_SIZE_MIN:
        case GL_POINT_SMOOTH:
        case GL_POINT_SMOOTH_HINT:
        case GL_POLYGON_OFFSET_FACTOR:
        case GL_POLYGON_OFFSET_FILL:
        case GL_POLYGON_OFFSET_UNITS:
        case GL_RED_BITS:
        case GL_RENDERBUFFER_BINDING:
        case GL_RESCALE_NORMAL:
        case GL_SAMPLE_ALPHA_TO_COVERAGE:
        case GL_SAMPLE_ALPHA_TO_ONE:
        case GL_SAMPLE_BUFFERS:
        case GL_SAMPLE_COVERAGE:
        case GL_SAMPLE_COVERAGE_INVERT:
        case GL_SAMPLE_COVERAGE_VALUE:
        case GL_SAMPLES:
        case GL_SCISSOR_TEST:
        case GL_SHADE_MODEL:
        case GL_SHADER_COMPILER:
        case GL_STENCIL_BACK_FAIL:
        case GL_STENCIL_BACK_FUNC:
        case GL_STENCIL_BACK_PASS_DEPTH_FAIL:
        case GL_STENCIL_BACK_PASS_DEPTH_PASS:
        case GL_STENCIL_BACK_REF:
        case GL_STENCIL_BACK_VALUE_MASK:
        case GL_STENCIL_BACK_WRITEMASK:
        case GL_STENCIL_BITS:
        case GL_STENCIL_CLEAR_VALUE:
        case GL_STENCIL_FAIL:
        case GL_STENCIL_FUNC:
        case GL_STENCIL_PASS_DEPTH_FAIL:
        case GL_STENCIL_PASS_DEPTH_PASS:
        case GL_STENCIL_REF:
        case GL_STENCIL_TEST:
        case GL_STENCIL_VALUE_MASK:
        case GL_STENCIL_WRITEMASK:
        case GL_SUBPIXEL_BITS:
        case GL_TEXTURE_BINDING_2D:
        case GL_TEXTURE_BINDING_CUBE_MAP:
        case GL_TEXTURE_2D:
        case GL_TEXTURE_COORD_ARRAY:
        case GL_TEXTURE_COORD_ARRAY_BUFFER_BINDING:
        case GL_TEXTURE_COORD_ARRAY_SIZE:
        case GL_TEXTURE_COORD_ARRAY_STRIDE:
        case GL_TEXTURE_COORD_ARRAY_TYPE:
        case GL_TEXTURE_STACK_DEPTH:
        case GL_UNPACK_ALIGNMENT:
        case GL_VERTEX_ARRAY:
        case GL_VERTEX_ARRAY_BUFFER_BINDING:
        case GL_VERTEX_ARRAY_SIZE:
        case GL_VERTEX_ARRAY_STRIDE:
        case GL_VERTEX_ARRAY_TYPE:
#ifdef GL_POINT_SPRITE_OES
        case GL_POINT_SPRITE_OES:
#endif
#ifdef GL_MAX_TEXTURE_MAX_ANISOTROPY_EXT
        case GL_MAX_TEXTURE_MAX_ANISOTROPY_EXT:
#endif
#ifdef GL_VERTEX_ARRAY_BINDING_OES
        case GL_VERTEX_ARRAY_BINDING_OES:
#endif
#ifdef GL_DRAW_FRAMEBUFFER_BINDING_APPLE
        case GL_READ_FRAMEBUFFER_BINDING_APPLE:
#endif
#ifdef GL_POINT_SIZE_ARRAY_OES
        case GL_POINT_SIZE_ARRAY_OES:
        case GL_POINT_SIZE_ARRAY_BUFFER_BINDING_OES:
        case GL_POINT_SIZE_ARRAY_STRIDE_OES:
        case GL_POINT_SIZE_ARRAY_TYPE_OES:
#endif
#ifdef GL_MATRIX_PALETTE_OES
        case GL_MATRIX_PALETTE_OES:
        case GL_MAX_PALETTE_MATRICES_OES:
        case GL_MAX_VERTEX_UNITS_OES:
        case GL_CURRENT_PALETTE_MATRIX_OES:
        case GL_MATRIX_INDEX_ARRAY_OES:
        case GL_MATRIX_INDEX_ARRAY_SIZE_OES:
        case GL_MATRIX_INDEX_ARRAY_TYPE_OES:
        case GL_MATRIX_INDEX_ARRAY_STRIDE_OES:
        case GL_MATRIX_INDEX_ARRAY_BUFFER_BINDING_OES:
        case GL_WEIGHT_ARRAY_OES:
        case GL_WEIGHT_ARRAY_SIZE_OES:
        case GL_WEIGHT_ARRAY_TYPE_OES:
        case GL_WEIGHT_ARRAY_STRIDE_OES:
        case GL_WEIGHT_ARRAY_BUFFER_BINDING_OES:
#endif
#ifdef GL_CLIP_DISTANCE6_APPLE
        case GL_CLIP_DISTANCE6_APPLE:
        case GL_CLIP_DISTANCE7_APPLE:
#endif
#ifdef GL_PROGRAM_PIPELINE_BINDING_EXT
        case GL_PROGRAM_PIPELINE_BINDING_EXT:
#endif
#ifdef GL_FRAGMENT_SHADER_DISCARDS_SAMPLES_EXT
        case GL_FRAGMENT_SHADER_DISCARDS_SAMPLES_EXT:
#endif
#ifdef GL_PRIMITIVE_RESTART_FIXED_INDEX
        case GL_PRIMITIVE_RESTART_FIXED_INDEX:
        case GL_TRANSFORM_FEEDBACK_BINDING:
        case GL_RASTERIZER_DISCARD:
        case GL_TEXTURE_BINDING_3D:
        case GL_TEXTURE_BINDING_2D_ARRAY:
        case GL_SAMPLER_BINDING:
        case GL_READ_BUFFER:
        case GL_DRAW_BUFFER0:
        case GL_DRAW_BUFFER1:
        case GL_DRAW_BUFFER2:
        case GL_DRAW_BUFFER3:
        case GL_DRAW_BUFFER4:
        case GL_DRAW_BUFFER5:
        case GL_DRAW_BUFFER6:
        case GL_DRAW_BUFFER7:
        case GL_DRAW_BUFFER8:
        case GL_DRAW_BUFFER9:
        case GL_DRAW_BUFFER10:
        case GL_DRAW_BUFFER11:
        case GL_DRAW_BUFFER12:
        case GL_DRAW_BUFFER13:
        case GL_DRAW_BUFFER14:
        case GL_DRAW_BUFFER15:
        case GL_UNPACK_IMAGE_HEIGHT:
        case GL_UNPACK_SKIP_IMAGES:
        case GL_UNPACK_ROW_LENGTH:
        case GL_UNPACK_SKIP_ROWS:
        case GL_UNPACK_SKIP_PIXELS:
        case GL_PACK_ROW_LENGTH:
        case GL_PACK_SKIP_ROWS:
        case GL_PACK_SKIP_PIXELS:
        case GL_PIXEL_PACK_BUFFER_BINDING:
        case GL_PIXEL_UNPACK_BUFFER_BINDING:
        case GL_TRANSFORM_FEEDBACK_BUFFER_BINDING:
        case GL_TRANSFORM_FEEDBACK_PAUSED:
        case GL_TRANSFORM_FEEDBACK_ACTIVE:
        case GL_UNIFORM_BUFFER_BINDING:
        case GL_FRAGMENT_SHADER_DERIVATIVE_HINT:
        case GL_MAX_ELEMENT_INDEX:
        case GL_MAX_3D_TEXTURE_SIZE:
        case GL_MAX_ARRAY_TEXTURE_LAYERS:
        case GL_MAX_TEXTURE_LOD_BIAS:
        case GL_MAX_DRAW_BUFFERS:
        case GL_MAX_COLOR_ATTACHMENTS:
        case GL_MAX_ELEMENTS_INDICES:
        case GL_MAX_ELEMENTS_VERTICES:
        case GL_NUM_PROGRAM_BINARY_FORMATS:
        case GL_MAX_SERVER_WAIT_TIMEOUT:
        case GL_NUM_EXTENSIONS:
        case GL_MAJOR_VERSION:
        case GL_MINOR_VERSION:
        case GL_MAX_VERTEX_UNIFORM_COMPONENTS:
        case GL_MAX_VERTEX_UNIFORM_BLOCKS:
        case GL_MAX_VERTEX_OUTPUT_COMPONENTS:
        case GL_MAX_FRAGMENT_UNIFORM_COMPONENTS:
        case GL_MAX_FRAGMENT_UNIFORM_BLOCKS:
        case GL_MAX_FRAGMENT_INPUT_COMPONENTS:
        case GL_MIN_PROGRAM_TEXEL_OFFSET:
        case GL_MAX_PROGRAM_TEXEL_OFFSET:
        case GL_MAX_UNIFORM_BUFFER_BINDINGS:
        case GL_MAX_UNIFORM_BLOCK_SIZE:
        case GL_UNIFORM_BUFFER_OFFSET_ALIGNMENT:
        case GL_MAX_COMBINED_UNIFORM_BLOCKS:
        case GL_MAX_COMBINED_VERTEX_UNIFORM_COMPONENTS:
        case GL_MAX_COMBINED_FRAGMENT_UNIFORM_COMPONENTS:
        case GL_MAX_VARYING_COMPONENTS:
        case GL_MAX_TRANSFORM_FEEDBACK_INTERLEAVED_COMPONENTS:
        case GL_MAX_TRANSFORM_FEEDBACK_SEPARATE_ATTRIBS:
        case GL_MAX_TRANSFORM_FEEDBACK_SEPARATE_COMPONENTS:
        case GL_COPY_READ_BUFFER_BINDING:
        case GL_COPY_WRITE_BUFFER_BINDING:
#endif
            return 1;
        default:
            return std::numeric_limits<size_t>::max();
    }
}

size_t TextureParameterElementCount(GLenum pname) {
#ifdef GL_TEXTURE_CROP_RECT_OES
    if(pname == GL_TEXTURE_CROP_RECT_OES) return 4;
#endif
#ifdef GL_TEXTURE_BORDER_COLOR
    if(pname == GL_TEXTURE_BORDER_COLOR) return 4;
#endif
    switch(pname) {
        case GL_TEXTURE_MAG_FILTER:
        case GL_TEXTURE_MIN_FILTER:
        case GL_TEXTURE_WRAP_S:
        case GL_TEXTURE_WRAP_T:
        case kGlGenerateMipmap:
#ifdef GL_TEXTURE_MAX_LEVEL_APPLE
        case GL_TEXTURE_MAX_LEVEL_APPLE:
#endif
#ifdef GL_TEXTURE_MAX_ANISOTROPY_EXT
        case GL_TEXTURE_MAX_ANISOTROPY_EXT:
#endif
        case kGlTextureCompareModeExt:
        case kGlTextureCompareFuncExt:
#ifdef GL_TEXTURE_IMMUTABLE_FORMAT_EXT
        case GL_TEXTURE_IMMUTABLE_FORMAT_EXT:
#endif
#ifdef GL_TEXTURE_WRAP_R
        case GL_TEXTURE_WRAP_R:
        case GL_TEXTURE_MIN_LOD:
        case GL_TEXTURE_MAX_LOD:
        case GL_TEXTURE_BASE_LEVEL:
        case GL_TEXTURE_SWIZZLE_R:
        case GL_TEXTURE_SWIZZLE_G:
        case GL_TEXTURE_SWIZZLE_B:
        case GL_TEXTURE_SWIZZLE_A:
        case GL_TEXTURE_IMMUTABLE_LEVELS:
#endif
            return 1;
        default:
            return 0;
    }
}

size_t SamplerParameterElementCount(GLenum pname) {
    switch(pname) {
        case GL_TEXTURE_MAG_FILTER:
        case GL_TEXTURE_MIN_FILTER:
        case GL_TEXTURE_WRAP_S:
        case GL_TEXTURE_WRAP_T:
#ifdef GL_TEXTURE_WRAP_R
        case GL_TEXTURE_WRAP_R:
        case GL_TEXTURE_MIN_LOD:
        case GL_TEXTURE_MAX_LOD:
        case GL_TEXTURE_COMPARE_MODE:
        case GL_TEXTURE_COMPARE_FUNC:
#endif
#ifdef GL_TEXTURE_MAX_ANISOTROPY_EXT
        case GL_TEXTURE_MAX_ANISOTROPY_EXT:
#endif
            return 1;
        default:
            return 0;
    }
}

size_t ClearBufferElementCount(GLenum buffer) {
    switch(buffer) {
        case GL_COLOR: return 4;
        case GL_DEPTH:
        case GL_STENCIL: return 1;
        default: return 0;
    }
}

size_t UniformBlockElementCount(GLuint program, GLuint blockIndex,
                                GLenum pname) {
#ifdef GL_UNIFORM_BLOCK_ACTIVE_UNIFORM_INDICES
    if(pname == GL_UNIFORM_BLOCK_ACTIVE_UNIFORM_INDICES) {
        GLint count = 0;
        glGetActiveUniformBlockiv(program, blockIndex,
            GL_UNIFORM_BLOCK_ACTIVE_UNIFORMS, &count);
        return count >= 0 && count < 4096
            ? static_cast<size_t>(count)
            : std::numeric_limits<size_t>::max();
    }
#endif
    return 1;
}

size_t TextureEnvironmentElementCount(GLenum pname) {
    switch(pname) {
        case GL_TEXTURE_ENV_COLOR:
            return 4;
        case GL_TEXTURE_ENV_MODE:
        case GL_COMBINE_RGB:
        case GL_COMBINE_ALPHA:
        case GL_RGB_SCALE:
        case GL_ALPHA_SCALE:
        case GL_SRC0_RGB:
        case GL_SRC1_RGB:
        case GL_SRC2_RGB:
        case GL_SRC0_ALPHA:
        case GL_SRC1_ALPHA:
        case GL_SRC2_ALPHA:
        case GL_OPERAND0_RGB:
        case GL_OPERAND1_RGB:
        case GL_OPERAND2_RGB:
        case GL_OPERAND0_ALPHA:
        case GL_OPERAND1_ALPHA:
        case GL_OPERAND2_ALPHA:
#ifdef GL_COORD_REPLACE_OES
        case GL_COORD_REPLACE_OES:
#endif
#ifdef GL_TEXTURE_LOD_BIAS_EXT
        case GL_TEXTURE_LOD_BIAS_EXT:
#endif
            return 1;
        default:
            return 0;
    }
}

size_t FogElementCount(GLenum pname) {
    switch(pname) {
        case GL_FOG_COLOR:
            return 4;
        case GL_FOG_MODE:
        case GL_FOG_DENSITY:
        case GL_FOG_START:
        case GL_FOG_END:
            return 1;
        default:
            return 0;
    }
}

size_t LightElementCount(GLenum pname) {
    switch(pname) {
        case GL_AMBIENT:
        case GL_DIFFUSE:
        case GL_SPECULAR:
        case GL_POSITION:
            return 4;
        case GL_SPOT_DIRECTION:
            return 3;
        case GL_SPOT_EXPONENT:
        case GL_SPOT_CUTOFF:
        case GL_CONSTANT_ATTENUATION:
        case GL_LINEAR_ATTENUATION:
        case GL_QUADRATIC_ATTENUATION:
            return 1;
        default:
            return 0;
    }
}

size_t MaterialElementCount(GLenum pname) {
    switch(pname) {
        case GL_AMBIENT:
        case GL_DIFFUSE:
        case GL_SPECULAR:
        case GL_EMISSION:
        case GL_AMBIENT_AND_DIFFUSE:
            return 4;
        case GL_SHININESS:
            return 1;
        default:
            return 0;
    }
}

size_t LightModelElementCount(GLenum pname) {
    switch(pname) {
        case GL_LIGHT_MODEL_AMBIENT:
            return 4;
        case GL_LIGHT_MODEL_TWO_SIDE:
            return 1;
        default:
            return 0;
    }
}

size_t PointParameterElementCount(GLenum pname) {
    switch(pname) {
        case GL_POINT_DISTANCE_ATTENUATION:
            return 3;
        case GL_POINT_SIZE_MIN:
        case GL_POINT_SIZE_MAX:
        case GL_POINT_FADE_THRESHOLD_SIZE:
            return 1;
        default:
            return 0;
    }
}

bool PixelBytesPerPixel(GLenum format, GLenum type, size_t &bytesPerPixel,
                        GLenum &error);

bool PixelBytesPerPixel(GLenum format, GLenum type, size_t &bytesPerPixel,
                        GLenum &error) {
    error = GL_NO_ERROR;
    size_t components = 0;
    switch(format) {
        case GL_ALPHA:
        case GL_LUMINANCE:
#ifdef GL_RED
        case GL_RED:
        case GL_RED_INTEGER:
#endif
        case GL_DEPTH_COMPONENT:
            components = 1;
            break;
        case GL_LUMINANCE_ALPHA:
#ifdef GL_RG
        case GL_RG:
        case GL_RG_INTEGER:
#endif
            components = 2;
            break;
        case GL_RGB:
#ifdef GL_RGB_INTEGER
        case GL_RGB_INTEGER:
#endif
        case kGlSrgbExt:
            components = 3;
            break;
        case GL_RGBA:
#ifdef GL_RGBA_INTEGER
        case GL_RGBA_INTEGER:
#endif
#ifdef GL_BGRA_EXT
        case GL_BGRA_EXT:
#else
        case 0x80E1:
#endif
        case kGlSrgbAlphaExt:
            components = 4;
            break;
#ifdef GL_DEPTH_STENCIL
        case GL_DEPTH_STENCIL:
            components = 2;
            break;
#endif
        default:
            error = GL_INVALID_ENUM;
            return false;
    }

    switch(type) {
        case GL_UNSIGNED_BYTE:
        case GL_BYTE:
            bytesPerPixel = components;
            return true;
        case GL_UNSIGNED_SHORT:
        case GL_SHORT:
        case kGlHalfFloat:
        case kGlHalfFloatOes:
            return CheckedByteCount(components, 2, bytesPerPixel);
        case GL_UNSIGNED_INT:
        case GL_INT:
        case GL_FLOAT:
            return CheckedByteCount(components, 4, bytesPerPixel);
        case GL_UNSIGNED_SHORT_5_6_5:
            if(format != GL_RGB) break;
            bytesPerPixel = 2;
            return true;
        case GL_UNSIGNED_SHORT_4_4_4_4:
        case GL_UNSIGNED_SHORT_5_5_5_1:
            if(format != GL_RGBA) break;
            bytesPerPixel = 2;
            return true;
        case 0x8365u: /* GL_UNSIGNED_SHORT_4_4_4_4_REV_IMG */
#ifdef GL_BGRA_EXT
            if(format != GL_RGBA && format != GL_BGRA_EXT) break;
#else
            if(format != GL_RGBA && format != 0x80E1u) break;
#endif
            bytesPerPixel = 2;
            return true;
#ifdef GL_UNSIGNED_INT_2_10_10_10_REV
        case GL_UNSIGNED_INT_2_10_10_10_REV:
        case GL_UNSIGNED_INT_10F_11F_11F_REV:
        case GL_UNSIGNED_INT_5_9_9_9_REV:
            if(format != GL_RGBA && format != GL_RGBA_INTEGER &&
               format != GL_RGB) break;
            bytesPerPixel = 4;
            return true;
        case GL_UNSIGNED_INT_24_8:
            if(format != GL_DEPTH_STENCIL) break;
            bytesPerPixel = 4;
            return true;
        case GL_FLOAT_32_UNSIGNED_INT_24_8_REV:
            if(format != GL_DEPTH_STENCIL) break;
            bytesPerPixel = 8;
            return true;
#endif
        default:
            error = GL_INVALID_ENUM;
            return false;
    }
    error = GL_INVALID_OPERATION;
    return false;
}

bool PixelVolumeSize(GLsizei width, GLsizei height, GLsizei depth,
                     GLenum format, GLenum type, GLint alignment,
                     GLint rowLength, GLint imageHeight, GLint skipPixels,
                     GLint skipRows, GLint skipImages, size_t &byteCount,
                     GLenum &error, size_t *rowBytesOutput = nullptr,
                     size_t *rowStrideOutput = nullptr,
                     size_t *dataOffsetOutput = nullptr) {
    error = GL_NO_ERROR;
    byteCount = 0;
    if(rowBytesOutput) *rowBytesOutput = 0;
    if(rowStrideOutput) *rowStrideOutput = 0;
    if(dataOffsetOutput) *dataOffsetOutput = 0;
    if(width < 0 || height < 0 || depth < 0 || rowLength < 0 ||
       imageHeight < 0 || skipPixels < 0 || skipRows < 0 || skipImages < 0) {
        error = GL_INVALID_VALUE;
        return false;
    }
    if(alignment != 1 && alignment != 2 && alignment != 4 && alignment != 8) {
        error = GL_INVALID_OPERATION;
        return false;
    }
    size_t bytesPerPixel = 0;
    if(!PixelBytesPerPixel(format, type, bytesPerPixel, error)) return false;
    size_t rowBytes;
    if(!CheckedByteCount(static_cast<size_t>(width), bytesPerPixel,
                         rowBytes)) {
        error = GL_INVALID_VALUE;
        return false;
    }
    if(rowBytesOutput) *rowBytesOutput = rowBytes;
    if(!width || !height || !depth) {
        return true;
    }

    const size_t rowPixels = rowLength ? static_cast<size_t>(rowLength)
                                       : static_cast<size_t>(width);
    const size_t imageRows = imageHeight ? static_cast<size_t>(imageHeight)
                                         : static_cast<size_t>(height);
    size_t rawRow;
    if(!CheckedByteCount(rowPixels, bytesPerPixel, rawRow) ||
       rawRow > kMaximumTransfer - static_cast<size_t>(alignment - 1)) {
        error = GL_INVALID_VALUE;
        return false;
    }
    const size_t rowStride =
        (rawRow + static_cast<size_t>(alignment - 1)) &
        ~static_cast<size_t>(alignment - 1);
    if(rowStrideOutput) *rowStrideOutput = rowStride;
    size_t imageStride;
    if(!CheckedByteCount(imageRows, rowStride, imageStride)) {
        error = GL_INVALID_VALUE;
        return false;
    }

    const auto addProduct = [&](size_t count, size_t stride,
                                size_t &total) -> bool {
        size_t amount;
        if(!CheckedByteCount(count, stride, amount) ||
           amount > kMaximumTransfer - total) return false;
        total += amount;
        return true;
    };
    size_t dataOffset = 0;
    if(!addProduct(static_cast<size_t>(skipImages), imageStride,
                   dataOffset) ||
       !addProduct(static_cast<size_t>(skipRows), rowStride, dataOffset) ||
       !addProduct(static_cast<size_t>(skipPixels), bytesPerPixel,
                   dataOffset)) {
        error = GL_INVALID_VALUE;
        return false;
    }
    if(dataOffsetOutput) *dataOffsetOutput = dataOffset;
    size_t total = dataOffset;
    if(
       !addProduct(static_cast<size_t>(depth - 1), imageStride, total) ||
       !addProduct(static_cast<size_t>(height - 1), rowStride, total) ||
       rowBytes > kMaximumTransfer - total) {
        error = GL_INVALID_VALUE;
        return false;
    }
    total += rowBytes;
    byteCount = total;
    return true;
}

size_t IndexElementSize(GLenum type) {
    switch(type) {
        case GL_UNSIGNED_BYTE: return sizeof(GLubyte);
        case GL_UNSIGNED_SHORT: return sizeof(GLushort);
#ifdef GL_UNSIGNED_INT
        case GL_UNSIGNED_INT: return sizeof(GLuint);
#endif
        default: return 0;
    }
}

enum class ClientArrayKind : uint8_t {
    VertexAttrib,
    Vertex,
    Color,
    TexCoord,
    Normal,
    PointSize,
    MatrixIndex,
    Weight,
};

struct ClientArrayDescriptor {
    ClientArrayKind kind = ClientArrayKind::VertexAttrib;
    GLuint index = 0;
    GLint size = 0;
    GLenum type = 0;
    GLboolean normalized = GL_FALSE;
    GLsizei stride = 0;
    uint32_t guestPointer = 0;
    GLuint divisor = 0;
    bool integer = false;
    bool valid = false;
};

struct VertexArrayClientState {
    std::unordered_map<GLuint, ClientArrayDescriptor> vertexAttribs;
    std::unordered_set<GLuint> enabledVertexAttribs;
    std::unordered_map<GLuint, GLuint> vertexAttribDivisors;
    ClientArrayDescriptor vertex;
    ClientArrayDescriptor color;
    std::unordered_map<GLenum, ClientArrayDescriptor> texCoords;
    std::unordered_set<GLenum> enabledTexCoords;
    ClientArrayDescriptor normal;
    ClientArrayDescriptor pointSize;
    ClientArrayDescriptor matrixIndex;
    ClientArrayDescriptor weight;
    bool vertexEnabled = false;
    bool colorEnabled = false;
    bool normalEnabled = false;
    bool pointSizeEnabled = false;
    bool matrixIndexEnabled = false;
    bool weightEnabled = false;
};

struct ClientArrayContextState {
    std::unordered_map<GLuint, VertexArrayClientState> vertexArrays;
    GLuint currentVertexArray = 0;
    GLenum clientActiveTexture = GL_TEXTURE0;
};

std::mutex clientArrayStateMutex;
std::unordered_map<uintptr_t, ClientArrayContextState> clientArrayStates;
std::mutex singleSampleMsaaMutex;
std::unordered_map<uintptr_t, std::unordered_set<GLuint>>
    singleSampleMsaaRenderbuffers;

struct TrackedRenderbufferDims {
    GLsizei width = 0;
    GLsizei height = 0;
};

struct RenderbufferFormatContextState {
    std::unordered_map<GLuint, TrackedRenderbufferDims> stencilRbs;
    std::unordered_map<GLuint, TrackedRenderbufferDims> depthRbs;
};

std::mutex renderbufferFormatStateMutex;
std::unordered_map<uintptr_t, RenderbufferFormatContextState>
    renderbufferFormatStates;

struct PvrtcTexStorageInfo {
    GLenum target = 0;
    GLsizei levels = 0;
    GLsizei width = 0;
    GLsizei height = 0;
    bool is2bpp = false;
    bool hasAlpha = false;
    uint64_t materializedLevels[6] = {};
};

std::mutex pvrtcTexStorageMutex;
std::unordered_map<uintptr_t, std::unordered_map<GLuint, PvrtcTexStorageInfo>>
    pvrtcTexStorageStates;

static const void *clientArrayStateLifetimeKey =
    &clientArrayStateLifetimeKey;
static const void *auxiliarySharegroupStateLifetimeKey =
    &auxiliarySharegroupStateLifetimeKey;
std::mutex auxiliarySharegroupLifetimeMutex;

void RemoveClientArrayState(uintptr_t contextKey) {
    std::lock_guard<std::mutex> lock(clientArrayStateMutex);
    clientArrayStates.erase(contextKey);
}

void RemoveSingleSampleMsaaState(uintptr_t contextKey) {
    std::lock_guard<std::mutex> lock(singleSampleMsaaMutex);
    singleSampleMsaaRenderbuffers.erase(contextKey);
}

void RemoveRenderbufferFormatState(uintptr_t contextKey) {
    std::lock_guard<std::mutex> lock(renderbufferFormatStateMutex);
    renderbufferFormatStates.erase(contextKey);
}

void RemovePvrtcTexStorageState(uintptr_t contextKey) {
    std::lock_guard<std::mutex> lock(pvrtcTexStorageMutex);
    pvrtcTexStorageStates.erase(contextKey);
}

bool IgnoreGLErrorsEnabled() {
    static const bool enabled = []() {
        const char *value = getenv("LC32_IGNORE_GL_ERRORS");
        return value && strcmp(value, "1") == 0;
    }();
    return enabled;
}

bool FixTextureMinFilterEnabled() {
    static const bool enabled = []() {
        const char *value = getenv("LC32_FIX_TEXTURE_MIN_FILTER");
        return value && strcmp(value, "1") == 0;
    }();
    return enabled;
}

bool DiscardFramebufferEnabled() {
    static const bool enabled = []() {
        const char *value = getenv("LC32_ENABLE_DISCARD_FRAMEBUFFER");
        return value && *value && strcmp(value, "0") != 0;
    }();
    return enabled;
}

bool ReverseAttribLocationsEnabled() {
    static const bool enabled = []() {
        const char *value = getenv("LC32_REVERSE_ATTRIB_LOCATIONS");
        return value && strcmp(value, "1") == 0;
    }();
    return enabled;
}

bool PreferGLES2ContextEnabled() {
    static const bool enabled = []() {
        const char *value = getenv("LC32_PREFER_GLES2_CONTEXT");
        return value && strcmp(value, "1") == 0;
    }();
    return enabled;
}

bool NoGLES3Enabled() {
    static const bool enabled = []() {
        const char *value = getenv("LC32_NO_GLES3");
        return value && strcmp(value, "1") == 0;
    }();
    return enabled;
}

bool ForceGLES1ContextEnabled() {
    static const bool enabled = []() {
        const char *value = getenv("LC32_FORCE_GLES1_CONTEXT");
        return value && strcmp(value, "1") == 0;
    }();
    return enabled;
}

const char *SpoofedGLRendererString() {
    static const char *sRenderer = []() -> const char * {
        const char *env = getenv("LC32_GL_RENDERER");
        if(env && env[0] != '\0') {
            if(strcmp(env, "host") == 0 || strcmp(env, "0") == 0) {
                return nullptr;
            }
            return env;
        }
        const char *hw = getenv("LC32_HW_MACHINE");
        if(hw && hw[0] != '\0') {
            if(strncmp(hw, "iPad", 4) == 0) return "PowerVR SGX 554";
            return "PowerVR SGX 543";
        }
        return nullptr;
    }();
    return sRenderer;
}

int ConfiguredLimitFps() {
    static const int fps = []() -> int {
        const char *value = getenv("LC32_MAX_FPS");
        if(!value || !*value) value = getenv("LC32_LIMIT_FPS");
        if(!value || !*value) return 0;
        char *end = nullptr;
        const long parsed = strtol(value, &end, 10);
        if(end == value || *end != '\0' || parsed <= 0) return 0;
        return static_cast<int>(std::min<long>(parsed, 240));
    }();
    return fps;
}

GLenum RewriteTextureMinFilter(GLenum value) {
    switch(value) {
        case GL_NEAREST_MIPMAP_NEAREST:
            return GL_NEAREST;
        case GL_LINEAR_MIPMAP_NEAREST:
        case GL_NEAREST_MIPMAP_LINEAR:
        case GL_LINEAR_MIPMAP_LINEAR:
            return GL_LINEAR;
        default:
            return value;
    }
}

uintptr_t CurrentGLContextKey() {
    EAGLContext *context = EAGLContext.currentContext;
    const uintptr_t contextKey = reinterpret_cast<uintptr_t>(
        (__bridge void *)context);
    if(context && !objc_getAssociatedObject(
            context, clientArrayStateLifetimeKey)) {
        LC32EAGLContextStateLifetime *lifetime =
            [LC32EAGLContextStateLifetime new];
        lifetime->_contextKey = contextKey;
        objc_setAssociatedObject(context, clientArrayStateLifetimeKey,
            lifetime, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [lifetime release];
    }
    return contextKey;
}

bool CurrentContextIsES3() {
    EAGLContext *context = EAGLContext.currentContext;
    return context.API == kEAGLRenderingAPIOpenGLES3;
}

bool CurrentContextIsES1() {
    EAGLContext *context = EAGLContext.currentContext;
    return context.API == kEAGLRenderingAPIOpenGLES1;
}

static const void *drawableRenderbuffersKey = &drawableRenderbuffersKey;

// The sharegroup owns names; weak values do not keep layers (or their views)
// alive. Callers serialize access with the sharegroup's Objective-C lock.
NSMapTable<NSNumber *, CAEAGLLayer *> *DrawableRenderbuffers(
        EAGLSharegroup *sharegroup, bool create = false) {
    NSMapTable *buffers = objc_getAssociatedObject(
        sharegroup, drawableRenderbuffersKey);
    if(!buffers && create) {
        buffers = [NSMapTable strongToWeakObjectsMapTable];
        objc_setAssociatedObject(sharegroup, drawableRenderbuffersKey,
            buffers, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return buffers;
}

void ForgetDrawableRenderbuffers(GLsizei count, const GLuint *names) {
    EAGLSharegroup *sharegroup = EAGLContext.currentContext.sharegroup;
    @synchronized(sharegroup) {
        NSMapTable *buffers = DrawableRenderbuffers(sharegroup);
        for(GLsizei index = 0; index < count; ++index)
            [buffers removeObjectForKey:@(names[index])];
    }
}

void ForgetBoundDrawableRenderbuffer(GLenum target) {
    if(target != GL_RENDERBUFFER) return;
    GLint buffer = 0;
    glGetIntegerv(GL_RENDERBUFFER_BINDING, &buffer);
    const GLuint name = buffer;
    ForgetDrawableRenderbuffers(1, &name);
}

void BindDrawableRenderbuffer(GLuint buffer) {
    if(CurrentContextIsES1()) glBindRenderbufferOES(GL_RENDERBUFFER_OES, buffer);
    else glBindRenderbuffer(GL_RENDERBUFFER, buffer);
}

void ClearSingleSampleMsaaRenderbuffers(GLsizei count, const GLuint *names) {
    if(count <= 0 || !names || !EAGLContext.currentContext) return;
    const uintptr_t contextKey = CurrentGLContextKey();
    std::lock_guard<std::mutex> lock(singleSampleMsaaMutex);
    auto it = singleSampleMsaaRenderbuffers.find(contextKey);
    if(it == singleSampleMsaaRenderbuffers.end()) return;
    for(GLsizei i = 0; i < count; ++i) {
        it->second.erase(names[i]);
    }
    if(it->second.empty()) {
        singleSampleMsaaRenderbuffers.erase(it);
    }
}

void MarkBoundRenderbufferSingleSampleMsaa(GLenum target) {
    if(target != GL_RENDERBUFFER || !EAGLContext.currentContext) return;
    GLint rb = 0;
    glGetIntegerv(GL_RENDERBUFFER_BINDING, &rb);
    if(rb <= 0) return;
    const uintptr_t contextKey = CurrentGLContextKey();
    std::lock_guard<std::mutex> lock(singleSampleMsaaMutex);
    singleSampleMsaaRenderbuffers[contextKey].insert(static_cast<GLuint>(rb));
}

void ClearBoundRenderbufferSingleSampleMsaa(GLenum target) {
    if(target != GL_RENDERBUFFER || !EAGLContext.currentContext) return;
    GLint rb = 0;
    glGetIntegerv(GL_RENDERBUFFER_BINDING, &rb);
    if(rb <= 0) return;
    const GLuint name = static_cast<GLuint>(rb);
    ClearSingleSampleMsaaRenderbuffers(1, &name);
}

bool IsRenderbufferSingleSampleMsaa(GLuint rb) {
    if(!rb || !EAGLContext.currentContext) return false;
    const uintptr_t contextKey = CurrentGLContextKey();
    std::lock_guard<std::mutex> lock(singleSampleMsaaMutex);
    auto it = singleSampleMsaaRenderbuffers.find(contextKey);
    return it != singleSampleMsaaRenderbuffers.end() &&
           it->second.find(rb) != it->second.end();
}

constexpr GLenum kGlDepthComponent16 = 0x81A5u;
constexpr GLenum kGlDepthComponent24Oes = 0x81A6u;
constexpr GLenum kGlDepthComponent32Oes = 0x81A7u;
constexpr GLenum kGlDepth24Stencil8Oes = 0x88F0u;
constexpr GLenum kGlStencilIndex8 = 0x8D48u;
constexpr GLenum kGlDepthAttachment = 0x8D00u;
constexpr GLenum kGlStencilAttachment = 0x8D20u;
constexpr GLenum kGlRenderbufferTarget = 0x8D41u;
constexpr GLenum kGlRenderbufferBindingPname = 0x8CA7u;
constexpr GLenum kGlFramebufferAttachmentObjectType = 0x8CD0u;
constexpr GLenum kGlFramebufferAttachmentObjectName = 0x8CD1u;

bool IsStandaloneDepthFormat(GLenum internalformat) {
    return internalformat == kGlDepthComponent16 ||
           internalformat == kGlDepthComponent24Oes ||
           internalformat == kGlDepthComponent32Oes;
}

void ClearTrackedRenderbuffers(GLsizei count, const GLuint *names) {
    if(count <= 0 || !names || !EAGLContext.currentContext) return;
    const uintptr_t contextKey = CurrentGLContextKey();
    std::lock_guard<std::mutex> lock(renderbufferFormatStateMutex);
    auto it = renderbufferFormatStates.find(contextKey);
    if(it == renderbufferFormatStates.end()) return;
    for(GLsizei i = 0; i < count; ++i) {
        it->second.stencilRbs.erase(names[i]);
        it->second.depthRbs.erase(names[i]);
    }
    if(it->second.stencilRbs.empty() && it->second.depthRbs.empty()) {
        renderbufferFormatStates.erase(it);
    }
}

void ClearBoundRenderbufferStorageFormat(GLenum target) {
    if(target != kGlRenderbufferTarget || !EAGLContext.currentContext) return;
    GLint rb = 0;
    glGetIntegerv(kGlRenderbufferBindingPname, &rb);
    if(rb <= 0) return;
    const GLuint name = static_cast<GLuint>(rb);
    ClearTrackedRenderbuffers(1, &name);
}

void RecordBoundRenderbufferStorageFormat(GLenum target, GLenum internalformat,
                                          GLsizei width, GLsizei height) {
    if(target != kGlRenderbufferTarget || !EAGLContext.currentContext) return;
    GLint rb = 0;
    glGetIntegerv(kGlRenderbufferBindingPname, &rb);
    if(rb <= 0) return;
    const GLuint name = static_cast<GLuint>(rb);
    const uintptr_t contextKey = CurrentGLContextKey();
    std::lock_guard<std::mutex> lock(renderbufferFormatStateMutex);
    if(width > 0 && height > 0 && internalformat == kGlStencilIndex8) {
        auto &state = renderbufferFormatStates[contextKey];
        state.stencilRbs[name] = {width, height};
        state.depthRbs.erase(name);
    } else if(width > 0 && height > 0 &&
              IsStandaloneDepthFormat(internalformat)) {
        auto &state = renderbufferFormatStates[contextKey];
        state.depthRbs[name] = {width, height};
        state.stencilRbs.erase(name);
    } else {
        auto it = renderbufferFormatStates.find(contextKey);
        if(it != renderbufferFormatStates.end()) {
            it->second.stencilRbs.erase(name);
            it->second.depthRbs.erase(name);
            if(it->second.stencilRbs.empty() && it->second.depthRbs.empty()) {
                renderbufferFormatStates.erase(it);
            }
        }
    }
}

GLenum TextureBindingPnameForTarget(GLenum target) {
    if(target == GL_TEXTURE_2D) return GL_TEXTURE_BINDING_2D;
    if(target == GL_TEXTURE_CUBE_MAP ||
       (target >= GL_TEXTURE_CUBE_MAP_POSITIVE_X &&
        target <= GL_TEXTURE_CUBE_MAP_NEGATIVE_Z)) {
        return GL_TEXTURE_BINDING_CUBE_MAP;
    }
    return 0;
}

int CubeFaceIndexForTarget(GLenum target) {
    if(target == GL_TEXTURE_2D) return 0;
    if(target >= GL_TEXTURE_CUBE_MAP_POSITIVE_X &&
       target <= GL_TEXTURE_CUBE_MAP_NEGATIVE_Z) {
        return static_cast<int>(target - GL_TEXTURE_CUBE_MAP_POSITIVE_X);
    }
    return -1;
}

void ClearPvrtcTexStorageTextures(GLsizei count, const GLuint *names) {
    if(count <= 0 || !names || !EAGLContext.currentContext) return;
    const uintptr_t contextKey = CurrentGLContextKey();
    std::lock_guard<std::mutex> lock(pvrtcTexStorageMutex);
    auto it = pvrtcTexStorageStates.find(contextKey);
    if(it == pvrtcTexStorageStates.end()) return;
    for(GLsizei i = 0; i < count; ++i) {
        it->second.erase(names[i]);
    }
    if(it->second.empty()) {
        pvrtcTexStorageStates.erase(it);
    }
}

void ClearPvrtcTexStorageForBoundTexture(GLenum target) {
    const GLenum bindingPname = TextureBindingPnameForTarget(target);
    if(!bindingPname || !EAGLContext.currentContext) return;
    GLint texId = 0;
    glGetIntegerv(bindingPname, &texId);
    if(texId <= 0) return;
    const GLuint name = static_cast<GLuint>(texId);
    ClearPvrtcTexStorageTextures(1, &name);
}

bool RecordPvrtcTexStorageForBoundTexture(GLenum target, GLsizei levels,
                                          GLsizei width, GLsizei height,
                                          bool is2bpp, bool hasAlpha) {
    const GLenum bindingPname = TextureBindingPnameForTarget(target);
    if(!bindingPname || !EAGLContext.currentContext) return false;
    GLint texId = 0;
    glGetIntegerv(bindingPname, &texId);
    if(texId <= 0) return false;
    const uintptr_t contextKey = CurrentGLContextKey();
    PvrtcTexStorageInfo info = {};
    info.target = target;
    info.levels = levels;
    info.width = width;
    info.height = height;
    info.is2bpp = is2bpp;
    info.hasAlpha = hasAlpha;
    std::lock_guard<std::mutex> lock(pvrtcTexStorageMutex);
    pvrtcTexStorageStates[contextKey][static_cast<GLuint>(texId)] = info;
    return true;
}

bool LookupPendingPvrtcTexStorage(GLenum target, GLint level, int face,
                                  GLuint &texIdOut,
                                  PvrtcTexStorageInfo &metaOut) {
    texIdOut = 0;
    metaOut = {};
    if(face < 0 || face >= 6 || level < 0 || level >= 64 ||
       !EAGLContext.currentContext) {
        return false;
    }
    const GLenum bindingPname = TextureBindingPnameForTarget(target);
    if(!bindingPname) return false;
    GLint texId = 0;
    glGetIntegerv(bindingPname, &texId);
    if(texId <= 0) return false;
    const uintptr_t contextKey = CurrentGLContextKey();
    std::lock_guard<std::mutex> lock(pvrtcTexStorageMutex);
    auto ctxIt = pvrtcTexStorageStates.find(contextKey);
    if(ctxIt == pvrtcTexStorageStates.end()) return false;
    auto texIt = ctxIt->second.find(static_cast<GLuint>(texId));
    if(texIt == ctxIt->second.end()) return false;
    const PvrtcTexStorageInfo &info = texIt->second;
    const bool targetCompatible =
        (info.target == target) ||
        (info.target == GL_TEXTURE_CUBE_MAP &&
         target >= GL_TEXTURE_CUBE_MAP_POSITIVE_X &&
         target <= GL_TEXTURE_CUBE_MAP_NEGATIVE_Z);
    if(!targetCompatible || level >= info.levels) return false;
    if((info.materializedLevels[face] & (uint64_t{1} << level)) != 0) {
        return false;
    }
    texIdOut = static_cast<GLuint>(texId);
    metaOut = info;
    return true;
}

void MarkPvrtcTexStorageLevelMaterialized(GLuint texId, int face, GLint level) {
    if(!texId || face < 0 || face >= 6 || level < 0 || level >= 64 ||
       !EAGLContext.currentContext) {
        return;
    }
    const uintptr_t contextKey = CurrentGLContextKey();
    std::lock_guard<std::mutex> lock(pvrtcTexStorageMutex);
    auto ctxIt = pvrtcTexStorageStates.find(contextKey);
    if(ctxIt == pvrtcTexStorageStates.end()) return;
    auto texIt = ctxIt->second.find(texId);
    if(texIt == ctxIt->second.end()) return;
    texIt->second.materializedLevels[face] |= (uint64_t{1} << level);
}

void ClearFreshDrawableRenderbuffer(GLuint rb) {
    if(!rb || !EAGLContext.currentContext) return;
    for(int i = 0; i < 16; ++i) {
        const GLenum err = glGetError();
        if(err == GL_NO_ERROR) break;
        SetBridgeError(err);
    }
    const bool es1 = CurrentContextIsES1();
    const bool es3 = CurrentContextIsES3();
    GLint prevFbo = 0;
    GLint prevReadFbo = 0;
    GLint prevDrawFbo = 0;
    if(es3) {
#ifdef GL_READ_FRAMEBUFFER_BINDING
        glGetIntegerv(GL_READ_FRAMEBUFFER_BINDING, &prevReadFbo);
        glGetIntegerv(GL_DRAW_FRAMEBUFFER_BINDING, &prevDrawFbo);
#else
        glGetIntegerv(GL_FRAMEBUFFER_BINDING, &prevFbo);
#endif
    } else if(es1) {
        glGetIntegerv(GL_FRAMEBUFFER_BINDING_OES, &prevFbo);
    } else {
        glGetIntegerv(GL_FRAMEBUFFER_BINDING, &prevFbo);
    }
    GLfloat prevClearColor[4] = {0.0f, 0.0f, 0.0f, 0.0f};
    GLboolean prevColorMask[4] = {GL_TRUE, GL_TRUE, GL_TRUE, GL_TRUE};
    glGetFloatv(GL_COLOR_CLEAR_VALUE, prevClearColor);
    glGetBooleanv(GL_COLOR_WRITEMASK, prevColorMask);
    const GLboolean prevScissor = glIsEnabled(GL_SCISSOR_TEST);

    GLuint tempFbo = 0;
    if(es1) glGenFramebuffersOES(1, &tempFbo);
    else glGenFramebuffers(1, &tempFbo);
    if(tempFbo) {
        if(es1) {
            glBindFramebufferOES(GL_FRAMEBUFFER_OES, tempFbo);
            glFramebufferRenderbufferOES(GL_FRAMEBUFFER_OES,
                GL_COLOR_ATTACHMENT0_OES, GL_RENDERBUFFER_OES, rb);
            if(glCheckFramebufferStatusOES(GL_FRAMEBUFFER_OES) ==
               GL_FRAMEBUFFER_COMPLETE_OES) {
                if(prevScissor) glDisable(GL_SCISSOR_TEST);
                glColorMask(GL_TRUE, GL_TRUE, GL_TRUE, GL_TRUE);
                glClearColor(0.0f, 0.0f, 0.0f, 1.0f);
                glClear(GL_COLOR_BUFFER_BIT);
                glClearColor(prevClearColor[0], prevClearColor[1],
                    prevClearColor[2], prevClearColor[3]);
                glColorMask(prevColorMask[0], prevColorMask[1],
                    prevColorMask[2], prevColorMask[3]);
                if(prevScissor) glEnable(GL_SCISSOR_TEST);
            }
            glBindFramebufferOES(GL_FRAMEBUFFER_OES,
                static_cast<GLuint>(prevFbo));
            glDeleteFramebuffersOES(1, &tempFbo);
        } else {
            glBindFramebuffer(GL_FRAMEBUFFER, tempFbo);
            glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0,
                GL_RENDERBUFFER, rb);
            if(glCheckFramebufferStatus(GL_FRAMEBUFFER) ==
               GL_FRAMEBUFFER_COMPLETE) {
                if(prevScissor) glDisable(GL_SCISSOR_TEST);
                glColorMask(GL_TRUE, GL_TRUE, GL_TRUE, GL_TRUE);
                glClearColor(0.0f, 0.0f, 0.0f, 1.0f);
                glClear(GL_COLOR_BUFFER_BIT);
                glClearColor(prevClearColor[0], prevClearColor[1],
                    prevClearColor[2], prevClearColor[3]);
                glColorMask(prevColorMask[0], prevColorMask[1],
                    prevColorMask[2], prevColorMask[3]);
                if(prevScissor) glEnable(GL_SCISSOR_TEST);
            }
            if(es3) {
#ifdef GL_READ_FRAMEBUFFER
                glBindFramebuffer(GL_READ_FRAMEBUFFER,
                    static_cast<GLuint>(prevReadFbo));
                glBindFramebuffer(GL_DRAW_FRAMEBUFFER,
                    static_cast<GLuint>(prevDrawFbo));
#else
                glBindFramebuffer(GL_FRAMEBUFFER,
                    static_cast<GLuint>(prevFbo));
#endif
            } else {
                glBindFramebuffer(GL_FRAMEBUFFER,
                    static_cast<GLuint>(prevFbo));
            }
            glDeleteFramebuffers(1, &tempFbo);
        }
    }
    for(int i = 0; i < 16; ++i) {
        if(glGetError() == GL_NO_ERROR) break;
    }
}

BOOL ReconcileDrawableStorage(EAGLContext *context, NSUInteger target,
        id<EAGLDrawable> drawable, CAEAGLLayer *layer, BOOL result) {
    // Only guest-owned contexts have their GL object lifetimes tracked below.
    // Never change another current context's binding on a failed EAGL call.
    if(target != GL_RENDERBUFFER || context != EAGLContext.currentContext ||
            !context.guest_selfOrNull) return result;
    GLint binding = 0;
    glGetIntegerv(GL_RENDERBUFFER_BINDING, &binding);
    if(!binding) return result;
    const GLuint buffer = binding;
    EAGLSharegroup *sharegroup = context.sharegroup;
    @synchronized(sharegroup) {
        NSMapTable<NSNumber *, CAEAGLLayer *> *buffers =
            DrawableRenderbuffers(sharegroup, result && layer);
        GLuint previous = 0;
        if(layer) {
            for(NSNumber *name in buffers) {
                if(name.unsignedIntValue != buffer &&
                        [buffers objectForKey:name] == layer) {
                    previous = name.unsignedIntValue;
                    break;
                }
            }
        }
        NSString *format = layer.drawableProperties[kEAGLDrawablePropertyColorFormat];
        if(!result && layer && (!format ||
                [format isEqual:kEAGLColorFormatRGBA8] ||
                [format isEqual:kEAGLColorFormatRGB565] ||
                [format isEqual:kEAGLColorFormatSRGBA8])) {
            if(previous && (CurrentContextIsES1()
                    ? glIsRenderbufferOES(previous) : glIsRenderbuffer(previous))) {
                // Old engines can allocate a fresh buffer on every layout,
                // leaving the layer attached to its predecessor. Release only
                // that known attachment, not the object or the framebuffer.
                BOOL released = NO;
                BindDrawableRenderbuffer(previous);
                @try {
                    released = [context lc32_renderbufferStorage:target
                                                   fromDrawable:nil];
                } @finally {
                    BindDrawableRenderbuffer(buffer);
                }
                if(released) {
                    [buffers removeObjectForKey:@(previous)];
                    result = [context lc32_renderbufferStorage:target
                                                 fromDrawable:drawable];
                }
            }
        }
        if(result) {
            // Also retire the old record when native EAGL accepted the
            // replacement directly, without needing our release/retry.
            if(previous) [buffers removeObjectForKey:@(previous)];
            [buffers removeObjectForKey:@(buffer)];
            if(layer) [buffers setObject:layer forKey:@(buffer)];
        }
    }
    if(result) {
        ClearSingleSampleMsaaRenderbuffers(1, &buffer);
        if(drawable) ClearFreshDrawableRenderbuffer(buffer);
    }
    return result;
}

uintptr_t CurrentGLSharegroupKey() {
    EAGLContext *context = EAGLContext.currentContext;
    EAGLSharegroup *sharegroup = context.sharegroup;
    const uintptr_t sharegroupKey = reinterpret_cast<uintptr_t>(
        (__bridge void *)sharegroup);
    if(sharegroup) {
        std::lock_guard<std::mutex> lock(auxiliarySharegroupLifetimeMutex);
        if(!objc_getAssociatedObject(
                sharegroup, auxiliarySharegroupStateLifetimeKey)) {
            LC32EAGLSharegroupStateLifetime *lifetime =
                [LC32EAGLSharegroupStateLifetime new];
            lifetime->_sharegroupKey = sharegroupKey;
            objc_setAssociatedObject(sharegroup,
                auxiliarySharegroupStateLifetimeKey, lifetime,
                OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            [lifetime release];
        }
    }
    return sharegroupKey;
}

struct SyncSlot {
    GLsync sync = nullptr;
    uintptr_t sharegroupKey = 0;
    uint16_t generation = 0;
};

std::mutex syncStateMutex;
std::vector<SyncSlot> syncSlots;

uint32_t PublishSync(GLsync sync) {
    if(!sync) return 0;
    const uintptr_t sharegroupKey = CurrentGLSharegroupKey();
    std::lock_guard<std::mutex> lock(syncStateMutex);
    size_t index = 0;
    for(; index < syncSlots.size(); ++index) {
        if(!syncSlots[index].sync) break;
    }
    if(index == UINT16_MAX) return 0;
    if(index == syncSlots.size()) {
        try {
            syncSlots.push_back({});
        } catch(const std::bad_alloc &) {
            return 0;
        }
    }
    SyncSlot &slot = syncSlots[index];
    slot.generation = static_cast<uint16_t>(slot.generation + 1);
    if(!slot.generation) slot.generation = 1;
    slot.sync = sync;
    slot.sharegroupKey = sharegroupKey;
    return (static_cast<uint32_t>(slot.generation) << 16) |
        static_cast<uint32_t>(index + 1);
}

GLsync LookupSync(uint32_t token) {
    const uint32_t encodedIndex = token & UINT16_MAX;
    const uint16_t generation = static_cast<uint16_t>(token >> 16);
    if(!encodedIndex || !generation) return nullptr;
    const size_t index = encodedIndex - 1;
    const uintptr_t sharegroupKey = CurrentGLSharegroupKey();
    std::lock_guard<std::mutex> lock(syncStateMutex);
    if(index >= syncSlots.size()) return nullptr;
    const SyncSlot &slot = syncSlots[index];
    return slot.sync && slot.generation == generation &&
        slot.sharegroupKey == sharegroupKey ? slot.sync : nullptr;
}

GLsync TakeSync(uint32_t token) {
    const uint32_t encodedIndex = token & UINT16_MAX;
    const uint16_t generation = static_cast<uint16_t>(token >> 16);
    if(!encodedIndex || !generation) return nullptr;
    const size_t index = encodedIndex - 1;
    const uintptr_t sharegroupKey = CurrentGLSharegroupKey();
    std::lock_guard<std::mutex> lock(syncStateMutex);
    if(index >= syncSlots.size()) return nullptr;
    SyncSlot &slot = syncSlots[index];
    if(!slot.sync || slot.generation != generation ||
       slot.sharegroupKey != sharegroupKey) return nullptr;
    GLsync sync = slot.sync;
    slot.sync = nullptr;
    slot.sharegroupKey = 0;
    return sync;
}

bool NativeSyncObjectName(uint32_t token, GLuint &object) {
    GLsync sync = LookupSync(token);
    if(!sync) return false;
    object = static_cast<GLuint>(reinterpret_cast<uintptr_t>(sync));
    return true;
}

struct MappedBufferEntry {
    uintptr_t sharegroupKey = 0;
    GLenum target = 0;
    GLuint buffer = 0;
    GLvoid *nativePointer = nullptr;
    uint32_t guestPointer = 0;
    size_t length = 0;
    bool writable = false;
    bool flushExplicit = false;
    bool uploadWithSubDataOnUnmap = false;
};

std::mutex mappedBufferMutex;
std::vector<MappedBufferEntry> mappedBuffers;
std::mutex deferredGuestFreeMutex;
std::vector<uint32_t> deferredGuestFrees;

void ReleaseGuestMappingPointer(uint32_t guestPointer) {
    if(!guestPointer) return;
    if(Dynarmic_guest_thread_is_registered()) {
        guest_free(guestPointer);
        return;
    }
    try {
        std::lock_guard<std::mutex> lock(deferredGuestFreeMutex);
        deferredGuestFrees.push_back(guestPointer);
    } catch(const std::bad_alloc &) {
        // The guest allocation cannot safely be released from this thread.
    }
}

void DrainDeferredGuestMappingFrees() {
    if(!Dynarmic_guest_thread_is_registered()) return;
    for(;;) {
        uint32_t guestPointer = 0;
        {
            std::lock_guard<std::mutex> lock(deferredGuestFreeMutex);
            if(deferredGuestFrees.empty()) return;
            guestPointer = deferredGuestFrees.back();
            deferredGuestFrees.pop_back();
        }
        guest_free(guestPointer);
    }
}

GLenum BufferBindingPname(GLenum target) {
    switch(target) {
        case GL_ARRAY_BUFFER: return GL_ARRAY_BUFFER_BINDING;
        case GL_ELEMENT_ARRAY_BUFFER: return GL_ELEMENT_ARRAY_BUFFER_BINDING;
#ifdef GL_COPY_READ_BUFFER
        case GL_COPY_READ_BUFFER: return GL_COPY_READ_BUFFER_BINDING;
        case GL_COPY_WRITE_BUFFER: return GL_COPY_WRITE_BUFFER_BINDING;
        case GL_PIXEL_PACK_BUFFER: return GL_PIXEL_PACK_BUFFER_BINDING;
        case GL_PIXEL_UNPACK_BUFFER: return GL_PIXEL_UNPACK_BUFFER_BINDING;
        case GL_TRANSFORM_FEEDBACK_BUFFER:
            return GL_TRANSFORM_FEEDBACK_BUFFER_BINDING;
        case GL_UNIFORM_BUFFER: return GL_UNIFORM_BUFFER_BINDING;
#endif
        default: return 0;
    }
}

bool BoundBuffer(GLenum target, GLuint &buffer) {
    const GLenum bindingPname = BufferBindingPname(target);
    if(!bindingPname) return false;
    GLint value = 0;
    glGetIntegerv(bindingPname, &value);
    buffer = static_cast<GLuint>(value);
    return buffer != 0;
}

std::vector<MappedBufferEntry>::iterator FindMappedBufferLocked(
        uintptr_t sharegroupKey, GLenum target, GLuint buffer) {
    (void)target;
    return std::find_if(mappedBuffers.begin(), mappedBuffers.end(),
        [=](const MappedBufferEntry &entry) {
            return entry.sharegroupKey == sharegroupKey &&
                entry.buffer == buffer;
        });
}

uint32_t RetireMappedBufferLocked(uintptr_t sharegroupKey, GLuint buffer) {
    auto mapped = FindMappedBufferLocked(sharegroupKey, 0, buffer);
    if(mapped == mappedBuffers.end()) return 0;
    const uint32_t guestPointer = mapped->guestPointer;
    mappedBuffers.erase(mapped);
    return guestPointer;
}

struct ShadowCompareState {
    GLenum mode = GL_NONE;
    GLenum func = GL_LEQUAL;
};

struct Texture2DTrackState {
    GLsizei width = 0;
    GLsizei height = 0;
    GLenum minFilter = GL_NEAREST_MIPMAP_LINEAR;
    GLenum wrapS = GL_REPEAT;
    GLenum wrapT = GL_REPEAT;
    bool hasMipmaps = false;
    bool npotOverridden = false;
};

struct FboAttachmentRecord {
    GLenum objectType = GL_NONE;
    GLenum textarget = 0;
    GLuint name = 0;
    GLint level = 0;
    GLint layer = 0;
};

struct FboTrackedState {
    uint64_t version = 0;
    std::unordered_map<GLenum, FboAttachmentRecord> attachments;
};

struct FboSyncContextState {
    std::unordered_map<GLuint, uint64_t> syncedVersions;
};

struct TrackedShaderSource {
    GLenum type = 0;
    std::string source;
};

struct SharegroupExtraState {
    std::unordered_map<GLuint, ShadowCompareState> shadowCompareStates;
    std::unordered_set<GLuint> generateMipmapTextures;
    std::unordered_map<GLuint, Texture2DTrackState> tex2DStates;
    std::unordered_map<GLuint, FboTrackedState> fboAttachments;
    std::unordered_map<GLuint, TrackedShaderSource> shaderSources;
    size_t npotNoMipmapCount = 0;
};

std::mutex sharegroupExtraMutex;
std::unordered_map<uintptr_t, SharegroupExtraState> sharegroupExtraStates;
std::mutex fboSyncStateMutex;
std::unordered_map<uintptr_t, FboSyncContextState> fboSyncStates;
std::atomic<uint64_t> gNextFboAttachmentVersion{1};

void RemoveFboSyncState(uintptr_t contextKey) {
    if(!contextKey) return;
    std::lock_guard<std::mutex> lock(fboSyncStateMutex);
    fboSyncStates.erase(contextKey);
}

bool IsPowerOfTwoDim(GLsizei value) {
    return value > 0 && (value & (value - 1)) == 0;
}

bool IsTex2DNpotWithoutMipmaps(const Texture2DTrackState &state) {
    return state.width > 0 && state.height > 0 &&
           (!IsPowerOfTwoDim(state.width) || !IsPowerOfTwoDim(state.height)) &&
           !state.hasMipmaps;
}

void UpdateNpotNoMipmapCount(SharegroupExtraState &sg,
                             bool wasNpot, bool isNpot) {
    if(!wasNpot && isNpot) {
        ++sg.npotNoMipmapCount;
    } else if(wasNpot && !isNpot && sg.npotNoMipmapCount > 0) {
        --sg.npotNoMipmapCount;
    }
}

void RemoveAuxiliarySharegroupState(uintptr_t sharegroupKey) {
    for(;;) {
        uint32_t guestPointer = 0;
        {
            std::lock_guard<std::mutex> lock(mappedBufferMutex);
            auto mapped = std::find_if(mappedBuffers.begin(),
                mappedBuffers.end(), [=](const MappedBufferEntry &entry) {
                    return entry.sharegroupKey == sharegroupKey;
                });
            if(mapped == mappedBuffers.end()) break;
            guestPointer = mapped->guestPointer;
            mappedBuffers.erase(mapped);
        }
        ReleaseGuestMappingPointer(guestPointer);
    }
    {
        std::lock_guard<std::mutex> lock(syncStateMutex);
        for(SyncSlot &slot : syncSlots) {
            if(slot.sharegroupKey == sharegroupKey) {
                slot.sync = nullptr;
                slot.sharegroupKey = 0;
            }
        }
    }
    {
        std::lock_guard<std::mutex> lock(sharegroupExtraMutex);
        sharegroupExtraStates.erase(sharegroupKey);
    }
}

GLenum TranslateHalfFloatTypeForCurrentContext(GLenum type) {
    if(type == kGlHalfFloatOes && CurrentContextIsES3()) {
        return kGlHalfFloat;
    }
    return type;
}

GLenum PromoteRenderbufferInternalFormat(GLenum internalformat) {
    if(internalformat == GL_RGBA || internalformat == kGlBgraExt) {
        return kGlRgba8Oes;
    }
    if(internalformat == GL_RGB) return kGlRgb8Oes;
    return internalformat;
}

void BlitFramebufferWithoutScissor(GLint srcX0, GLint srcY0,
                                   GLint srcX1, GLint srcY1,
                                   GLint dstX0, GLint dstY0,
                                   GLint dstX1, GLint dstY1,
                                   GLbitfield mask, GLenum filter) {
    const GLboolean scissorEnabled = glIsEnabled(GL_SCISSOR_TEST);
    if(scissorEnabled) glDisable(GL_SCISSOR_TEST);
    glBlitFramebuffer(srcX0, srcY0, srcX1, srcY1, dstX0, dstY0, dstX1, dstY1,
        mask, filter);
    if(scissorEnabled) glEnable(GL_SCISSOR_TEST);
}

void NormalizeTexImageInternalFormatForES3(GLint &internalformat,
                                           GLenum &format, GLenum type) {
    if(!CurrentContextIsES3()) return;
    const GLenum ifmt = static_cast<GLenum>(internalformat);
    if(ifmt == kGlDepthStencil) {
        internalformat = static_cast<GLint>(kGlDepth24Stencil8Oes);
        return;
    }
    if(ifmt == GL_DEPTH_COMPONENT) {
        if(type == GL_UNSIGNED_SHORT) {
            internalformat = static_cast<GLint>(kGlDepthComponent16);
        } else if(type == GL_UNSIGNED_INT) {
            internalformat = static_cast<GLint>(kGlDepthComponent24Oes);
        } else if(type == GL_FLOAT) {
            internalformat = static_cast<GLint>(kGlDepthComponent32F);
        }
        return;
    }
    if(ifmt == kGlSrgbExt) {
        internalformat = static_cast<GLint>(kGlSrgb8);
        return;
    }
    if(ifmt == kGlSrgbAlphaExt) {
        internalformat = static_cast<GLint>(kGlSrgb8Alpha8);
        return;
    }
    if(type == GL_FLOAT) {
        switch(ifmt) {
            case GL_RGBA:
                internalformat = static_cast<GLint>(kGlRgba32F);
                break;
            case GL_RGB:
                internalformat = static_cast<GLint>(kGlRgb32F);
                break;
            case GL_LUMINANCE_ALPHA:
                internalformat = static_cast<GLint>(kGlRg32F);
                if(format == GL_LUMINANCE_ALPHA) format = kGlRg;
                break;
            case GL_LUMINANCE:
                internalformat = static_cast<GLint>(kGlR32F);
                if(format == GL_LUMINANCE) format = kGlRed;
                break;
            case GL_ALPHA:
                internalformat = static_cast<GLint>(kGlR32F);
                if(format == GL_ALPHA) format = kGlRed;
                break;
            case kGlRed:
                internalformat = static_cast<GLint>(kGlR32F);
                break;
            case kGlRg:
                internalformat = static_cast<GLint>(kGlRg32F);
                break;
            default:
                break;
        }
        return;
    }
    if(type == kGlHalfFloat || type == kGlHalfFloatOes) {
        switch(ifmt) {
            case GL_RGBA:
                internalformat = static_cast<GLint>(kGlRgba16F);
                break;
            case GL_RGB:
                internalformat = static_cast<GLint>(kGlRgb16F);
                break;
            case GL_LUMINANCE_ALPHA:
                internalformat = static_cast<GLint>(kGlRg16F);
                if(format == GL_LUMINANCE_ALPHA) format = kGlRg;
                break;
            case GL_LUMINANCE:
                internalformat = static_cast<GLint>(kGlR16F);
                if(format == GL_LUMINANCE) format = kGlRed;
                break;
            case GL_ALPHA:
                internalformat = static_cast<GLint>(kGlR16F);
                if(format == GL_ALPHA) format = kGlRed;
                break;
            case kGlRed:
                internalformat = static_cast<GLint>(kGlR16F);
                break;
            case kGlRg:
                internalformat = static_cast<GLint>(kGlRg16F);
                break;
            default:
                break;
        }
    }
}

GLuint CurrentBoundTextureForTarget(GLenum target) {
    const GLenum bindingPname = TextureBindingPnameForTarget(target);
    if(!bindingPname || !EAGLContext.currentContext) return 0;
    GLint texId = 0;
    glGetIntegerv(bindingPname, &texId);
    return texId > 0 ? static_cast<GLuint>(texId) : 0;
}

GLuint CurrentBoundFramebufferForTarget(GLenum target) {
    if(!EAGLContext.currentContext) return 0;
    GLenum pname = GL_FRAMEBUFFER_BINDING;
    if(CurrentContextIsES1()) {
        pname = GL_FRAMEBUFFER_BINDING_OES;
    } else if(CurrentContextIsES3()) {
#ifdef GL_READ_FRAMEBUFFER
        if(target == GL_READ_FRAMEBUFFER) {
            pname = GL_READ_FRAMEBUFFER_BINDING;
        } else {
            pname = GL_DRAW_FRAMEBUFFER_BINDING;
        }
#endif
    }
#ifdef GL_READ_FRAMEBUFFER_APPLE
    else if(target == GL_READ_FRAMEBUFFER_APPLE) {
        pname = GL_READ_FRAMEBUFFER_BINDING_APPLE;
    } else if(target == GL_DRAW_FRAMEBUFFER_APPLE) {
        pname = GL_DRAW_FRAMEBUFFER_BINDING_APPLE;
    }
#endif
    GLint fbo = 0;
    glGetIntegerv(pname, &fbo);
    return fbo > 0 ? static_cast<GLuint>(fbo) : 0;
}

void ClearTrackedTextureExtraState(GLsizei count, const GLuint *names) {
    if(count <= 0 || !names || !EAGLContext.currentContext) return;
    const uintptr_t sharegroupKey = CurrentGLSharegroupKey();
    if(!sharegroupKey) return;
    std::lock_guard<std::mutex> lock(sharegroupExtraMutex);
    auto it = sharegroupExtraStates.find(sharegroupKey);
    if(it == sharegroupExtraStates.end()) return;
    auto &sg = it->second;
    for(GLsizei i = 0; i < count; ++i) {
        sg.shadowCompareStates.erase(names[i]);
        sg.generateMipmapTextures.erase(names[i]);
        auto texIt = sg.tex2DStates.find(names[i]);
        if(texIt != sg.tex2DStates.end()) {
            UpdateNpotNoMipmapCount(sg, IsTex2DNpotWithoutMipmaps(texIt->second),
                false);
            sg.tex2DStates.erase(texIt);
        }
    }
}

void ClearTrackedShaderSource(GLuint shader) {
    if(!shader || !EAGLContext.currentContext) return;
    const uintptr_t sharegroupKey = CurrentGLSharegroupKey();
    if(!sharegroupKey) return;
    std::lock_guard<std::mutex> lock(sharegroupExtraMutex);
    auto it = sharegroupExtraStates.find(sharegroupKey);
    if(it != sharegroupExtraStates.end()) {
        it->second.shaderSources.erase(shader);
    }
}

void RecordTrackedShaderSource(GLuint shader, GLenum type,
                               const std::string &source) {
    if(!shader || !EAGLContext.currentContext) return;
    const uintptr_t sharegroupKey = CurrentGLSharegroupKey();
    if(!sharegroupKey) return;
    std::lock_guard<std::mutex> lock(sharegroupExtraMutex);
    sharegroupExtraStates[sharegroupKey].shaderSources[shader] = {type, source};
}

bool LookupTrackedShaderSource(GLuint shader, GLenum &typeOut,
                               std::string &sourceOut) {
    typeOut = 0;
    sourceOut.clear();
    if(!shader || !EAGLContext.currentContext) return false;
    const uintptr_t sharegroupKey = CurrentGLSharegroupKey();
    if(sharegroupKey) {
        std::lock_guard<std::mutex> lock(sharegroupExtraMutex);
        auto it = sharegroupExtraStates.find(sharegroupKey);
        if(it != sharegroupExtraStates.end()) {
            auto sit = it->second.shaderSources.find(shader);
            if(sit != it->second.shaderSources.end()) {
                typeOut = sit->second.type;
                sourceOut = sit->second.source;
                return true;
            }
        }
    }
    GLint shaderType = 0;
    glGetShaderiv(shader, GL_SHADER_TYPE, &shaderType);
    if(shaderType != GL_VERTEX_SHADER && shaderType != GL_FRAGMENT_SHADER) {
        return false;
    }
    GLint srcLen = 0;
    glGetShaderiv(shader, GL_SHADER_SOURCE_LENGTH, &srcLen);
    if(srcLen <= 1) return false;
    std::vector<GLchar> buf(static_cast<size_t>(srcLen) + 1, 0);
    GLsizei written = 0;
    glGetShaderSource(shader, srcLen, &written, buf.data());
    if(written <= 0) return false;
    typeOut = static_cast<GLenum>(shaderType);
    sourceOut.assign(buf.data(), static_cast<size_t>(written));
    return true;
}

void ClearTrackedFboAttachments(GLsizei count, const GLuint *names) {
    if(count <= 0 || !names || !EAGLContext.currentContext) return;
    const uintptr_t sharegroupKey = CurrentGLSharegroupKey();
    const uintptr_t contextKey = CurrentGLContextKey();
    if(sharegroupKey) {
        std::lock_guard<std::mutex> lock(sharegroupExtraMutex);
        auto it = sharegroupExtraStates.find(sharegroupKey);
        if(it != sharegroupExtraStates.end()) {
            for(GLsizei i = 0; i < count; ++i) {
                it->second.fboAttachments.erase(names[i]);
            }
        }
    }
    if(contextKey) {
        std::lock_guard<std::mutex> lock(fboSyncStateMutex);
        auto it = fboSyncStates.find(contextKey);
        if(it != fboSyncStates.end()) {
            for(GLsizei i = 0; i < count; ++i) {
                it->second.syncedVersions.erase(names[i]);
            }
        }
    }
}

void RecordFboAttachment(GLenum fbTarget, GLenum attachment,
                         GLenum objectType, GLenum textarget,
                         GLuint name, GLint level, GLint layer) {
    if(!EAGLContext.currentContext) return;
    const GLuint fbo = CurrentBoundFramebufferForTarget(fbTarget);
    if(!fbo) return;
    const uintptr_t sharegroupKey = CurrentGLSharegroupKey();
    if(!sharegroupKey) return;
    const uint64_t newVersion =
        gNextFboAttachmentVersion.fetch_add(1, std::memory_order_relaxed);
    {
        std::lock_guard<std::mutex> lock(sharegroupExtraMutex);
        auto &fboState = sharegroupExtraStates[sharegroupKey].fboAttachments[fbo];
        fboState.version = newVersion;
        if(name == 0) {
            fboState.attachments[attachment] = {GL_NONE, 0, 0, 0, 0};
        } else {
            fboState.attachments[attachment] =
                {objectType, textarget, name, level, layer};
        }
    }
    const uintptr_t contextKey = CurrentGLContextKey();
    if(contextKey) {
        std::lock_guard<std::mutex> lock(fboSyncStateMutex);
        fboSyncStates[contextKey].syncedVersions[fbo] = newVersion;
    }
}

void ReplaySharegroupFboAttachmentsIfNeeded(GLenum fbTarget, GLuint fbo) {
    if(!fbo || !EAGLContext.currentContext) return;
    const uintptr_t contextKey = CurrentGLContextKey();
    const uintptr_t sharegroupKey = CurrentGLSharegroupKey();
    if(!contextKey || !sharegroupKey) return;

    uint64_t syncedVersion = 0;
    {
        std::lock_guard<std::mutex> lock(fboSyncStateMutex);
        auto ctxIt = fboSyncStates.find(contextKey);
        if(ctxIt != fboSyncStates.end()) {
            auto fboIt = ctxIt->second.syncedVersions.find(fbo);
            if(fboIt != ctxIt->second.syncedVersions.end()) {
                syncedVersion = fboIt->second;
            }
        }
    }

    uint64_t targetVersion = 0;
    std::vector<std::pair<GLenum, FboAttachmentRecord>> snapshot;
    {
        std::lock_guard<std::mutex> lock(sharegroupExtraMutex);
        auto sgIt = sharegroupExtraStates.find(sharegroupKey);
        if(sgIt == sharegroupExtraStates.end()) return;
        auto fboIt = sgIt->second.fboAttachments.find(fbo);
        if(fboIt == sgIt->second.fboAttachments.end()) return;
        const FboTrackedState &state = fboIt->second;
        if(state.version == 0 || state.version == syncedVersion) return;
        targetVersion = state.version;
        snapshot.reserve(state.attachments.size());
        for(const auto &entry : state.attachments) {
            snapshot.push_back(entry);
        }
    }

    const bool es1 = CurrentContextIsES1();
    const bool es3 = CurrentContextIsES3();
    for(const auto &entry : snapshot) {
        const GLenum attachment = entry.first;
        const FboAttachmentRecord &rec = entry.second;
        if(rec.name == 0 || rec.objectType == GL_NONE) {
            if(es1) {
                glFramebufferRenderbufferOES(
                    fbTarget, attachment, GL_RENDERBUFFER_OES, 0);
            } else {
                glFramebufferRenderbuffer(
                    fbTarget, attachment, GL_RENDERBUFFER, 0);
            }
            continue;
        }
        if(rec.objectType == GL_TEXTURE) {
            if(glIsTexture(rec.name) != GL_TRUE) continue;
            if(rec.textarget == 0) {
                if(es3) {
                    glFramebufferTextureLayer(
                        fbTarget, attachment, rec.name, rec.level, rec.layer);
                }
            } else if(es1) {
                glFramebufferTexture2DOES(
                    fbTarget, attachment, rec.textarget, rec.name, rec.level);
            } else {
                glFramebufferTexture2D(
                    fbTarget, attachment, rec.textarget, rec.name, rec.level);
            }
        } else {
            const bool live = es1
                ? (glIsRenderbufferOES(rec.name) == GL_TRUE)
                : (glIsRenderbuffer(rec.name) == GL_TRUE);
            if(!live) continue;
            if(es1) {
                glFramebufferRenderbufferOES(
                    fbTarget, attachment, GL_RENDERBUFFER_OES, rec.name);
            } else {
                glFramebufferRenderbuffer(
                    fbTarget, attachment, GL_RENDERBUFFER, rec.name);
            }
        }
    }

    {
        std::lock_guard<std::mutex> lock(fboSyncStateMutex);
        fboSyncStates[contextKey].syncedVersions[fbo] = targetVersion;
    }
}

bool LookupSharegroupFboAttachment(GLuint fbo, GLenum attachment,
                                   FboAttachmentRecord &out) {
    out = {};
    if(!fbo || !EAGLContext.currentContext) return false;
    const uintptr_t sharegroupKey = CurrentGLSharegroupKey();
    if(!sharegroupKey) return false;
    std::lock_guard<std::mutex> lock(sharegroupExtraMutex);
    auto sgIt = sharegroupExtraStates.find(sharegroupKey);
    if(sgIt == sharegroupExtraStates.end()) return false;
    auto fboIt = sgIt->second.fboAttachments.find(fbo);
    if(fboIt == sgIt->second.fboAttachments.end()) return false;
    auto attIt = fboIt->second.attachments.find(attachment);
    if(attIt == fboIt->second.attachments.end() ||
       attIt->second.name == 0 || attIt->second.objectType == GL_NONE) {
        return false;
    }
    out = attIt->second;
    return true;
}

bool QueryMirroredFboAttachmentParam(GLenum fbTarget, GLenum attachment,
                                     GLenum pname, GLint &valueOut) {
    const GLuint fbo = CurrentBoundFramebufferForTarget(fbTarget);
    if(!fbo) return false;
    FboAttachmentRecord rec = {};
    if(!LookupSharegroupFboAttachment(fbo, attachment, rec)) return false;
    const bool live = (rec.objectType == GL_TEXTURE)
        ? (glIsTexture(rec.name) == GL_TRUE)
        : (CurrentContextIsES1()
            ? (glIsRenderbufferOES(rec.name) == GL_TRUE)
            : (glIsRenderbuffer(rec.name) == GL_TRUE));
    if(!live) return false;
    switch(pname) {
        case GL_FRAMEBUFFER_ATTACHMENT_OBJECT_TYPE:
            valueOut = static_cast<GLint>(rec.objectType);
            return true;
        case GL_FRAMEBUFFER_ATTACHMENT_OBJECT_NAME:
            valueOut = static_cast<GLint>(rec.name);
            return true;
        case GL_FRAMEBUFFER_ATTACHMENT_TEXTURE_LEVEL:
            if(rec.objectType != GL_TEXTURE) return false;
            valueOut = rec.level;
            return true;
        case GL_FRAMEBUFFER_ATTACHMENT_TEXTURE_CUBE_MAP_FACE:
            if(rec.objectType != GL_TEXTURE) return false;
            if(rec.textarget >= GL_TEXTURE_CUBE_MAP_POSITIVE_X &&
               rec.textarget <= GL_TEXTURE_CUBE_MAP_NEGATIVE_Z) {
                valueOut = static_cast<GLint>(rec.textarget);
            } else {
                valueOut = 0;
            }
            return true;
#ifdef GL_FRAMEBUFFER_ATTACHMENT_TEXTURE_LAYER
        case GL_FRAMEBUFFER_ATTACHMENT_TEXTURE_LAYER:
            if(rec.objectType != GL_TEXTURE) return false;
            valueOut = rec.layer;
            return true;
#endif
        default:
            return false;
    }
}

void RecordGenerateMipmapFlag(GLenum target, bool enabled) {
    const GLuint texId = CurrentBoundTextureForTarget(target);
    if(!texId) return;
    const uintptr_t sharegroupKey = CurrentGLSharegroupKey();
    if(!sharegroupKey) return;
    std::lock_guard<std::mutex> lock(sharegroupExtraMutex);
    auto &set = sharegroupExtraStates[sharegroupKey].generateMipmapTextures;
    if(enabled) set.insert(texId);
    else set.erase(texId);
}

bool QueryGenerateMipmapFlag(GLenum target) {
    const GLuint texId = CurrentBoundTextureForTarget(target);
    if(!texId) return false;
    const uintptr_t sharegroupKey = CurrentGLSharegroupKey();
    if(!sharegroupKey) return false;
    std::lock_guard<std::mutex> lock(sharegroupExtraMutex);
    auto it = sharegroupExtraStates.find(sharegroupKey);
    if(it == sharegroupExtraStates.end()) return false;
    return it->second.generateMipmapTextures.find(texId) !=
           it->second.generateMipmapTextures.end();
}

void PreservePendingGLErrors();
bool ContextSupportsShadowSamplers();

void MaybeAutoGenerateMipmapAfterUpload(GLenum target, GLint level) {
    if(level != 0 || CurrentContextIsES1() || !EAGLContext.currentContext) {
        return;
    }
    GLenum genTarget = 0;
    if(target == GL_TEXTURE_2D) {
        genTarget = GL_TEXTURE_2D;
    } else if(target >= GL_TEXTURE_CUBE_MAP_POSITIVE_X &&
              target <= GL_TEXTURE_CUBE_MAP_NEGATIVE_Z) {
        genTarget = GL_TEXTURE_CUBE_MAP;
    } else {
        return;
    }
    if(!QueryGenerateMipmapFlag(genTarget)) return;
    PreservePendingGLErrors();
    glGenerateMipmap(genTarget);
    const GLenum genErr = glGetError();
    if(genErr == GL_NO_ERROR && genTarget == GL_TEXTURE_2D) {
        const GLuint texId = CurrentBoundTextureForTarget(GL_TEXTURE_2D);
        const uintptr_t sharegroupKey = CurrentGLSharegroupKey();
        if(texId && sharegroupKey) {
            std::lock_guard<std::mutex> lock(sharegroupExtraMutex);
            auto &sg = sharegroupExtraStates[sharegroupKey];
            auto &state = sg.tex2DStates[texId];
            const bool wasNpot = IsTex2DNpotWithoutMipmaps(state);
            state.hasMipmaps = true;
            UpdateNpotNoMipmapCount(sg, wasNpot,
                IsTex2DNpotWithoutMipmaps(state));
        }
    }
    for(int i = 0; i < 8; ++i) {
        if(glGetError() == GL_NO_ERROR) break;
    }
}

void RecordTex2DUploadState(GLenum target, GLint level,
                            GLsizei width, GLsizei height) {
    if(target != GL_TEXTURE_2D || !EAGLContext.currentContext) return;
    const GLuint texId = CurrentBoundTextureForTarget(GL_TEXTURE_2D);
    if(!texId) return;
    const uintptr_t sharegroupKey = CurrentGLSharegroupKey();
    if(!sharegroupKey) return;
    std::lock_guard<std::mutex> lock(sharegroupExtraMutex);
    auto &sg = sharegroupExtraStates[sharegroupKey];
    auto &state = sg.tex2DStates[texId];
    const bool wasNpot = IsTex2DNpotWithoutMipmaps(state);
    if(level == 0) {
        if(state.width != width || state.height != height) {
            state.hasMipmaps = false;
        }
        state.width = width;
        state.height = height;
    } else if(level > 0 && width > 0 && height > 0) {
        state.hasMipmaps = true;
    }
    UpdateNpotNoMipmapCount(sg, wasNpot, IsTex2DNpotWithoutMipmaps(state));
}

void RecordTex2DMipmapsGenerated(GLenum target) {
    if(target != GL_TEXTURE_2D || !EAGLContext.currentContext) return;
    const GLuint texId = CurrentBoundTextureForTarget(GL_TEXTURE_2D);
    if(!texId) return;
    const uintptr_t sharegroupKey = CurrentGLSharegroupKey();
    if(!sharegroupKey) return;
    std::lock_guard<std::mutex> lock(sharegroupExtraMutex);
    auto &sg = sharegroupExtraStates[sharegroupKey];
    auto &state = sg.tex2DStates[texId];
    const bool wasNpot = IsTex2DNpotWithoutMipmaps(state);
    state.hasMipmaps = true;
    UpdateNpotNoMipmapCount(sg, wasNpot, IsTex2DNpotWithoutMipmaps(state));
}

void RecordTex2DFilterOrWrap(GLenum target, GLenum pname, GLenum value) {
    if(target != GL_TEXTURE_2D || !EAGLContext.currentContext) return;
    if(pname != GL_TEXTURE_MIN_FILTER &&
       pname != GL_TEXTURE_WRAP_S &&
       pname != GL_TEXTURE_WRAP_T) {
        return;
    }
    const GLuint texId = CurrentBoundTextureForTarget(GL_TEXTURE_2D);
    if(!texId) return;
    const uintptr_t sharegroupKey = CurrentGLSharegroupKey();
    if(!sharegroupKey) return;
    std::lock_guard<std::mutex> lock(sharegroupExtraMutex);
    auto &state = sharegroupExtraStates[sharegroupKey].tex2DStates[texId];
    if(pname == GL_TEXTURE_MIN_FILTER) state.minFilter = value;
    else if(pname == GL_TEXTURE_WRAP_S) state.wrapS = value;
    else if(pname == GL_TEXTURE_WRAP_T) state.wrapT = value;
}

bool QueryRecordedTex2DFilterOrWrap(GLenum target, GLenum pname,
                                    GLint &valueOut) {
    if(target != GL_TEXTURE_2D || !EAGLContext.currentContext) return false;
    if(pname != GL_TEXTURE_MIN_FILTER &&
       pname != GL_TEXTURE_WRAP_S &&
       pname != GL_TEXTURE_WRAP_T) {
        return false;
    }
    const GLuint texId = CurrentBoundTextureForTarget(GL_TEXTURE_2D);
    if(!texId) return false;
    const uintptr_t sharegroupKey = CurrentGLSharegroupKey();
    if(!sharegroupKey) return false;
    std::lock_guard<std::mutex> lock(sharegroupExtraMutex);
    auto it = sharegroupExtraStates.find(sharegroupKey);
    if(it == sharegroupExtraStates.end()) return false;
    auto texIt = it->second.tex2DStates.find(texId);
    if(texIt == it->second.tex2DStates.end() ||
       !texIt->second.npotOverridden) {
        return false;
    }
    if(pname == GL_TEXTURE_MIN_FILTER) {
        valueOut = static_cast<GLint>(texIt->second.minFilter);
    } else if(pname == GL_TEXTURE_WRAP_S) {
        valueOut = static_cast<GLint>(texIt->second.wrapS);
    } else {
        valueOut = static_cast<GLint>(texIt->second.wrapT);
    }
    return true;
}

void ApplyNpotTextureClampIfNeeded(GLenum target, bool checkCountOnly = false) {
    if(!FixTextureMinFilterEnabled() || target != GL_TEXTURE_2D ||
       !EAGLContext.currentContext) {
        return;
    }
    const uintptr_t sharegroupKey = CurrentGLSharegroupKey();
    if(!sharegroupKey) return;
    if(checkCountOnly) {
        std::lock_guard<std::mutex> lock(sharegroupExtraMutex);
        auto it = sharegroupExtraStates.find(sharegroupKey);
        if(it == sharegroupExtraStates.end() ||
           it->second.npotNoMipmapCount == 0) {
            return;
        }
    }
    const GLuint texId = CurrentBoundTextureForTarget(GL_TEXTURE_2D);
    if(!texId) return;
    bool needClamp = false;
    bool needRestore = false;
    GLenum targetMinFilter = GL_LINEAR;
    GLenum targetWrapS = GL_CLAMP_TO_EDGE;
    GLenum targetWrapT = GL_CLAMP_TO_EDGE;
    {
        std::lock_guard<std::mutex> lock(sharegroupExtraMutex);
        auto it = sharegroupExtraStates.find(sharegroupKey);
        if(it == sharegroupExtraStates.end()) return;
        auto texIt = it->second.tex2DStates.find(texId);
        if(texIt == it->second.tex2DStates.end()) return;
        Texture2DTrackState &state = texIt->second;
        if(IsTex2DNpotWithoutMipmaps(state)) {
            const GLenum clamped = RewriteTextureMinFilter(state.minFilter);
            if(clamped != state.minFilter ||
               state.wrapS != GL_CLAMP_TO_EDGE ||
               state.wrapT != GL_CLAMP_TO_EDGE) {
                needClamp = true;
                targetMinFilter = clamped;
                targetWrapS = GL_CLAMP_TO_EDGE;
                targetWrapT = GL_CLAMP_TO_EDGE;
                state.npotOverridden = true;
            }
        } else if(state.npotOverridden) {
            needRestore = true;
            targetMinFilter = state.minFilter;
            targetWrapS = state.wrapS;
            targetWrapT = state.wrapT;
            state.npotOverridden = false;
        }
    }
    if(needClamp || needRestore) {
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER,
            static_cast<GLint>(targetMinFilter));
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S,
            static_cast<GLint>(targetWrapS));
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T,
            static_cast<GLint>(targetWrapT));
    }
}

bool MaybeInterceptShadowCompareTexParameter(GLenum target, GLenum pname,
                                             GLint param) {
    if(pname != kGlTextureCompareModeExt &&
       pname != kGlTextureCompareFuncExt) {
        return false;
    }
    if(CurrentContextIsES1() || ContextSupportsShadowSamplers()) {
        return false;
    }
    const GLuint texId = CurrentBoundTextureForTarget(target);
    const uintptr_t sharegroupKey = CurrentGLSharegroupKey();
    if(texId && sharegroupKey) {
        std::lock_guard<std::mutex> lock(sharegroupExtraMutex);
        auto &state =
            sharegroupExtraStates[sharegroupKey].shadowCompareStates[texId];
        if(pname == kGlTextureCompareModeExt) {
            state.mode = static_cast<GLenum>(param);
        } else {
            state.func = static_cast<GLenum>(param);
        }
    }
    return true;
}

bool MaybeQueryShadowCompareTexParameter(GLenum target, GLenum pname,
                                         GLint &valueOut) {
    if(pname != kGlTextureCompareModeExt &&
       pname != kGlTextureCompareFuncExt) {
        return false;
    }
    if(CurrentContextIsES1() || ContextSupportsShadowSamplers()) {
        return false;
    }
    valueOut = (pname == kGlTextureCompareModeExt) ? GL_NONE : GL_LEQUAL;
    const GLuint texId = CurrentBoundTextureForTarget(target);
    const uintptr_t sharegroupKey = CurrentGLSharegroupKey();
    if(texId && sharegroupKey) {
        std::lock_guard<std::mutex> lock(sharegroupExtraMutex);
        auto sgIt = sharegroupExtraStates.find(sharegroupKey);
        if(sgIt != sharegroupExtraStates.end()) {
            auto texIt = sgIt->second.shadowCompareStates.find(texId);
            if(texIt != sgIt->second.shadowCompareStates.end()) {
                valueOut = (pname == kGlTextureCompareModeExt)
                    ? static_cast<GLint>(texIt->second.mode)
                    : static_cast<GLint>(texIt->second.func);
            }
        }
    }
    return true;
}

VertexArrayClientState &CurrentVertexArrayState(
        ClientArrayContextState &context) {
    return context.vertexArrays[context.currentVertexArray];
}

void SetCurrentVertexArray(GLuint vertexArray) {
    std::lock_guard<std::mutex> lock(clientArrayStateMutex);
    clientArrayStates[CurrentGLContextKey()].currentVertexArray = vertexArray;
}

void ForgetVertexArrayStates(GLsizei count, const GLuint *vertexArrays) {
    std::lock_guard<std::mutex> lock(clientArrayStateMutex);
    auto context = clientArrayStates.find(CurrentGLContextKey());
    if(context == clientArrayStates.end()) return;
    for(GLsizei i = 0; i < count; ++i) {
        const GLuint vertexArray = vertexArrays[i];
        if(!vertexArray) continue;
        context->second.vertexArrays.erase(vertexArray);
        if(context->second.currentVertexArray == vertexArray)
            context->second.currentVertexArray = 0;
    }
}

void SetVertexAttribArrayEnabled(GLuint index, bool enabled) {
    std::lock_guard<std::mutex> lock(clientArrayStateMutex);
    auto &context = clientArrayStates[CurrentGLContextKey()];
    auto &state = CurrentVertexArrayState(context);
    if(enabled) state.enabledVertexAttribs.insert(index);
    else state.enabledVertexAttribs.erase(index);
}

void SetVertexAttribDivisor(GLuint index, GLuint divisor) {
    std::lock_guard<std::mutex> lock(clientArrayStateMutex);
    auto &context = clientArrayStates[CurrentGLContextKey()];
    auto &state = CurrentVertexArrayState(context);
    if(divisor) state.vertexAttribDivisors[index] = divisor;
    else state.vertexAttribDivisors.erase(index);
    auto descriptor = state.vertexAttribs.find(index);
    if(descriptor != state.vertexAttribs.end())
        descriptor->second.divisor = divisor;
}

void SetClientStateEnabled(GLenum array, bool enabled) {
    std::lock_guard<std::mutex> lock(clientArrayStateMutex);
    auto &context = clientArrayStates[CurrentGLContextKey()];
    auto &state = CurrentVertexArrayState(context);
    switch(array) {
        case GL_VERTEX_ARRAY: state.vertexEnabled = enabled; break;
        case GL_COLOR_ARRAY: state.colorEnabled = enabled; break;
        case GL_TEXTURE_COORD_ARRAY:
            if(enabled) {
                state.enabledTexCoords.insert(context.clientActiveTexture);
            } else {
                state.enabledTexCoords.erase(context.clientActiveTexture);
            }
            break;
        case GL_NORMAL_ARRAY: state.normalEnabled = enabled; break;
#ifdef GL_POINT_SIZE_ARRAY_OES
        case GL_POINT_SIZE_ARRAY_OES: state.pointSizeEnabled = enabled; break;
#endif
#ifdef GL_MATRIX_INDEX_ARRAY_OES
        case GL_MATRIX_INDEX_ARRAY_OES:
            state.matrixIndexEnabled = enabled;
            break;
        case GL_WEIGHT_ARRAY_OES: state.weightEnabled = enabled; break;
#endif
        default: break;
    }
}

void SetClientActiveTexture(GLenum texture) {
    std::lock_guard<std::mutex> lock(clientArrayStateMutex);
    clientArrayStates[CurrentGLContextKey()].clientActiveTexture = texture;
}

void RememberVertexAttribPointer(const ClientArrayDescriptor *descriptor,
                                 GLuint index) {
    std::lock_guard<std::mutex> lock(clientArrayStateMutex);
    auto &context = clientArrayStates[CurrentGLContextKey()];
    auto &attributes = CurrentVertexArrayState(context).vertexAttribs;
    if(descriptor) {
        ClientArrayDescriptor saved = *descriptor;
        auto divisor = CurrentVertexArrayState(context).vertexAttribDivisors.find(
            index);
        if(divisor != CurrentVertexArrayState(context).vertexAttribDivisors.end())
            saved.divisor = divisor->second;
        attributes[index] = saved;
    }
    else attributes.erase(index);
}

void RememberClientPointer(const ClientArrayDescriptor *descriptor,
                           ClientArrayKind kind) {
    std::lock_guard<std::mutex> lock(clientArrayStateMutex);
    auto &context = clientArrayStates[CurrentGLContextKey()];
    auto &state = CurrentVertexArrayState(context);
    if(kind == ClientArrayKind::TexCoord) {
        const GLenum texture = context.clientActiveTexture;
        if(descriptor) {
            ClientArrayDescriptor saved = *descriptor;
            saved.index = texture;
            state.texCoords[texture] = saved;
        } else {
            state.texCoords.erase(texture);
        }
        return;
    }
    ClientArrayDescriptor *destination = nullptr;
    switch(kind) {
        case ClientArrayKind::Vertex: destination = &state.vertex; break;
        case ClientArrayKind::Color: destination = &state.color; break;
        case ClientArrayKind::TexCoord: return;
        case ClientArrayKind::Normal: destination = &state.normal; break;
        case ClientArrayKind::PointSize: destination = &state.pointSize; break;
        case ClientArrayKind::MatrixIndex:
            destination = &state.matrixIndex;
            break;
        case ClientArrayKind::Weight: destination = &state.weight; break;
        case ClientArrayKind::VertexAttrib: return;
    }
    *destination = descriptor ? *descriptor : ClientArrayDescriptor{};
}

bool GuestClientPointer(GLenum pname, uint32_t &guestPointer) {
    std::lock_guard<std::mutex> lock(clientArrayStateMutex);
    auto context = clientArrayStates.find(CurrentGLContextKey());
    if(context == clientArrayStates.end()) return false;
    auto vertexArray = context->second.vertexArrays.find(
        context->second.currentVertexArray);
    if(vertexArray == context->second.vertexArrays.end()) return false;

    const auto &state = vertexArray->second;
    const ClientArrayDescriptor *descriptor = nullptr;
    switch(pname) {
        case GL_VERTEX_ARRAY_POINTER: descriptor = &state.vertex; break;
        case GL_NORMAL_ARRAY_POINTER: descriptor = &state.normal; break;
        case GL_COLOR_ARRAY_POINTER: descriptor = &state.color; break;
        case GL_TEXTURE_COORD_ARRAY_POINTER: {
            auto value = state.texCoords.find(context->second.clientActiveTexture);
            if(value != state.texCoords.end()) descriptor = &value->second;
            break;
        }
#ifdef GL_POINT_SIZE_ARRAY_POINTER_OES
        case GL_POINT_SIZE_ARRAY_POINTER_OES:
            descriptor = &state.pointSize;
            break;
#endif
#ifdef GL_MATRIX_INDEX_ARRAY_POINTER_OES
        case GL_MATRIX_INDEX_ARRAY_POINTER_OES:
            descriptor = &state.matrixIndex;
            break;
        case GL_WEIGHT_ARRAY_POINTER_OES: descriptor = &state.weight; break;
#endif
        default: break;
    }
    if(!descriptor || !descriptor->valid) return false;
    guestPointer = descriptor->guestPointer;
    return true;
}

GLenum ClientPointerBufferBinding(GLenum pname) {
    switch(pname) {
        case GL_VERTEX_ARRAY_POINTER: return GL_VERTEX_ARRAY_BUFFER_BINDING;
        case GL_NORMAL_ARRAY_POINTER: return GL_NORMAL_ARRAY_BUFFER_BINDING;
        case GL_COLOR_ARRAY_POINTER: return GL_COLOR_ARRAY_BUFFER_BINDING;
        case GL_TEXTURE_COORD_ARRAY_POINTER:
            return GL_TEXTURE_COORD_ARRAY_BUFFER_BINDING;
#ifdef GL_POINT_SIZE_ARRAY_POINTER_OES
        case GL_POINT_SIZE_ARRAY_POINTER_OES:
            return GL_POINT_SIZE_ARRAY_BUFFER_BINDING_OES;
#endif
#ifdef GL_MATRIX_INDEX_ARRAY_POINTER_OES
        case GL_MATRIX_INDEX_ARRAY_POINTER_OES:
            return GL_MATRIX_INDEX_ARRAY_BUFFER_BINDING_OES;
        case GL_WEIGHT_ARRAY_POINTER_OES:
            return GL_WEIGHT_ARRAY_BUFFER_BINDING_OES;
#endif
        default: return 0;
    }
}

bool GuestVertexAttribPointer(GLuint index, uint32_t &guestPointer) {
    std::lock_guard<std::mutex> lock(clientArrayStateMutex);
    auto context = clientArrayStates.find(CurrentGLContextKey());
    if(context == clientArrayStates.end()) return false;
    auto vertexArray = context->second.vertexArrays.find(
        context->second.currentVertexArray);
    if(vertexArray == context->second.vertexArrays.end()) return false;
    auto attribute = vertexArray->second.vertexAttribs.find(index);
    if(attribute == vertexArray->second.vertexAttribs.end()) return false;
    guestPointer = attribute->second.guestPointer;
    return true;
}

std::vector<ClientArrayDescriptor> EnabledClientArrays() {
    std::vector<ClientArrayDescriptor> descriptors;
    std::lock_guard<std::mutex> lock(clientArrayStateMutex);
    auto context = clientArrayStates.find(CurrentGLContextKey());
    if(context == clientArrayStates.end()) return descriptors;
    auto vertexArray = context->second.vertexArrays.find(
        context->second.currentVertexArray);
    if(vertexArray == context->second.vertexArrays.end()) return descriptors;

    const auto &state = vertexArray->second;
    descriptors.reserve(state.enabledVertexAttribs.size() +
        state.enabledTexCoords.size() + 6);
    for(GLuint index : state.enabledVertexAttribs) {
        auto descriptor = state.vertexAttribs.find(index);
        if(descriptor != state.vertexAttribs.end() &&
           descriptor->second.valid) {
            descriptors.push_back(descriptor->second);
        }
    }
    if(state.vertexEnabled && state.vertex.valid)
        descriptors.push_back(state.vertex);
    if(state.colorEnabled && state.color.valid)
        descriptors.push_back(state.color);
    for(GLenum texture : state.enabledTexCoords) {
        auto descriptor = state.texCoords.find(texture);
        if(descriptor != state.texCoords.end() &&
                descriptor->second.valid) {
            descriptors.push_back(descriptor->second);
        }
    }
    if(state.normalEnabled && state.normal.valid)
        descriptors.push_back(state.normal);
    if(state.pointSizeEnabled && state.pointSize.valid)
        descriptors.push_back(state.pointSize);
    if(state.matrixIndexEnabled && state.matrixIndex.valid)
        descriptors.push_back(state.matrixIndex);
    if(state.weightEnabled && state.weight.valid)
        descriptors.push_back(state.weight);
    return descriptors;
}

size_t ClientArrayScalarSize(GLenum type) {
    switch(type) {
        case GL_BYTE:
        case GL_UNSIGNED_BYTE: return 1;
        case GL_SHORT:
        case GL_UNSIGNED_SHORT: return 2;
        case GL_INT:
        case GL_UNSIGNED_INT:
        case GL_FIXED:
        case GL_FLOAT: return 4;
        case kGlHalfFloat:
        case kGlHalfFloatOes: return 2;
        default: return 0;
    }
}

bool VertexAttribIndexValid(GLuint index) {
    GLint maximum = 0;
    glGetIntegerv(GL_MAX_VERTEX_ATTRIBS, &maximum);
    return maximum > 0 && index < static_cast<GLuint>(maximum);
}

bool ClientMemoryPointerAllowed(GLint arrayBufferBinding,
                                uint32_t guestPointer) {
    if(arrayBufferBinding || !guestPointer) return true;
    const uintptr_t contextKey = CurrentGLContextKey();
    std::lock_guard<std::mutex> lock(clientArrayStateMutex);
    auto context = clientArrayStates.find(contextKey);
    return context == clientArrayStates.end() ||
        context->second.currentVertexArray == 0;
}

bool VertexAttribDescriptorValid(GLuint index, GLint size, GLenum type,
                                 GLsizei stride, bool integer) {
    if(!VertexAttribIndexValid(index) || size < 1 || size > 4 || stride < 0)
        return false;
    if(integer) {
        return type == GL_BYTE || type == GL_UNSIGNED_BYTE ||
            type == GL_SHORT || type == GL_UNSIGNED_SHORT ||
            type == GL_INT || type == GL_UNSIGNED_INT;
    }
#ifdef GL_INT_2_10_10_10_REV
    if(type == GL_INT_2_10_10_10_REV ||
       type == GL_UNSIGNED_INT_2_10_10_10_REV) return size == 4;
#endif
    return type == GL_BYTE || type == GL_UNSIGNED_BYTE ||
        type == GL_SHORT || type == GL_UNSIGNED_SHORT ||
        type == GL_INT || type == GL_UNSIGNED_INT ||
        type == GL_FIXED || type == GL_FLOAT ||
        type == kGlHalfFloat || type == kGlHalfFloatOes;
}

bool FixedClientDescriptorValid(ClientArrayKind kind, GLint size,
                                GLenum type, GLsizei stride) {
    if(stride < 0) return false;
    switch(kind) {
        case ClientArrayKind::Vertex:
        case ClientArrayKind::TexCoord:
            return size >= 2 && size <= 4 &&
                (type == GL_BYTE || type == GL_SHORT || type == GL_FIXED ||
                 type == GL_FLOAT);
        case ClientArrayKind::Color:
            return size == 4 &&
                (type == GL_UNSIGNED_BYTE || type == GL_FIXED ||
                 type == GL_FLOAT);
        case ClientArrayKind::Normal:
            return size == 3 &&
                (type == GL_BYTE || type == GL_SHORT || type == GL_FIXED ||
                 type == GL_FLOAT);
        case ClientArrayKind::PointSize:
            return size == 1 && (type == GL_FIXED || type == GL_FLOAT);
        case ClientArrayKind::MatrixIndex: {
            GLint maximum = 0;
            glGetIntegerv(GL_MAX_VERTEX_UNITS_OES, &maximum);
            return size >= 1 && size <= maximum && type == GL_UNSIGNED_BYTE;
        }
        case ClientArrayKind::Weight: {
            GLint maximum = 0;
            glGetIntegerv(GL_MAX_VERTEX_UNITS_OES, &maximum);
            return size >= 1 && size <= maximum &&
                (type == GL_FIXED || type == GL_FLOAT);
        }
        case ClientArrayKind::VertexAttrib:
            return false;
    }
}

bool ClientArrayByteCount(const ClientArrayDescriptor &descriptor,
                          size_t maximumIndex, size_t &byteCount) {
    size_t elementSize = 0;
#ifdef GL_INT_2_10_10_10_REV
    if(descriptor.type == GL_INT_2_10_10_10_REV ||
       descriptor.type == GL_UNSIGNED_INT_2_10_10_10_REV) {
        if(descriptor.size != 4) {
            SetBridgeError(GL_INVALID_VALUE);
            return false;
        }
        elementSize = 4;
    }
#endif
    const size_t scalarSize = ClientArrayScalarSize(descriptor.type);
    const bool widePaletteArray =
        descriptor.kind == ClientArrayKind::MatrixIndex ||
        descriptor.kind == ClientArrayKind::Weight;
    if((!scalarSize && !elementSize) || descriptor.size <= 0 ||
       (!widePaletteArray && descriptor.size > 4) || descriptor.stride < 0) {
        SetBridgeError(!scalarSize ? GL_INVALID_ENUM : GL_INVALID_VALUE);
        return false;
    }

    if(!elementSize &&
       !CheckedByteCount(static_cast<size_t>(descriptor.size), scalarSize,
                         elementSize)) {
        SetBridgeError(GL_INVALID_VALUE);
        return false;
    }
    const size_t stride = descriptor.stride
        ? static_cast<size_t>(descriptor.stride) : elementSize;
    if(maximumIndex > (kMaximumTransfer - elementSize) / stride) {
        SetBridgeError(GL_INVALID_VALUE);
        return false;
    }
    byteCount = maximumIndex * stride + elementSize;
    return true;
}

struct GLProfileSample {
    uint64_t nativeTicks = 0;
    uint64_t stagingSetupTicks = 0;
    uint64_t stagingCopyTicks = 0;
    uint64_t stagingGLStateTicks = 0;
    uint64_t stagingBytes = 0;
    uint64_t stagingCopiedBytes = 0;
    uint32_t stagingArrays = 0;
    uint32_t stagingZeroCopyArrays = 0;
    bool nativeRecorded = false;
    bool stagingRecorded = false;
};

constexpr uint32_t kProfileOpcodeCount = 512;
std::atomic<uint64_t> profileOpObjects[kProfileOpcodeCount];

struct ProfileOpTiming {
    uint64_t calls = 0;
    uint64_t totalTicks = 0;
    uint64_t nativeCalls = 0;
    uint64_t nativeDriverTicks = 0;
};
struct ProfileOpTimingAtomic {
    std::atomic<uint64_t> calls{0};
    std::atomic<uint64_t> totalTicks{0};
    std::atomic<uint64_t> nativeCalls{0};
    std::atomic<uint64_t> nativeDriverTicks{0};
};
struct ProfileStagingTotals {
    uint64_t draws = 0;
    uint64_t arrays = 0;
    uint64_t zeroCopyArrays = 0;
    uint64_t bytes = 0;
    uint64_t copiedBytes = 0;
    uint64_t setupTicks = 0;
    uint64_t copyTicks = 0;
    uint64_t glStateTicks = 0;
};
struct ProfileStagingTotalsAtomic {
    std::atomic<uint64_t> draws{0};
    std::atomic<uint64_t> arrays{0};
    std::atomic<uint64_t> zeroCopyArrays{0};
    std::atomic<uint64_t> bytes{0};
    std::atomic<uint64_t> copiedBytes{0};
    std::atomic<uint64_t> setupTicks{0};
    std::atomic<uint64_t> copyTicks{0};
    std::atomic<uint64_t> glStateTicks{0};
};
ProfileOpTimingAtomic profileOpTiming[kProfileOpcodeCount];
ProfileStagingTotalsAtomic profileStagingTotals;

// Shared-context program attribute cache invalidation tracking (e902ed7).
struct ActiveProgramAttributeQuery {
    uintptr_t sharegroupKey = 0;
    GLuint program = 0;
    bool invalidated = false;
    ActiveProgramAttributeQuery *prev = nullptr;
    ActiveProgramAttributeQuery *next = nullptr;
};
std::mutex programAttributeMutex;
ActiveProgramAttributeQuery *activeProgramAttributeQueriesHead = nullptr;

void ForgetProgramAttributes(GLuint program) {
    const uintptr_t sharegroupKey = CurrentGLSharegroupKey();
    std::lock_guard<std::mutex> lock(programAttributeMutex);
    for(ActiveProgramAttributeQuery *query = activeProgramAttributeQueriesHead;
        query; query = query->next) {
        if(query->sharegroupKey == sharegroupKey && query->program == program) {
            query->invalidated = true;
        }
    }
}

#define LC32_GL_TIME_NATIVE(stmt) do { \
    if(__builtin_expect(profileSample != nullptr, 0)) { \
        const uint64_t _glNatStart = mach_absolute_time(); \
        stmt; \
        const uint64_t _glNatEnd = mach_absolute_time(); \
        profileSample->nativeTicks += _glNatEnd - _glNatStart; \
        profileSample->nativeRecorded = true; \
    } else { \
        stmt; \
    } \
} while(0)

struct StagedClientArray {
    ClientArrayDescriptor descriptor;
    const void *directPointer = nullptr;
    size_t byteCount = 0;
    std::vector<uint8_t> bytes;
};

bool StageClientArrays(size_t maximumIndex, size_t instanceCount,
                       std::vector<StagedClientArray> &staged,
                       GLProfileSample *profileSample = nullptr) {
    const uint64_t t0 = profileSample ? mach_absolute_time() : 0;
    std::vector<ClientArrayDescriptor> descriptors = EnabledClientArrays();
    staged.clear();
    staged.reserve(descriptors.size());
    const uint64_t t1 = profileSample ? mach_absolute_time() : 0;
    if(profileSample) {
        profileSample->stagingSetupTicks += t1 - t0;
    }
    const bool allowZeroCopy = GLZeroCopyClientArraysEnabled();
    uint32_t zeroCopyCount = 0;
    uint64_t totalBytes = 0;
    uint64_t copiedBytes = 0;
    for(const ClientArrayDescriptor &descriptor : descriptors) {
        const size_t descriptorMaximum =
            descriptor.kind == ClientArrayKind::VertexAttrib &&
                    descriptor.divisor
                ? (instanceCount ? (instanceCount - 1) / descriptor.divisor : 0)
                : maximumIndex;
        size_t byteCount;
        if(!ClientArrayByteCount(descriptor, descriptorMaximum, byteCount))
            return false;
        StagedClientArray entry;
        entry.descriptor = descriptor;
        entry.byteCount = byteCount;
        if(allowZeroCopy && byteCount) {
            if(const char *span = ContiguousGuestReadSpan(
                   descriptor.guestPointer, byteCount)) {
                entry.directPointer = span;
                ++zeroCopyCount;
            }
        }
        if(!entry.directPointer) {
            if(!ReadGuestBytes(descriptor.guestPointer, byteCount,
                               entry.bytes)) {
                return false;
            }
            copiedBytes += byteCount;
        }
        totalBytes += byteCount;
        staged.push_back(std::move(entry));
    }

    if(staged.empty()) return true;

    const uint64_t t2 = profileSample ? mach_absolute_time() : 0;
    GLint savedBinding = 0;
    GLint savedClientActiveTexture = GL_TEXTURE0;
    bool changedClientActiveTexture = false;
    glGetIntegerv(GL_ARRAY_BUFFER_BINDING, &savedBinding);
    glBindBuffer(GL_ARRAY_BUFFER, 0);
    for(const StagedClientArray &array : staged) {
        const ClientArrayDescriptor &descriptor = array.descriptor;
        const GLvoid *pointer = array.directPointer
            ? array.directPointer
            : array.bytes.data();
        switch(descriptor.kind) {
            case ClientArrayKind::VertexAttrib:
                if(descriptor.integer) {
                    glVertexAttribIPointer(descriptor.index, descriptor.size,
                        descriptor.type, descriptor.stride, pointer);
                } else {
                    glVertexAttribPointer(descriptor.index, descriptor.size,
                        TranslateHalfFloatTypeForCurrentContext(
                            descriptor.type),
                        descriptor.normalized, descriptor.stride, pointer);
                }
                break;
            case ClientArrayKind::Vertex:
                glVertexPointer(descriptor.size, descriptor.type,
                    descriptor.stride, pointer);
                break;
            case ClientArrayKind::Color:
                glColorPointer(descriptor.size, descriptor.type,
                    descriptor.stride, pointer);
                break;
            case ClientArrayKind::TexCoord:
                if(!changedClientActiveTexture) {
                    glGetIntegerv(GL_CLIENT_ACTIVE_TEXTURE,
                                  &savedClientActiveTexture);
                    changedClientActiveTexture = true;
                }
                glClientActiveTexture(descriptor.index);
                glTexCoordPointer(descriptor.size, descriptor.type,
                    descriptor.stride, pointer);
                break;
            case ClientArrayKind::Normal:
                glNormalPointer(descriptor.type, descriptor.stride, pointer);
                break;
            case ClientArrayKind::PointSize:
                glPointSizePointerOES(descriptor.type, descriptor.stride,
                    pointer);
                break;
            case ClientArrayKind::MatrixIndex:
                glMatrixIndexPointerOES(descriptor.size, descriptor.type,
                    descriptor.stride, pointer);
                break;
            case ClientArrayKind::Weight:
                glWeightPointerOES(descriptor.size, descriptor.type,
                    descriptor.stride, pointer);
                break;
        }
    }
    if(changedClientActiveTexture)
        glClientActiveTexture(savedClientActiveTexture);
    glBindBuffer(GL_ARRAY_BUFFER, static_cast<GLuint>(savedBinding));
    if(profileSample) {
        const uint64_t t3 = mach_absolute_time();
        profileSample->stagingCopyTicks += t2 - t1;
        profileSample->stagingGLStateTicks += t3 - t2;
        profileSample->stagingBytes += totalBytes;
        profileSample->stagingCopiedBytes += copiedBytes;
        profileSample->stagingArrays += static_cast<uint32_t>(staged.size());
        profileSample->stagingZeroCopyArrays += zeroCopyCount;
        profileSample->stagingRecorded = true;
    }
    return true;
}

bool StageClientArrays(size_t maximumIndex,
                       std::vector<StagedClientArray> &staged,
                       GLProfileSample *profileSample = nullptr) {
    return StageClientArrays(maximumIndex, 1, staged, profileSample);
}

bool MaximumIndexFromBytes(GLenum type, const uint8_t *data, size_t byteCount,
                           size_t &maximumIndex, bool &hasIndex) {
    maximumIndex = 0;
    hasIndex = false;
    const size_t elementSize = IndexElementSize(type);
    if(!elementSize || byteCount % elementSize) return false;
    bool restartEnabled = false;
#ifdef GL_PRIMITIVE_RESTART_FIXED_INDEX
    restartEnabled = CurrentContextIsES3() &&
        glIsEnabled(GL_PRIMITIVE_RESTART_FIXED_INDEX);
#endif
    const uint32_t restartIndex = elementSize == 1 ? UINT8_MAX :
        elementSize == 2 ? UINT16_MAX : UINT32_MAX;
    for(size_t offset = 0; offset < byteCount; offset += elementSize) {
        uint32_t index = 0;
        memcpy(&index, data + offset, elementSize);
        if(restartEnabled && index == restartIndex) continue;
        hasIndex = true;
        maximumIndex = std::max(maximumIndex, static_cast<size_t>(index));
    }
    return true;
}

bool MaximumIndex(GLenum type, const std::vector<uint8_t> &indices,
                  size_t &maximumIndex, bool &hasIndex) {
    return MaximumIndexFromBytes(type, indices.data(), indices.size(),
        maximumIndex, hasIndex);
}

bool ReadCount(int32_t signedCount, size_t multiplier, size_t &count) {
    if(signedCount < 0 || multiplier == 0 ||
       static_cast<size_t>(signedCount) >
           kMaximumTransfer / multiplier) {
        SetBridgeError(GL_INVALID_VALUE);
        return false;
    }
    count = static_cast<size_t>(signedCount) * multiplier;
    return true;
}

template<typename T, typename Function>
uint32_t DispatchInputArray(const LC32OpenGLESCall &call,
                            size_t multiplier, Function function) {
    if(!RequireSlots(call, 3)) return 0;
    size_t count;
    if(!ReadCount(SlotI32(call, 1), multiplier, count)) return 0;
    std::vector<T> values;
    if(!ReadGuestArray(SlotU32(call, 2), count, values)) return 0;
    function(SlotI32(call, 0), SlotI32(call, 1), values.data());
    return 0;
}

template<typename T, typename Function>
uint32_t DispatchStateGetter(const LC32OpenGLESCall &call,
                             Function function) {
    if(!RequireSlots(call, 2)) return 0;
    GLenum pname = SlotU32(call, 0);
    const size_t count = StateElementCount(pname);
    if(count == std::numeric_limits<size_t>::max()) {
        SetBridgeError(GL_INVALID_ENUM);
        return 0;
    }
    std::vector<T> values(std::max<size_t>(count, 1));
    function(pname, values.data());
    WriteGuestArray(SlotU32(call, 1), values.data(), count);
    return 0;
}

template<typename Function>
uint32_t DispatchObjectInputArray(const LC32OpenGLESCall &call,
                                  Function function) {
    if(!RequireSlots(call, 2)) return 0;
    int32_t signedCount = SlotI32(call, 0);
    size_t count;
    if(!ReadCount(signedCount, 1, count)) return 0;
    std::vector<GLuint> values;
    if(!ReadGuestArray(SlotU32(call, 1), count, values)) return 0;
    function(signedCount, values.data());
    return 0;
}

template<typename Function>
uint32_t DispatchObjectOutputArray(const LC32OpenGLESCall &call,
                                   Function function) {
    if(!RequireSlots(call, 2)) return 0;
    int32_t signedCount = SlotI32(call, 0);
    size_t count;
    if(!ReadCount(signedCount, 1, count)) return 0;
    std::vector<GLuint> values(count);
    function(signedCount, values.data());
    WriteGuestArray(SlotU32(call, 1), values.data(), count);
    return 0;
}

uint32_t DispatchInfoLog(const LC32OpenGLESCall &call, bool shader) {
    if(!RequireSlots(call, 4)) return 0;
    const GLuint object = SlotU32(call, 0);
    const int32_t signedSize = SlotI32(call, 1);
    if(signedSize < 0 || static_cast<size_t>(signedSize) > kMaximumTransfer ||
       (signedSize && !SlotU32(call, 3))) {
        SetBridgeError(GL_INVALID_VALUE);
        return 0;
    }
    std::vector<GLchar> log(static_cast<size_t>(signedSize), 0);
    GLsizei length = 0;
    GLchar *logPointer = signedSize ? log.data() : nullptr;
    if(shader) {
        glGetShaderInfoLog(object, signedSize, &length, logPointer);
    } else {
        glGetProgramInfoLog(object, signedSize, &length, logPointer);
    }
    if(SlotU32(call, 2)) {
        WriteGuestArray(SlotU32(call, 2), &length, 1);
    }
    if(signedSize) {
        const size_t written = std::min(static_cast<size_t>(signedSize),
            length >= 0 ? static_cast<size_t>(length) + 1 : size_t{0});
        WriteGuestArray(SlotU32(call, 3), log.data(), written);
    }
    return 0;
}

bool ReadGuestGLString(int32_t length, uint32_t guestAddress,
                       std::vector<GLchar> &storage,
                       const GLchar *&string) {
    string = nullptr;
    if(length < 0) {
        SetBridgeError(GL_INVALID_VALUE);
        return false;
    }
    if(!guestAddress) return true;
    if(length == 0) {
        std::string value;
        if(!ReadGuestCString(guestAddress, value)) return false;
        storage.assign(value.begin(), value.end());
        storage.push_back('\0');
        string = storage.data();
        return true;
    }
    if(static_cast<size_t>(length) > kMaximumString) {
        SetBridgeError(GL_INVALID_VALUE);
        return false;
    }
    storage.assign(static_cast<size_t>(length) + 1, 0);
    if(length && Dynarmic_mem_1read(guestAddress, static_cast<size_t>(length),
            storage.data()) != 0) {
        SetBridgeError(GL_INVALID_OPERATION);
        return false;
    }
    string = storage.data();
    return true;
}

template<typename Function>
uint32_t DispatchOutputString(const LC32OpenGLESCall &call,
                              size_t sizeSlot, size_t lengthSlot,
                              size_t stringSlot, Function function) {
    const int32_t signedSize = SlotI32(call, sizeSlot);
    if(signedSize < 0 || static_cast<size_t>(signedSize) > kMaximumString ||
       (signedSize && !SlotU32(call, stringSlot))) {
        SetBridgeError(GL_INVALID_VALUE);
        return 0;
    }
    std::vector<GLchar> output(static_cast<size_t>(signedSize), 0);
    GLsizei length = 0;
    function(signedSize, &length,
        signedSize ? output.data() : nullptr);
    if(SlotU32(call, lengthSlot) &&
       !WriteGuestArray(SlotU32(call, lengthSlot), &length, 1)) return 0;
    if(signedSize) {
        const size_t written = std::min(static_cast<size_t>(signedSize),
            length >= 0 ? static_cast<size_t>(length) + 1 : size_t{0});
        WriteGuestArray(SlotU32(call, stringSlot), output.data(), written);
    }
    return 0;
}

template<typename T, typename Function>
uint32_t DispatchProgramUniformArray(const LC32OpenGLESCall &call,
                                     size_t width, Function function) {
    if(!RequireSlots(call, 4)) return 0;
    size_t elementCount;
    if(!ReadCount(SlotI32(call, 2), width, elementCount)) return 0;
    std::vector<T> values;
    if(!ReadGuestArray(SlotU32(call, 3), elementCount, values)) return 0;
    function(SlotU32(call, 0), SlotI32(call, 1), SlotI32(call, 2),
        values.data());
    return 0;
}

uint32_t DispatchMapBuffer(const LC32OpenGLESCall &call, bool range) {
    if(!RequireSlots(call, range ? 5 : 4)) return 0;
    const GLenum target = SlotU32(call, 0);
    const int32_t signedLength = SlotI32(call, range ? 2 : 3);
    const uint32_t guestPointer = SlotU32(call, range ? 4 : 2);
    if(signedLength < 0 ||
       static_cast<size_t>(signedLength) > kMaximumTransfer ||
       (guestPointer && !GuestRangeValid(guestPointer,
            static_cast<size_t>(signedLength)))) {
        SetBridgeError(GL_INVALID_VALUE);
        return 0;
    }
    if(range && signedLength == 0) {
        SetBridgeError(GL_INVALID_OPERATION);
        return 0;
    }

    GLuint buffer = 0;
    if(!BoundBuffer(target, buffer)) {
        if(!range) {
            (void)glMapBufferOES(target, SlotU32(call, 1));
            return 0;
        }
        SetBridgeError(BufferBindingPname(target)
            ? GL_INVALID_OPERATION : GL_INVALID_ENUM);
        return 0;
    }
    const uintptr_t sharegroupKey = CurrentGLSharegroupKey();
    std::unique_lock<std::mutex> lock(mappedBufferMutex);
    if(FindMappedBufferLocked(sharegroupKey, target, buffer) !=
            mappedBuffers.end()) {
        SetBridgeError(GL_INVALID_OPERATION);
        return 0;
    }

    GLvoid *nativePointer = nullptr;
    bool writable = false;
    bool readable = false;
    bool flushExplicit = false;
    if(range) {
        const int32_t offset = SlotI32(call, 1);
        const GLbitfield access = SlotU32(call, 3);
        if(offset < 0) {
            SetBridgeError(GL_INVALID_VALUE);
            return 0;
        }

        constexpr GLbitfield knownAccess = GL_MAP_READ_BIT_EXT |
            GL_MAP_WRITE_BIT_EXT | GL_MAP_INVALIDATE_RANGE_BIT_EXT |
            GL_MAP_INVALIDATE_BUFFER_BIT_EXT |
            GL_MAP_FLUSH_EXPLICIT_BIT_EXT |
            GL_MAP_UNSYNCHRONIZED_BIT_EXT;
        const bool reads = (access & GL_MAP_READ_BIT_EXT) != 0;
        const bool writes = (access & GL_MAP_WRITE_BIT_EXT) != 0;
        const bool invalidates = (access &
            (GL_MAP_INVALIDATE_RANGE_BIT_EXT |
             GL_MAP_INVALIDATE_BUFFER_BIT_EXT)) != 0;
        const bool validAccess = !(access & ~knownAccess) &&
            (reads || writes) &&
            !(reads && (invalidates ||
                (access & GL_MAP_UNSYNCHRONIZED_BIT_EXT))) &&
            !((access & GL_MAP_FLUSH_EXPLICIT_BIT_EXT) && !writes);

        GLint nativeLength = 0;
        glGetBufferParameteriv(target, GL_BUFFER_SIZE, &nativeLength);
        const size_t length = static_cast<size_t>(signedLength);
        const bool rangeInBounds = nativeLength >= 0 &&
            static_cast<size_t>(offset) <=
                static_cast<size_t>(nativeLength) &&
            length <= static_cast<size_t>(nativeLength) -
                static_cast<size_t>(offset);
        if(guestPointer && validAccess && writes && !reads &&
           (!invalidates || (access & GL_MAP_INVALIDATE_BUFFER_BIT_EXT)) &&
           rangeInBounds) {
            GLvoid *snapshot = glMapBufferRangeEXT(target, offset,
                signedLength, GL_MAP_READ_BIT_EXT);
            if(snapshot) {
                const bool copied = WriteGuestBytes(guestPointer, snapshot,
                    length);
                const GLboolean unmapped = glUnmapBufferOES(target);
                if(!copied) return 0;
                if(unmapped == GL_FALSE) {
                    SetBridgeError(GL_INVALID_OPERATION);
                    return 0;
                }
            } else if(!invalidates) {
                return 0;
            } else {
                (void)glGetError();
            }
        }
        nativePointer = glMapBufferRangeEXT(target, offset, signedLength,
            access);
        writable = writes;
        readable = reads;
        flushExplicit = (access & GL_MAP_FLUSH_EXPLICIT_BIT_EXT) != 0;
    } else {
        GLint nativeLength = 0;
        glGetBufferParameteriv(target, GL_BUFFER_SIZE, &nativeLength);
        if(nativeLength != signedLength) {
            SetBridgeError(GL_INVALID_OPERATION);
            return 0;
        }
        const GLenum access = SlotU32(call, 1);
        bool uploadWithSubDataOnUnmap = false;
        if(guestPointer && signedLength > 0 &&
           access == GL_WRITE_ONLY_OES) {
            bool snapshotted = false;
            if(!CurrentContextIsES1()) {
                PreservePendingGLErrors();
                GLvoid *snapshot = glMapBufferRangeEXT(target, 0,
                    signedLength, GL_MAP_READ_BIT_EXT);
                if(snapshot) {
                    const bool copied = WriteGuestBytes(guestPointer, snapshot,
                        static_cast<size_t>(signedLength));
                    const GLboolean unmapped = glUnmapBufferOES(target);
                    if(!copied) return 0;
                    if(unmapped == GL_FALSE) {
                        SetBridgeError(GL_INVALID_OPERATION);
                        return 0;
                    }
                    snapshotted = true;
                } else {
                    (void)glGetError();
                }
            }
            if(!snapshotted) {
                std::vector<uint8_t> zeros(static_cast<size_t>(signedLength), 0);
                if(!WriteGuestBytes(guestPointer, zeros.data(), zeros.size())) {
                    return 0;
                }
            }
        }
        if(access == GL_WRITE_ONLY_OES) {
            uploadWithSubDataOnUnmap = true;
            writable = true;
        } else {
            nativePointer = glMapBufferOES(target, access);
            writable = access == GL_WRITE_ONLY_OES;
            if(!nativePointer && access == GL_WRITE_ONLY_OES) {
                (void)glGetError();
                uploadWithSubDataOnUnmap = true;
            }
        }
        if(!nativePointer && !uploadWithSubDataOnUnmap) return 0;

        if(!guestPointer) {
            if(nativePointer) glUnmapBufferOES(target);
            SetBridgeError(signedLength > 0 ? GL_OUT_OF_MEMORY
                                            : GL_INVALID_OPERATION);
            return 0;
        }

        try {
            mappedBuffers.push_back({sharegroupKey, target, buffer, nativePointer,
                guestPointer, static_cast<size_t>(signedLength), writable,
                flushExplicit, uploadWithSubDataOnUnmap});
        } catch(const std::bad_alloc &) {
            if(nativePointer) glUnmapBufferOES(target);
            SetBridgeError(GL_OUT_OF_MEMORY);
            return 0;
        }
        return 1;
    }
    if(!nativePointer) return 0;

    if(!guestPointer) {
        glUnmapBufferOES(target);
        SetBridgeError(signedLength > 0 ? GL_OUT_OF_MEMORY
                                        : GL_INVALID_OPERATION);
        return 0;
    }

    if(readable && !WriteGuestBytes(guestPointer, nativePointer,
            static_cast<size_t>(signedLength))) {
        glUnmapBufferOES(target);
        return 0;
    }

    try {
        mappedBuffers.push_back({sharegroupKey, target, buffer, nativePointer,
            guestPointer, static_cast<size_t>(signedLength), writable,
            flushExplicit});
    } catch(const std::bad_alloc &) {
        glUnmapBufferOES(target);
        SetBridgeError(GL_OUT_OF_MEMORY);
        return 0;
    }
    return 1;
}

uint32_t DispatchActiveInfo(const LC32OpenGLESCall &call, bool uniform) {
    if(!RequireSlots(call, 7)) return 0;
    const int32_t signedSize = SlotI32(call, 2);
    if(signedSize < 0 || static_cast<size_t>(signedSize) > kMaximumString ||
       (signedSize && !SlotU32(call, 6))) {
        SetBridgeError(GL_INVALID_VALUE);
        return 0;
    }

    std::vector<GLchar> name(static_cast<size_t>(signedSize), 0);
    GLsizei length = 0;
    GLint size = 0;
    GLenum type = 0;
    if(uniform) {
        glGetActiveUniform(SlotU32(call, 0), SlotU32(call, 1), signedSize,
            &length, &size, &type, signedSize ? name.data() : nullptr);
    } else {
        glGetActiveAttrib(SlotU32(call, 0), SlotU32(call, 1), signedSize,
            &length, &size, &type, signedSize ? name.data() : nullptr);
    }
    if(SlotU32(call, 3) &&
       !WriteGuestArray(SlotU32(call, 3), &length, 1)) return 0;
    if(SlotU32(call, 4) &&
       !WriteGuestArray(SlotU32(call, 4), &size, 1)) return 0;
    if(SlotU32(call, 5) &&
       !WriteGuestArray(SlotU32(call, 5), &type, 1)) return 0;
    if(signedSize) {
        const size_t written = std::min(static_cast<size_t>(signedSize),
            length >= 0 ? static_cast<size_t>(length) + 1 : size_t{0});
        WriteGuestArray(SlotU32(call, 6), name.data(), written);
    }
    return 0;
}

size_t UniformTypeElementCount(GLenum type) {
    switch(type) {
        case GL_FLOAT:
        case GL_INT:
        case GL_UNSIGNED_INT:
        case GL_BOOL:
        case GL_SAMPLER_2D:
        case GL_SAMPLER_CUBE:
#ifdef GL_SAMPLER_3D
        case GL_SAMPLER_3D:
        case GL_SAMPLER_2D_ARRAY:
        case GL_SAMPLER_2D_SHADOW:
        case GL_SAMPLER_2D_ARRAY_SHADOW:
        case GL_SAMPLER_CUBE_SHADOW:
        case GL_INT_SAMPLER_2D:
        case GL_INT_SAMPLER_3D:
        case GL_INT_SAMPLER_CUBE:
        case GL_INT_SAMPLER_2D_ARRAY:
        case GL_UNSIGNED_INT_SAMPLER_2D:
        case GL_UNSIGNED_INT_SAMPLER_3D:
        case GL_UNSIGNED_INT_SAMPLER_CUBE:
        case GL_UNSIGNED_INT_SAMPLER_2D_ARRAY:
#endif
            return 1;
        case GL_FLOAT_VEC2:
        case GL_INT_VEC2:
        case GL_UNSIGNED_INT_VEC2:
        case GL_BOOL_VEC2:
            return 2;
        case GL_FLOAT_VEC3:
        case GL_INT_VEC3:
        case GL_UNSIGNED_INT_VEC3:
        case GL_BOOL_VEC3:
            return 3;
        case GL_FLOAT_VEC4:
        case GL_INT_VEC4:
        case GL_UNSIGNED_INT_VEC4:
        case GL_BOOL_VEC4:
        case GL_FLOAT_MAT2:
            return 4;
        case GL_FLOAT_MAT3:
            return 9;
        case GL_FLOAT_MAT4:
            return 16;
#ifdef GL_FLOAT_MAT2x3
        case GL_FLOAT_MAT2x3:
        case GL_FLOAT_MAT3x2:
            return 6;
        case GL_FLOAT_MAT2x4:
        case GL_FLOAT_MAT4x2:
            return 8;
        case GL_FLOAT_MAT3x4:
        case GL_FLOAT_MAT4x3:
            return 12;
#endif
        default:
            return 0;
    }
}

size_t UniformElementCount(GLuint program, GLint location) {
    GLint activeCount = 0;
    GLint maximumNameLength = 0;
    glGetProgramiv(program, GL_ACTIVE_UNIFORMS, &activeCount);
    glGetProgramiv(program, GL_ACTIVE_UNIFORM_MAX_LENGTH, &maximumNameLength);
    if(activeCount < 0 || activeCount > 4096 || maximumNameLength <= 0 ||
       static_cast<size_t>(maximumNameLength) > kMaximumString) return 0;

    std::vector<GLchar> name(static_cast<size_t>(maximumNameLength));
    for(GLuint index = 0; index < static_cast<GLuint>(activeCount); ++index) {
        GLsizei nameLength = 0;
        GLint arraySize = 0;
        GLenum type = 0;
        glGetActiveUniform(program, index, maximumNameLength, &nameLength,
            &arraySize, &type, name.data());
        const size_t elementCount = UniformTypeElementCount(type);
        if(!elementCount || nameLength <= 0 || arraySize <= 0 ||
           arraySize > 4096) continue;

        std::string baseName(name.data(), static_cast<size_t>(nameLength));
        const size_t suffix = baseName.rfind("[0]");
        if(arraySize == 1 || suffix == std::string::npos) {
            if(glGetUniformLocation(program, baseName.c_str()) == location)
                return elementCount;
            continue;
        }

        const std::string prefix = baseName.substr(0, suffix);
        const std::string tail = baseName.substr(suffix + 3);
        for(GLint element = 0; element < arraySize; ++element) {
            std::string elementName = prefix + "[" +
                std::to_string(element) + "]" + tail;
            if(glGetUniformLocation(program, elementName.c_str()) == location)
                return elementCount;
        }
    }
    return 0;
}

size_t VertexAttribElementCount(GLenum pname) {
    switch(pname) {
        case GL_CURRENT_VERTEX_ATTRIB:
            return 4;
        case GL_VERTEX_ATTRIB_ARRAY_BUFFER_BINDING:
        case GL_VERTEX_ATTRIB_ARRAY_ENABLED:
        case GL_VERTEX_ATTRIB_ARRAY_NORMALIZED:
        case GL_VERTEX_ATTRIB_ARRAY_SIZE:
        case GL_VERTEX_ATTRIB_ARRAY_STRIDE:
        case GL_VERTEX_ATTRIB_ARRAY_TYPE:
#ifdef GL_VERTEX_ATTRIB_ARRAY_DIVISOR_EXT
        case GL_VERTEX_ATTRIB_ARRAY_DIVISOR_EXT:
#endif
#ifdef GL_VERTEX_ATTRIB_ARRAY_INTEGER
        case GL_VERTEX_ATTRIB_ARRAY_INTEGER:
#endif
            return 1;
        default:
            return 0;
    }
}

// Drain any pending native GL errors and preserve the first non-zero error in
// bridgeError so internal compatibility probes do not mask unrelated errors.
void PreservePendingGLErrors() {
    for(int i = 0; i < 16; ++i) {
        const GLenum error = glGetError();
        if(error == GL_NO_ERROR) break;
        SetBridgeError(error);
    }
}

// Clean-room PVRTC1 (GL_IMG_texture_compression_pvrtc / GL_EXT_pvrtc_sRGB) 2bpp/4bpp decoder.
constexpr GLenum kCompressedRgbPvrtc4bppV1Img = 0x8C00u;
constexpr GLenum kCompressedRgbPvrtc2bppV1Img = 0x8C01u;
constexpr GLenum kCompressedRgbaPvrtc4bppV1Img = 0x8C02u;
constexpr GLenum kCompressedRgbaPvrtc2bppV1Img = 0x8C03u;
constexpr GLenum kCompressedSrgbPvrtc2bppV1Ext = 0x8A54u;
constexpr GLenum kCompressedSrgbPvrtc4bppV1Ext = 0x8A55u;
constexpr GLenum kCompressedSrgbAlphaPvrtc2bppV1Ext = 0x8A56u;
constexpr GLenum kCompressedSrgbAlphaPvrtc4bppV1Ext = 0x8A57u;
constexpr GLenum kEtc1Rgb8Oes = 0x8D64u;
constexpr GLenum kCompressedRgb8Etc2 = 0x9274u;
constexpr GLenum kUnsignedShort4444RevImg = 0x8365u;
#ifdef GL_BGRA_EXT
constexpr GLenum kGlBgraExtValue = GL_BGRA_EXT;
#else
constexpr GLenum kGlBgraExtValue = 0x80E1u;
#endif

bool IsPvrtc1Format(GLenum format, bool &is2bpp, bool &hasAlpha,
                    bool *isSrgb = nullptr) {
    if(isSrgb) *isSrgb = false;
    switch(format) {
        case kCompressedRgbPvrtc4bppV1Img:
            is2bpp = false;
            hasAlpha = false;
            return true;
        case kCompressedRgbPvrtc2bppV1Img:
            is2bpp = true;
            hasAlpha = false;
            return true;
        case kCompressedRgbaPvrtc4bppV1Img:
            is2bpp = false;
            hasAlpha = true;
            return true;
        case kCompressedRgbaPvrtc2bppV1Img:
            is2bpp = true;
            hasAlpha = true;
            return true;
        case kCompressedSrgbPvrtc2bppV1Ext:
            is2bpp = true;
            hasAlpha = false;
            if(isSrgb) *isSrgb = true;
            return true;
        case kCompressedSrgbPvrtc4bppV1Ext:
            is2bpp = false;
            hasAlpha = false;
            if(isSrgb) *isSrgb = true;
            return true;
        case kCompressedSrgbAlphaPvrtc2bppV1Ext:
            is2bpp = true;
            hasAlpha = true;
            if(isSrgb) *isSrgb = true;
            return true;
        case kCompressedSrgbAlphaPvrtc4bppV1Ext:
            is2bpp = false;
            hasAlpha = true;
            if(isSrgb) *isSrgb = true;
            return true;
        default:
            return false;
    }
}

uint32_t ReadLE32(const uint8_t *bytes) {
    return static_cast<uint32_t>(bytes[0]) |
           (static_cast<uint32_t>(bytes[1]) << 8) |
           (static_cast<uint32_t>(bytes[2]) << 16) |
           (static_cast<uint32_t>(bytes[3]) << 24);
}

uint8_t Expand3To8(uint32_t value) {
    return static_cast<uint8_t>((value << 5) | (value << 2) | (value >> 1));
}

uint8_t Expand4To8(uint32_t value) {
    return static_cast<uint8_t>((value << 4) | value);
}

uint8_t Expand5To8(uint32_t value) {
    return static_cast<uint8_t>((value << 3) | (value >> 2));
}

bool PvrtcRequiredBytes(GLsizei width, GLsizei height, bool is2bpp,
                        size_t &blocksX, size_t &blocksY,
                        size_t &requiredBytes) {
    blocksX = 0;
    blocksY = 0;
    requiredBytes = 0;
    if(width < 0 || height < 0) return false;
    const size_t bw = is2bpp ? 8u : 4u;
    const size_t bh = 4u;
    const size_t w = static_cast<size_t>(width);
    const size_t h = static_cast<size_t>(height);
    if(w > std::numeric_limits<size_t>::max() - (bw - 1u) ||
       h > std::numeric_limits<size_t>::max() - (bh - 1u)) {
        return false;
    }
    blocksX = std::max<size_t>(2u, (w + bw - 1u) / bw);
    blocksY = std::max<size_t>(2u, (h + bh - 1u) / bh);
    size_t blockCount = 0;
    if(!CheckedByteCount(blocksX, blocksY, blockCount)) return false;
    return CheckedByteCount(blockCount, 8u, requiredBytes);
}

size_t PvrtcTwiddleIndex(size_t bx, size_t by, size_t blocksX, size_t blocksY) {
    const bool potX = blocksX && (blocksX & (blocksX - 1u)) == 0;
    const bool potY = blocksY && (blocksY & (blocksY - 1u)) == 0;
    if(!potX || !potY) {
        return std::min(by, blocksY - 1u) * blocksX +
               std::min(bx, blocksX - 1u);
    }
    const size_t minDim = std::min(blocksX, blocksY);
    const size_t mask = minDim - 1u;
    const size_t lx = bx & mask;
    const size_t ly = by & mask;
    size_t twiddled = 0;
    for(size_t shift = 0, bit = 1u; bit < minDim; ++shift, bit <<= 1) {
        twiddled |= ((ly >> shift) & 1u) << (2u * shift);
        twiddled |= ((lx >> shift) & 1u) << (2u * shift + 1u);
    }
    const size_t high = (blocksX > blocksY) ? (bx / minDim) : (by / minDim);
    return twiddled + high * minDim * minDim;
}

struct PvrtcBlock {
    uint8_t colorA[4];
    uint8_t colorB[4];
    uint32_t modData;
    bool modMode;
};

void DecodePvrtcBlock(const uint8_t *data, size_t blocksX, size_t blocksY,
                      size_t bx, size_t by, PvrtcBlock &out) {
    const size_t blockIndex = PvrtcTwiddleIndex(bx, by, blocksX, blocksY);
    const uint8_t *word = data + blockIndex * 8u;
    out.modData = ReadLE32(word);
    const uint32_t colorData = ReadLE32(word + 4u);
    out.modMode = (colorData & 1u) != 0;

    // Color A occupies bits 1..15 of colorData (bit 15 = opaque flag):
    // opaque = RGB554, translucent = ARGB3443.
    const uint32_t rawA = (colorData >> 1) & 0x7FFFu;
    if(rawA & 0x4000u) {
        out.colorA[0] = Expand5To8((rawA >> 9) & 0x1Fu);
        out.colorA[1] = Expand5To8((rawA >> 4) & 0x1Fu);
        out.colorA[2] = Expand4To8(rawA & 0x0Fu);
        out.colorA[3] = 255u;
    } else {
        out.colorA[3] = Expand3To8((rawA >> 11) & 0x07u);
        out.colorA[0] = Expand4To8((rawA >> 7) & 0x0Fu);
        out.colorA[1] = Expand4To8((rawA >> 3) & 0x0Fu);
        out.colorA[2] = Expand3To8(rawA & 0x07u);
    }

    // Color B occupies bits 16..31 of colorData (bit 31 = opaque flag):
    // opaque = RGB555, translucent = ARGB3444.
    const uint32_t rawB = (colorData >> 16) & 0xFFFFu;
    if(rawB & 0x8000u) {
        out.colorB[0] = Expand5To8((rawB >> 10) & 0x1Fu);
        out.colorB[1] = Expand5To8((rawB >> 5) & 0x1Fu);
        out.colorB[2] = Expand5To8(rawB & 0x1Fu);
        out.colorB[3] = 255u;
    } else {
        out.colorB[3] = Expand3To8((rawB >> 12) & 0x07u);
        out.colorB[0] = Expand4To8((rawB >> 8) & 0x0Fu);
        out.colorB[1] = Expand4To8((rawB >> 4) & 0x0Fu);
        out.colorB[2] = Expand4To8(rawB & 0x0Fu);
    }
}

uint32_t Pvrtc2bppDirectWeight(const uint8_t *data, size_t blocksX,
                               size_t blocksY, size_t x, size_t y) {
    static constexpr uint32_t kWeights4[4] = { 0u, 3u, 5u, 8u };
    const size_t bx = x / 8u;
    const size_t by = y / 4u;
    const size_t lx = x & 7u;
    const size_t ly = y & 3u;
    const size_t blockIndex = PvrtcTwiddleIndex(bx, by, blocksX, blocksY);
    const uint8_t *word = data + blockIndex * 8u;
    const uint32_t modData = ReadLE32(word);
    const uint32_t colorData = ReadLE32(word + 4u);
    if((colorData & 1u) == 0) {
        return ((modData >> (ly * 8u + lx)) & 1u) ? 8u : 0u;
    }
    const uint32_t shift = static_cast<uint32_t>(
        ly * 8u + (lx & ~static_cast<size_t>(1u)));
    return kWeights4[(modData >> shift) & 3u];
}

bool DecodePvrtc1ToRGBA8(const uint8_t *data, size_t imageSize,
                         GLsizei width, GLsizei height,
                         bool is2bpp, bool hasAlpha,
                         std::vector<uint8_t> &outRGBA) {
    outRGBA.clear();
    if(width < 0 || height < 0) return false;
    if(width == 0 || height == 0) return true;

    size_t blocksX = 0;
    size_t blocksY = 0;
    size_t requiredBytes = 0;
    if(!PvrtcRequiredBytes(width, height, is2bpp, blocksX, blocksY,
                           requiredBytes)) {
        return false;
    }
    if(!data || imageSize < requiredBytes) return false;

    const size_t w = static_cast<size_t>(width);
    const size_t h = static_cast<size_t>(height);
    size_t pixelCount = 0;
    size_t rgbaBytes = 0;
    if(!CheckedByteCount(w, h, pixelCount) ||
       !CheckedByteCount(pixelCount, 4u, rgbaBytes)) {
        return false;
    }
    try {
        outRGBA.resize(rgbaBytes);
    } catch(const std::bad_alloc &) {
        return false;
    }

    const size_t bw = is2bpp ? 8u : 4u;
    const size_t bh = 4u;
    const size_t halfW = bw / 2u;
    const size_t halfH = bh / 2u;
    const size_t texW = blocksX * bw;
    const size_t texH = blocksY * bh;
    const uint32_t wSum = static_cast<uint32_t>(bw * bh);

    static constexpr uint32_t kWeights4[4] = { 0u, 3u, 5u, 8u };
    static constexpr uint32_t kWeights4PunchThrough[4] = { 0u, 4u, 4u, 8u };

    for(size_t y = 0; y < h; ++y) {
        const size_t yAdj = y + texH - halfH;
        const size_t y0 = (yAdj / bh) % blocksY;
        const size_t y1 = (y0 + 1u) % blocksY;
        const uint32_t yr = static_cast<uint32_t>(yAdj % bh);
        const size_t modBy = y / bh;
        const size_t modLy = y & (bh - 1u);

        for(size_t x = 0; x < w; ++x) {
            const size_t xAdj = x + texW - halfW;
            const size_t x0 = (xAdj / bw) % blocksX;
            const size_t x1 = (x0 + 1u) % blocksX;
            const uint32_t xr = static_cast<uint32_t>(xAdj % bw);

            PvrtcBlock b00, b10, b01, b11;
            DecodePvrtcBlock(data, blocksX, blocksY, x0, y0, b00);
            DecodePvrtcBlock(data, blocksX, blocksY, x1, y0, b10);
            DecodePvrtcBlock(data, blocksX, blocksY, x0, y1, b01);
            DecodePvrtcBlock(data, blocksX, blocksY, x1, y1, b11);

            const uint32_t w00 =
                (static_cast<uint32_t>(bw) - xr) *
                (static_cast<uint32_t>(bh) - yr);
            const uint32_t w10 = xr * (static_cast<uint32_t>(bh) - yr);
            const uint32_t w01 = (static_cast<uint32_t>(bw) - xr) * yr;
            const uint32_t w11 = xr * yr;

            uint32_t interpA[4];
            uint32_t interpB[4];
            for(int c = 0; c < 4; ++c) {
                const uint32_t sumA =
                    w00 * b00.colorA[c] + w10 * b10.colorA[c] +
                    w01 * b01.colorA[c] + w11 * b11.colorA[c];
                const uint32_t sumB =
                    w00 * b00.colorB[c] + w10 * b10.colorB[c] +
                    w01 * b01.colorB[c] + w11 * b11.colorB[c];
                interpA[c] = (sumA + (wSum >> 1)) / wSum;
                interpB[c] = (sumB + (wSum >> 1)) / wSum;
            }

            const size_t modBx = x / bw;
            const size_t modLx = x & (bw - 1u);
            const size_t modBlockIndex =
                PvrtcTwiddleIndex(modBx, modBy, blocksX, blocksY);
            const uint8_t *modWord = data + modBlockIndex * 8u;
            const uint32_t modData = ReadLE32(modWord);
            const bool modMode = (ReadLE32(modWord + 4u) & 1u) != 0;

            uint32_t modWeight = 0u;
            bool punchThrough = false;
            if(!is2bpp) {
                const uint32_t shift = static_cast<uint32_t>(
                    2u * (modLy * 4u + modLx));
                const uint32_t modVal = (modData >> shift) & 3u;
                if(modMode) {
                    modWeight = kWeights4PunchThrough[modVal];
                    punchThrough = (modVal == 2u);
                } else {
                    modWeight = kWeights4[modVal];
                }
            } else if(!modMode) {
                modWeight = ((modData >> (modLy * 8u + modLx)) & 1u) ? 8u : 0u;
            } else if(((x + y) & 1u) == 0) {
                const uint32_t shift = static_cast<uint32_t>(
                    modLy * 8u + (modLx & ~static_cast<size_t>(1u)));
                modWeight = kWeights4[(modData >> shift) & 3u];
            } else {
                const uint32_t wL = Pvrtc2bppDirectWeight(
                    data, blocksX, blocksY, (x + texW - 1u) % texW, y);
                const uint32_t wR = Pvrtc2bppDirectWeight(
                    data, blocksX, blocksY, (x + 1u) % texW, y);
                const uint32_t wU = Pvrtc2bppDirectWeight(
                    data, blocksX, blocksY, x, (y + texH - 1u) % texH);
                const uint32_t wD = Pvrtc2bppDirectWeight(
                    data, blocksX, blocksY, x, (y + 1u) % texH);
                modWeight = (wL + wR + wU + wD + 2u) / 4u;
            }

            uint8_t *dst = outRGBA.data() + (y * w + x) * 4u;
            for(int c = 0; c < 3; ++c) {
                dst[c] = static_cast<uint8_t>(
                    (interpA[c] * (8u - modWeight) +
                     interpB[c] * modWeight + 4u) / 8u);
            }
            if(!hasAlpha) {
                dst[3] = 255u;
            } else if(punchThrough) {
                dst[3] = 0u;
            } else {
                dst[3] = static_cast<uint8_t>(
                    (interpA[3] * (8u - modWeight) +
                     interpB[3] * modWeight + 4u) / 8u);
            }
        }
    }
    return true;
}

bool ExtensionListContains(const char *extensions, const char *target) {
    if(!extensions || !target) return false;
    const size_t targetLen = strlen(target);
    const char *cursor = extensions;
    while(*cursor) {
        while(*cursor == ' ') ++cursor;
        if(!*cursor) break;
        const char *start = cursor;
        while(*cursor && *cursor != ' ') ++cursor;
        const size_t tokenLen = static_cast<size_t>(cursor - start);
        if(tokenLen == targetLen && memcmp(start, target, targetLen) == 0)
            return true;
    }
    return false;
}

bool ContextSupportsExtension(const char *extensionName) {
    if(!extensionName || !EAGLContext.currentContext) return false;
    if(CurrentContextIsES3()) {
        GLint count = 0;
        glGetIntegerv(GL_NUM_EXTENSIONS, &count);
        for(GLint i = 0; i < count; ++i) {
            const GLubyte *ext = glGetStringi(
                GL_EXTENSIONS, static_cast<GLuint>(i));
            if(ext && strcmp(reinterpret_cast<const char *>(ext),
                             extensionName) == 0) {
                return true;
            }
        }
        return false;
    }
    const GLubyte *extensions = glGetString(GL_EXTENSIONS);
    return ExtensionListContains(
        reinterpret_cast<const char *>(extensions), extensionName);
}

constexpr const char *kPvrtcExtension = "GL_IMG_texture_compression_pvrtc";
constexpr const char *kPvrtcSrgbExtension = "GL_EXT_pvrtc_sRGB";
constexpr const char *kEtc1Extension = "GL_OES_compressed_ETC1_RGB8_texture";
constexpr const char *kPalettedExtension = "GL_OES_compressed_paletted_texture";
constexpr const char *kLimitedNpotExtension =
    "GL_APPLE_texture_2D_limited_npot";

bool ContextSupportsPVRTC() {
    return ContextSupportsExtension(kPvrtcExtension);
}

bool ContextSupportsPVRTCSrgb() {
    return ContextSupportsExtension(kPvrtcSrgbExtension);
}

bool ContextSupportsETC1() {
    return ContextSupportsExtension(kEtc1Extension);
}

bool ContextSupportsPaletted() {
    return ContextSupportsExtension(kPalettedExtension);
}

constexpr const char *kShadowSamplersExtension = "GL_EXT_shadow_samplers";

bool ContextSupportsShadowSamplers() {
    return ContextSupportsExtension(kShadowSamplersExtension);
}

std::vector<const char *> MissingAdvertisedExtensions() {
    std::vector<const char *> missing;
    if(!EAGLContext.currentContext) return missing;
    if(!ContextSupportsPVRTC()) missing.push_back(kPvrtcExtension);
    if(!ContextSupportsPVRTCSrgb()) missing.push_back(kPvrtcSrgbExtension);
    if(!ContextSupportsETC1()) missing.push_back(kEtc1Extension);
    if(!ContextSupportsPaletted()) missing.push_back(kPalettedExtension);
    if(!ContextSupportsExtension(kLimitedNpotExtension)) {
        missing.push_back(kLimitedNpotExtension);
    }
    if(!CurrentContextIsES1() && !ContextSupportsShadowSamplers()) {
        missing.push_back(kShadowSamplersExtension);
    }
    return missing;
}

bool LegacyGLExtensionsEnabled() {
    static const int overrideMode = []() -> int {
        const char *env = getenv("LC32_LEGACY_GL_EXTENSIONS");
        if(!env || env[0] == '\0') return -1;
        if(strcmp(env, "1") == 0) return 1;
        if(strcmp(env, "0") == 0) return 0;
        return -1;
    }();
    if(overrideMode >= 0) return overrideMode == 1;
    if(CurrentContextIsES1()) return true;
    const uint32_t sdk = LC32GetGuestExecutableSDKVersion();
    return sdk > 0 && sdk < 0x70000;
}

bool IsClassicPowerVRExtension(const std::string &ext) {
    static const char *const kLegacyAllowlist[] = {
        kPvrtcExtension,
        kPvrtcSrgbExtension,
        kEtc1Extension,
        kPalettedExtension,
        kLimitedNpotExtension,
        kShadowSamplersExtension,
        "GL_APPLE_color_buffer_packed_float",
        "GL_APPLE_copy_texture_levels",
        "GL_APPLE_framebuffer_multisample",
        "GL_APPLE_rgb_422",
        "GL_APPLE_sync",
        "GL_APPLE_texture_format_BGRA8888",
        "GL_APPLE_texture_max_level",
        "GL_EXT_blend_minmax",
        "GL_EXT_color_buffer_half_float",
        "GL_EXT_debug_label",
        "GL_EXT_debug_marker",
        "GL_EXT_discard_framebuffer",
        "GL_EXT_draw_instanced",
        "GL_EXT_instanced_arrays",
        "GL_EXT_map_buffer_range",
        "GL_EXT_occlusion_query_boolean",
        "GL_EXT_read_format_bgra",
        "GL_EXT_separate_shader_objects",
        "GL_EXT_shader_framebuffer_fetch",
        "GL_EXT_shader_texture_lod",
        "GL_EXT_sRGB",
        "GL_EXT_texture_filter_anisotropic",
        "GL_EXT_texture_lod_bias",
        "GL_EXT_texture_rg",
        "GL_EXT_texture_storage",
        "GL_IMG_multisampled_render_to_texture",
        "GL_IMG_read_format",
        "GL_IMG_shader_binary",
        "GL_IMG_texture_compression_pvrtc",
        "GL_IMG_texture_env_enhanced_fixed_function",
        "GL_IMG_user_clip_plane",
        "GL_OES_blend_equation_separate",
        "GL_OES_blend_func_separate",
        "GL_OES_blend_subtract",
        "GL_OES_compressed_ETC1_RGB8_texture",
        "GL_OES_compressed_paletted_texture",
        "GL_OES_depth24",
        "GL_OES_depth_texture",
        "GL_OES_draw_texture",
        "GL_OES_element_index_uint",
        "GL_OES_fbo_render_mipmap",
        "GL_OES_framebuffer_object",
        "GL_OES_mapbuffer",
        "GL_OES_matrix_get",
        "GL_OES_matrix_palette",
        "GL_OES_packed_depth_stencil",
        "GL_OES_point_size_array",
        "GL_OES_point_sprite",
        "GL_OES_read_format",
        "GL_OES_rgb8_rgba8",
        "GL_OES_standard_derivatives",
        "GL_OES_stencil8",
        "GL_OES_stencil_wrap",
        "GL_OES_texture_cube_map",
        "GL_OES_texture_env_crossbar",
        "GL_OES_texture_float",
        "GL_OES_texture_half_float",
        "GL_OES_texture_half_float_linear",
        "GL_OES_texture_mirrored_repeat",
        "GL_OES_texture_npot",
        "GL_OES_vertex_array_object",
        "GL_OES_vertex_half_float",
    };
    for(const char *allowed : kLegacyAllowlist) {
        if(ext == allowed) return true;
    }
    return false;
}

bool BuildAugmentedExtensionsString(std::string &out) {
    const GLubyte *raw = glGetString(GL_EXTENSIONS);
    if(!raw) return false;
    std::string combined = reinterpret_cast<const char *>(raw);
    const char *const advertised[] = {
        kPvrtcExtension, kPvrtcSrgbExtension, kEtc1Extension,
        kPalettedExtension, kLimitedNpotExtension
    };
    for(const char *ext : advertised) {
        if(!ExtensionListContains(combined.c_str(), ext)) {
            if(!combined.empty() && combined.back() != ' ') combined.push_back(' ');
            combined.append(ext);
        }
    }
    if(!CurrentContextIsES1() &&
       !ExtensionListContains(combined.c_str(), kShadowSamplersExtension)) {
        if(!combined.empty() && combined.back() != ' ') combined.push_back(' ');
        combined.append(kShadowSamplersExtension);
    }

    if(!LegacyGLExtensionsEnabled()) {
        out.swap(combined);
        return true;
    }

    constexpr size_t kLegacyMaxBytes = 960u;
    std::vector<std::string> emulated;
    std::vector<std::string> other;
    auto isEmulated = [](const std::string &ext) -> bool {
        return ext == kPvrtcExtension || ext == kPvrtcSrgbExtension ||
               ext == kEtc1Extension || ext == kPalettedExtension ||
               ext == kLimitedNpotExtension ||
               (!CurrentContextIsES1() && ext == kShadowSamplersExtension);
    };
    std::unordered_set<std::string> seen;
    size_t pos = 0;
    while(pos < combined.size()) {
        while(pos < combined.size() && combined[pos] == ' ') ++pos;
        const size_t start = pos;
        while(pos < combined.size() && combined[pos] != ' ') ++pos;
        if(pos == start) break;
        std::string token = combined.substr(start, pos - start);
        if(!seen.insert(token).second) continue;
        if(isEmulated(token)) {
            emulated.push_back(std::move(token));
        } else if(IsClassicPowerVRExtension(token)) {
            other.push_back(std::move(token));
        }
    }

    out.clear();
    // Always preserve emulated extensions first so the cap never drops them.
    for(const std::string &ext : emulated) {
        const size_t need = out.empty() ? ext.size() : ext.size() + 1;
        if(out.size() + need > kLegacyMaxBytes) break;
        if(!out.empty()) out.push_back(' ');
        out.append(ext);
    }
    for(const std::string &ext : other) {
        const size_t need = out.empty() ? ext.size() : ext.size() + 1;
        if(out.size() + need > kLegacyMaxBytes) break;
        if(!out.empty()) out.push_back(' ');
        out.append(ext);
    }
    return true;
}

bool MaybeAutoPackDepthStencil(GLenum fbTarget, GLenum attachment,
                               GLenum renderbuffertarget, GLuint renderbuffer) {
    if(!EAGLContext.currentContext ||
       renderbuffertarget != kGlRenderbufferTarget || renderbuffer == 0 ||
       (attachment != kGlDepthAttachment &&
        attachment != kGlStencilAttachment)) {
        return false;
    }
    const bool es1 = CurrentContextIsES1();
    if(es1 && !ContextSupportsExtension("GL_OES_packed_depth_stencil")) {
        return false;
    }
    const uintptr_t contextKey = CurrentGLContextKey();
    {
        std::lock_guard<std::mutex> lock(renderbufferFormatStateMutex);
        auto it = renderbufferFormatStates.find(contextKey);
        if(it == renderbufferFormatStates.end()) return false;
        if(attachment == kGlStencilAttachment) {
            if(it->second.stencilRbs.find(renderbuffer) ==
               it->second.stencilRbs.end()) {
                return false;
            }
        } else {
            if(it->second.depthRbs.find(renderbuffer) ==
               it->second.depthRbs.end()) {
                return false;
            }
        }
    }

    auto drainProbeErrors = []() {
        for(int i = 0; i < 16; ++i) {
            if(glGetError() == GL_NO_ERROR) break;
        }
    };
    const GLenum otherAttachment = (attachment == kGlStencilAttachment)
        ? kGlDepthAttachment
        : kGlStencilAttachment;
    PreservePendingGLErrors();
    GLint attachType = GL_NONE;
    if(es1) {
        glGetFramebufferAttachmentParameterivOES(fbTarget, otherAttachment,
            kGlFramebufferAttachmentObjectType, &attachType);
    } else {
        glGetFramebufferAttachmentParameteriv(fbTarget, otherAttachment,
            kGlFramebufferAttachmentObjectType, &attachType);
    }
    if(attachType != static_cast<GLint>(kGlRenderbufferTarget)) {
        drainProbeErrors();
        return false;
    }
    GLint attachName = 0;
    if(es1) {
        glGetFramebufferAttachmentParameterivOES(fbTarget, otherAttachment,
            kGlFramebufferAttachmentObjectName, &attachName);
    } else {
        glGetFramebufferAttachmentParameteriv(fbTarget, otherAttachment,
            kGlFramebufferAttachmentObjectName, &attachName);
    }
    drainProbeErrors();
    if(attachName <= 0 || static_cast<GLuint>(attachName) == renderbuffer) {
        return false;
    }
    const GLuint otherRb = static_cast<GLuint>(attachName);

    GLuint depthRb = 0;
    TrackedRenderbufferDims depthDims = {};
    {
        std::lock_guard<std::mutex> lock(renderbufferFormatStateMutex);
        auto it = renderbufferFormatStates.find(contextKey);
        if(it == renderbufferFormatStates.end()) return false;
        if(attachment == kGlStencilAttachment) {
            auto dit = it->second.depthRbs.find(otherRb);
            if(dit == it->second.depthRbs.end()) return false;
            depthRb = otherRb;
            depthDims = dit->second;
        } else {
            if(it->second.stencilRbs.find(otherRb) ==
               it->second.stencilRbs.end()) {
                return false;
            }
            auto dit = it->second.depthRbs.find(renderbuffer);
            if(dit == it->second.depthRbs.end()) return false;
            depthRb = renderbuffer;
            depthDims = dit->second;
        }
    }
    if(!depthRb || depthDims.width <= 0 || depthDims.height <= 0) {
        return false;
    }

    PreservePendingGLErrors();
    GLint prevRb = 0;
    glGetIntegerv(kGlRenderbufferBindingPname, &prevRb);
    if(es1) glBindRenderbufferOES(kGlRenderbufferTarget, depthRb);
    else glBindRenderbuffer(kGlRenderbufferTarget, depthRb);
    if(es1) {
        glRenderbufferStorageOES(kGlRenderbufferTarget, kGlDepth24Stencil8Oes,
            depthDims.width, depthDims.height);
    } else {
        glRenderbufferStorage(kGlRenderbufferTarget, kGlDepth24Stencil8Oes,
            depthDims.width, depthDims.height);
    }
    const GLenum storageErr = glGetError();
    if(static_cast<GLuint>(prevRb) != depthRb) {
        if(es1) {
            glBindRenderbufferOES(kGlRenderbufferTarget,
                static_cast<GLuint>(prevRb));
        } else {
            glBindRenderbuffer(kGlRenderbufferTarget,
                static_cast<GLuint>(prevRb));
        }
    }
    if(storageErr != GL_NO_ERROR) {
        drainProbeErrors();
        return false;
    }
    if(es1) {
        glFramebufferRenderbufferOES(fbTarget, kGlDepthAttachment,
            kGlRenderbufferTarget, depthRb);
        glFramebufferRenderbufferOES(fbTarget, kGlStencilAttachment,
            kGlRenderbufferTarget, depthRb);
    } else {
        glFramebufferRenderbuffer(fbTarget, kGlDepthAttachment,
            kGlRenderbufferTarget, depthRb);
        glFramebufferRenderbuffer(fbTarget, kGlStencilAttachment,
            kGlRenderbufferTarget, depthRb);
    }
    drainProbeErrors();
    {
        std::lock_guard<std::mutex> lock(renderbufferFormatStateMutex);
        auto it = renderbufferFormatStates.find(contextKey);
        if(it != renderbufferFormatStates.end()) {
            it->second.depthRbs.erase(depthRb);
            if(it->second.stencilRbs.empty() && it->second.depthRbs.empty()) {
                renderbufferFormatStates.erase(it);
            }
        }
    }
    return true;
}

const GLubyte *QueryAugmentedStringi(GLenum name, GLuint index) {
    if(name == GL_EXTENSIONS && CurrentContextIsES3()) {
        GLint nativeCount = 0;
        glGetIntegerv(GL_NUM_EXTENSIONS, &nativeCount);
        if(nativeCount < 0) nativeCount = 0;
        if(index >= static_cast<GLuint>(nativeCount)) {
            const std::vector<const char *> extra = MissingAdvertisedExtensions();
            const size_t extraIdx =
                static_cast<size_t>(index) - static_cast<size_t>(nativeCount);
            if(extraIdx < extra.size()) {
                return reinterpret_cast<const GLubyte *>(extra[extraIdx]);
            }
        }
    }
    return glGetStringi(name, index);
}

// Clean-room GL_OES_compressed_paletted_texture (0x8B90..0x8B99) decoder.
constexpr GLenum kPalette4Rgb8Oes = 0x8B90u;
constexpr GLenum kPalette4Rgba8Oes = 0x8B91u;
constexpr GLenum kPalette4R5G6B5Oes = 0x8B92u;
constexpr GLenum kPalette4Rgba4Oes = 0x8B93u;
constexpr GLenum kPalette4Rgb5A1Oes = 0x8B94u;
constexpr GLenum kPalette8Rgb8Oes = 0x8B95u;
constexpr GLenum kPalette8Rgba8Oes = 0x8B96u;
constexpr GLenum kPalette8R5G6B5Oes = 0x8B97u;
constexpr GLenum kPalette8Rgba4Oes = 0x8B98u;
constexpr GLenum kPalette8Rgb5A1Oes = 0x8B99u;

struct PalettedFormatInfo {
    size_t indexBits;
    size_t paletteEntries;
    size_t entryBytes;
    bool hasAlpha;
};

bool GetPalettedFormatInfo(GLenum format, PalettedFormatInfo &info) {
    switch(format) {
        case kPalette4Rgb8Oes:
            info = {4u, 16u, 3u, false};
            return true;
        case kPalette4Rgba8Oes:
            info = {4u, 16u, 4u, true};
            return true;
        case kPalette4R5G6B5Oes:
            info = {4u, 16u, 2u, false};
            return true;
        case kPalette4Rgba4Oes:
            info = {4u, 16u, 2u, true};
            return true;
        case kPalette4Rgb5A1Oes:
            info = {4u, 16u, 2u, true};
            return true;
        case kPalette8Rgb8Oes:
            info = {8u, 256u, 3u, false};
            return true;
        case kPalette8Rgba8Oes:
            info = {8u, 256u, 4u, true};
            return true;
        case kPalette8R5G6B5Oes:
            info = {8u, 256u, 2u, false};
            return true;
        case kPalette8Rgba4Oes:
            info = {8u, 256u, 2u, true};
            return true;
        case kPalette8Rgb5A1Oes:
            info = {8u, 256u, 2u, true};
            return true;
        default:
            return false;
    }
}

std::vector<GLint> BuildAugmentedCompressedTextureFormats() {
    std::vector<GLint> formats;
    if(!EAGLContext.currentContext) return formats;
    GLint count = 0;
    glGetIntegerv(GL_NUM_COMPRESSED_TEXTURE_FORMATS, &count);
    if(count > 0 && count < 4096) {
        formats.resize(static_cast<size_t>(count));
        glGetIntegerv(GL_COMPRESSED_TEXTURE_FORMATS, formats.data());
    }
    static constexpr GLenum kAdvertisedFormats[] = {
        kCompressedRgbPvrtc4bppV1Img,
        kCompressedRgbPvrtc2bppV1Img,
        kCompressedRgbaPvrtc4bppV1Img,
        kCompressedRgbaPvrtc2bppV1Img,
        kCompressedSrgbPvrtc2bppV1Ext,
        kCompressedSrgbPvrtc4bppV1Ext,
        kCompressedSrgbAlphaPvrtc2bppV1Ext,
        kCompressedSrgbAlphaPvrtc4bppV1Ext,
        kEtc1Rgb8Oes,
        kPalette4Rgb8Oes,
        kPalette4Rgba8Oes,
        kPalette4R5G6B5Oes,
        kPalette4Rgba4Oes,
        kPalette4Rgb5A1Oes,
        kPalette8Rgb8Oes,
        kPalette8Rgba8Oes,
        kPalette8R5G6B5Oes,
        kPalette8Rgba4Oes,
        kPalette8Rgb5A1Oes,
    };
    for(GLenum fmt : kAdvertisedFormats) {
        const GLint value = static_cast<GLint>(fmt);
        if(std::find(formats.begin(), formats.end(), value) == formats.end()) {
            formats.push_back(value);
        }
    }
    return formats;
}

template<typename T>
T ConvertStateInt(GLint value) {
    return static_cast<T>(value);
}

template<>
GLboolean ConvertStateInt<GLboolean>(GLint value) {
    return value != 0 ? GL_TRUE : GL_FALSE;
}

GLint ConfiguredMaxGLTextureSize() {
    static const GLint overrideValue = []() -> GLint {
        const char *env = getenv("LC32_MAX_GL_TEXTURE_SIZE");
        if(!env || env[0] == '\0') return -1;
        if(strcmp(env, "host") == 0 || strcmp(env, "0") == 0) return 0;
        char *end = nullptr;
        const long parsed = strtol(env, &end, 10);
        if(end == env || *end != '\0' || parsed < 64 || parsed > 65536)
            return -1;
        // Require power of 2.
        if((parsed & (parsed - 1)) != 0) return -1;
        return static_cast<GLint>(parsed);
    }();
    if(overrideValue >= 0) return overrideValue;
    const uint32_t sdk = LC32GetGuestExecutableSDKVersion();
    if(CurrentContextIsES1() || (sdk > 0 && sdk < 0x50000)) return 2048;
    return 4096;
}

template<typename T>
bool TryDispatchAugmentedStateGetter(const LC32OpenGLESCall &call) {
    if(call.slotCount != 2 || !EAGLContext.currentContext) return false;
    const GLenum pname = SlotU32(call, 0);
    const GLint maxCap = ConfiguredMaxGLTextureSize();
    if(maxCap > 0 &&
       (pname == GL_MAX_TEXTURE_SIZE ||
        pname == GL_MAX_RENDERBUFFER_SIZE ||
        pname == GL_MAX_CUBE_MAP_TEXTURE_SIZE)) {
        GLint value = 0;
        glGetIntegerv(pname, &value);
        if(value > maxCap) value = maxCap;
        const T converted = ConvertStateInt<T>(value);
        WriteGuestArray(SlotU32(call, 1), &converted, 1);
        return true;
    }
    if(maxCap > 0 && pname == GL_MAX_VIEWPORT_DIMS) {
        GLint dims[2] = {0, 0};
        glGetIntegerv(GL_MAX_VIEWPORT_DIMS, dims);
        if(dims[0] > maxCap) dims[0] = maxCap;
        if(dims[1] > maxCap) dims[1] = maxCap;
        const T converted[2] = {
            ConvertStateInt<T>(dims[0]),
            ConvertStateInt<T>(dims[1]),
        };
        WriteGuestArray(SlotU32(call, 1), converted, 2);
        return true;
    }
    if(pname == GL_NUM_SHADER_BINARY_FORMATS
#ifdef GL_NUM_PROGRAM_BINARY_FORMATS
       || pname == GL_NUM_PROGRAM_BINARY_FORMATS
#else
       || pname == 0x87FEu
#endif
       ) {
        const T value = ConvertStateInt<T>(0);
        WriteGuestArray(SlotU32(call, 1), &value, 1);
        return true;
    }
    if(pname == GL_SHADER_BINARY_FORMATS
#ifdef GL_PROGRAM_BINARY_FORMATS
       || pname == GL_PROGRAM_BINARY_FORMATS
#else
       || pname == 0x87FFu
#endif
       ) {
        return true;
    }
    if(pname == GL_NUM_COMPRESSED_TEXTURE_FORMATS) {
        const std::vector<GLint> formats =
            BuildAugmentedCompressedTextureFormats();
        const T value = ConvertStateInt<T>(static_cast<GLint>(formats.size()));
        WriteGuestArray(SlotU32(call, 1), &value, 1);
        return true;
    }
    if(pname == GL_COMPRESSED_TEXTURE_FORMATS) {
        const std::vector<GLint> formats =
            BuildAugmentedCompressedTextureFormats();
        std::vector<T> converted;
        converted.reserve(formats.size());
        for(GLint fmt : formats) converted.push_back(ConvertStateInt<T>(fmt));
        WriteGuestArray(SlotU32(call, 1), converted.data(), converted.size());
        return true;
    }
#ifdef GL_NUM_EXTENSIONS
    if(pname == GL_NUM_EXTENSIONS && CurrentContextIsES3()) {
        GLint nativeCount = 0;
        glGetIntegerv(GL_NUM_EXTENSIONS, &nativeCount);
        if(nativeCount < 0) nativeCount = 0;
        const GLint total = nativeCount +
            static_cast<GLint>(MissingAdvertisedExtensions().size());
        const T value = ConvertStateInt<T>(total);
        WriteGuestArray(SlotU32(call, 1), &value, 1);
        return true;
    }
#endif
    return false;
}

uint8_t Expand6To8(uint32_t value) {
    return static_cast<uint8_t>((value << 2) | (value >> 4));
}

void DecodePaletteEntry(GLenum format, const uint8_t *entry,
                        uint8_t (&rgba)[4]) {
    switch(format) {
        case kPalette4Rgb8Oes:
        case kPalette8Rgb8Oes:
            rgba[0] = entry[0];
            rgba[1] = entry[1];
            rgba[2] = entry[2];
            rgba[3] = 255u;
            break;
        case kPalette4Rgba8Oes:
        case kPalette8Rgba8Oes:
            rgba[0] = entry[0];
            rgba[1] = entry[1];
            rgba[2] = entry[2];
            rgba[3] = entry[3];
            break;
        case kPalette4R5G6B5Oes:
        case kPalette8R5G6B5Oes: {
            const uint16_t v = static_cast<uint16_t>(entry[0]) |
                               (static_cast<uint16_t>(entry[1]) << 8);
            rgba[0] = Expand5To8((v >> 11) & 0x1Fu);
            rgba[1] = Expand6To8((v >> 5) & 0x3Fu);
            rgba[2] = Expand5To8(v & 0x1Fu);
            rgba[3] = 255u;
            break;
        }
        case kPalette4Rgba4Oes:
        case kPalette8Rgba4Oes: {
            const uint16_t v = static_cast<uint16_t>(entry[0]) |
                               (static_cast<uint16_t>(entry[1]) << 8);
            rgba[0] = Expand4To8((v >> 12) & 0x0Fu);
            rgba[1] = Expand4To8((v >> 8) & 0x0Fu);
            rgba[2] = Expand4To8((v >> 4) & 0x0Fu);
            rgba[3] = Expand4To8(v & 0x0Fu);
            break;
        }
        case kPalette4Rgb5A1Oes:
        case kPalette8Rgb5A1Oes: {
            const uint16_t v = static_cast<uint16_t>(entry[0]) |
                               (static_cast<uint16_t>(entry[1]) << 8);
            rgba[0] = Expand5To8((v >> 11) & 0x1Fu);
            rgba[1] = Expand5To8((v >> 6) & 0x1Fu);
            rgba[2] = Expand5To8((v >> 1) & 0x1Fu);
            rgba[3] = (v & 1u) ? 255u : 0u;
            break;
        }
        default:
            rgba[0] = rgba[1] = rgba[2] = 0u;
            rgba[3] = 255u;
            break;
    }
}

bool QueryReadColorAttachmentRenderbufferSize(GLuint &rbNameOut,
                                               GLint &widthOut,
                                               GLint &heightOut) {
    rbNameOut = 0;
    widthOut = 0;
    heightOut = 0;
    if(!EAGLContext.currentContext || CurrentContextIsES1()) return false;
    GLenum fbTarget = GL_FRAMEBUFFER;
#ifdef GL_READ_FRAMEBUFFER
    if(CurrentContextIsES3()) {
        fbTarget = GL_READ_FRAMEBUFFER;
    }
#endif
#ifdef GL_READ_FRAMEBUFFER_APPLE
    if(!CurrentContextIsES3() &&
       ContextSupportsExtension("GL_APPLE_framebuffer_multisample")) {
        fbTarget = GL_READ_FRAMEBUFFER_APPLE;
    }
#endif
    PreservePendingGLErrors();
    auto drainProbeErrors = []() {
        for(int i = 0; i < 16; ++i) {
            if(glGetError() == GL_NO_ERROR) break;
        }
    };
    GLint attachType = GL_NONE;
    glGetFramebufferAttachmentParameteriv(fbTarget, GL_COLOR_ATTACHMENT0,
        GL_FRAMEBUFFER_ATTACHMENT_OBJECT_TYPE, &attachType);
    if(attachType != GL_RENDERBUFFER) {
        drainProbeErrors();
        return false;
    }
    GLint attachName = 0;
    glGetFramebufferAttachmentParameteriv(fbTarget, GL_COLOR_ATTACHMENT0,
        GL_FRAMEBUFFER_ATTACHMENT_OBJECT_NAME, &attachName);
    if(attachName <= 0) {
        drainProbeErrors();
        return false;
    }
    rbNameOut = static_cast<GLuint>(attachName);

    GLint prevRb = 0;
    glGetIntegerv(GL_RENDERBUFFER_BINDING, &prevRb);
    if(static_cast<GLuint>(prevRb) != rbNameOut) {
        glBindRenderbuffer(GL_RENDERBUFFER, rbNameOut);
    }
    glGetRenderbufferParameteriv(GL_RENDERBUFFER, GL_RENDERBUFFER_WIDTH,
        &widthOut);
    glGetRenderbufferParameteriv(GL_RENDERBUFFER, GL_RENDERBUFFER_HEIGHT,
        &heightOut);
    if(static_cast<GLuint>(prevRb) != rbNameOut) {
        glBindRenderbuffer(GL_RENDERBUFFER, static_cast<GLuint>(prevRb));
    }
    drainProbeErrors();
    return widthOut > 0 && heightOut > 0;
}

void UploadRgba8WithTightUnpack(bool image, GLenum target, GLint level,
                                GLint xoffset, GLint yoffset,
                                GLsizei width, GLsizei height, GLint border,
                                const uint8_t *rgbaData,
                                GLint internalFormat = GL_RGBA,
                                GLenum uploadFormat = GL_RGBA) {
    GLint prevAlignment = 4;
    GLint prevRowLength = 0;
    GLint prevSkipPixels = 0;
    GLint prevSkipRows = 0;
    const bool es3 = CurrentContextIsES3();
    glGetIntegerv(GL_UNPACK_ALIGNMENT, &prevAlignment);
    if(es3) {
        glGetIntegerv(GL_UNPACK_ROW_LENGTH, &prevRowLength);
        glGetIntegerv(GL_UNPACK_SKIP_PIXELS, &prevSkipPixels);
        glGetIntegerv(GL_UNPACK_SKIP_ROWS, &prevSkipRows);
    }
    if(prevAlignment != 1) glPixelStorei(GL_UNPACK_ALIGNMENT, 1);
    if(es3) {
        if(prevRowLength != 0) glPixelStorei(GL_UNPACK_ROW_LENGTH, 0);
        if(prevSkipPixels != 0) glPixelStorei(GL_UNPACK_SKIP_PIXELS, 0);
        if(prevSkipRows != 0) glPixelStorei(GL_UNPACK_SKIP_ROWS, 0);
    }
    if(image) {
        glTexImage2D(target, level, internalFormat, width, height, border,
            uploadFormat, GL_UNSIGNED_BYTE, rgbaData);
    } else {
        glTexSubImage2D(target, level, xoffset, yoffset, width, height,
            uploadFormat, GL_UNSIGNED_BYTE, rgbaData);
    }
    if(prevAlignment != 1) glPixelStorei(GL_UNPACK_ALIGNMENT, prevAlignment);
    if(es3) {
        if(prevRowLength != 0)
            glPixelStorei(GL_UNPACK_ROW_LENGTH, prevRowLength);
        if(prevSkipPixels != 0)
            glPixelStorei(GL_UNPACK_SKIP_PIXELS, prevSkipPixels);
        if(prevSkipRows != 0)
            glPixelStorei(GL_UNPACK_SKIP_ROWS, prevSkipRows);
    }
}

void UploadRgba8SrgbAware(bool image, GLenum target, GLint level,
                          GLint xoffset, GLint yoffset,
                          GLsizei width, GLsizei height, GLint border,
                          const uint8_t *rgbaData, bool isSrgb) {
    if(!isSrgb) {
        UploadRgba8WithTightUnpack(image, target, level, xoffset, yoffset,
            width, height, border, rgbaData);
        return;
    }
    const bool es3 = CurrentContextIsES3();
    const bool es2Srgb = !es3 && !CurrentContextIsES1() &&
                         ContextSupportsExtension("GL_EXT_sRGB");
    if(es3) {
        PreservePendingGLErrors();
        UploadRgba8WithTightUnpack(image, target, level, xoffset, yoffset,
            width, height, border, rgbaData,
            static_cast<GLint>(kGlSrgb8Alpha8), GL_RGBA);
        const GLenum err = glGetError();
        if(err == GL_NO_ERROR) return;
        if(err != GL_INVALID_ENUM && err != GL_INVALID_OPERATION) {
            SetBridgeError(err);
            return;
        }
    } else if(es2Srgb) {
        PreservePendingGLErrors();
        UploadRgba8WithTightUnpack(image, target, level, xoffset, yoffset,
            width, height, border, rgbaData,
            static_cast<GLint>(kGlSrgbAlphaExt), kGlSrgbAlphaExt);
        const GLenum err = glGetError();
        if(err == GL_NO_ERROR) return;
        if(err != GL_INVALID_ENUM && err != GL_INVALID_OPERATION) {
            SetBridgeError(err);
            return;
        }
    }
    UploadRgba8WithTightUnpack(image, target, level, xoffset, yoffset,
        width, height, border, rgbaData);
}

void UploadPvrtcFallback(bool image, GLenum target, GLint level,
                         GLint xoffset, GLint yoffset,
                         GLsizei width, GLsizei height, GLint border,
                         bool is2bpp, bool hasAlpha, bool isSrgb,
                         size_t imageSize, const void *data) {
    if(width < 0 || height < 0 || (!image && (xoffset < 0 || yoffset < 0))) {
        SetBridgeError(GL_INVALID_VALUE);
        return;
    }
    if(width == 0 || height == 0) {
        if(image) {
            UploadRgba8SrgbAware(true, target, level, 0, 0,
                width, height, border, nullptr, isSrgb);
        }
        return;
    }
    std::vector<uint8_t> rgba;
    if(!DecodePvrtc1ToRGBA8(static_cast<const uint8_t *>(data), imageSize,
                            width, height, is2bpp, hasAlpha, rgba)) {
        SetBridgeError(GL_INVALID_VALUE);
        return;
    }
    if(!image) {
        PvrtcTexStorageInfo meta = {};
        const int face = CubeFaceIndexForTarget(target);
        GLuint texId = 0;
        if(LookupPendingPvrtcTexStorage(target, level, face, texId, meta)) {
            const GLsizei mipW =
                (level < 31) ? std::max<GLsizei>(1, meta.width >> level) : 1;
            const GLsizei mipH =
                (level < 31) ? std::max<GLsizei>(1, meta.height >> level) : 1;
            if(xoffset == 0 && yoffset == 0 &&
               width == mipW && height == mipH) {
                UploadRgba8SrgbAware(true, target, level, 0, 0,
                    width, height, 0, rgba.data(), isSrgb);
            } else {
                UploadRgba8SrgbAware(true, target, level, 0, 0,
                    mipW, mipH, 0, nullptr, isSrgb);
                UploadRgba8SrgbAware(false, target, level, xoffset,
                    yoffset, width, height, 0, rgba.data(), isSrgb);
            }
            MarkPvrtcTexStorageLevelMaterialized(texId, face, level);
            return;
        }
    }
    UploadRgba8SrgbAware(image, target, level, xoffset, yoffset,
        width, height, border, rgba.data(), isSrgb);
}

// Clean-room ETC1 (GL_OES_compressed_ETC1_RGB8_texture) 4x4 block -> RGBA8 decoder.
uint8_t ClampEtc1Byte(int value) {
    if(value < 0) return 0u;
    if(value > 255) return 255u;
    return static_cast<uint8_t>(value);
}

bool DecodeEtc1ToRGBA8(const uint8_t *data, size_t dataSize,
                       GLsizei width, GLsizei height,
                       std::vector<uint8_t> &rgba) {
    if(width <= 0 || height <= 0 || !data) return false;
    const size_t w = static_cast<size_t>(width);
    const size_t h = static_cast<size_t>(height);
    const size_t blocksX = (w + 3u) / 4u;
    const size_t blocksY = (h + 3u) / 4u;
    size_t blockCount = 0;
    size_t requiredBytes = 0;
    size_t pixelCount = 0;
    size_t outBytes = 0;
    if(!CheckedByteCount(blocksX, blocksY, blockCount) ||
       !CheckedByteCount(blockCount, 8u, requiredBytes) ||
       !CheckedByteCount(w, h, pixelCount) ||
       !CheckedByteCount(pixelCount, 4u, outBytes) ||
       dataSize < requiredBytes) {
        return false;
    }
    rgba.assign(outBytes, 0u);
    static constexpr int kModifierTables[8][4] = {
        {   2,   8,   -2,   -8 },
        {   5,  17,   -5,  -17 },
        {   9,  29,   -9,  -29 },
        {  13,  42,  -13,  -42 },
        {  18,  60,  -18,  -60 },
        {  24,  80,  -24,  -80 },
        {  33, 106,  -33, -106 },
        {  47, 183,  -47, -183 },
    };
    const uint8_t *src = data;
    for(size_t by = 0; by < blocksY; ++by) {
        for(size_t bx = 0; bx < blocksX; ++bx, src += 8) {
            const uint8_t b0 = src[0];
            const uint8_t b1 = src[1];
            const uint8_t b2 = src[2];
            const uint8_t b3 = src[3];
            const bool diff = (b3 & 0x02u) != 0u;
            const bool flip = (b3 & 0x01u) != 0u;
            const int table1 = (b3 >> 5) & 0x07;
            const int table2 = (b3 >> 2) & 0x07;
            int r1, g1, bl1, r2, g2, bl2;
            if(diff) {
                const int br1 = (b0 >> 3) & 0x1F;
                const int bg1 = (b1 >> 3) & 0x1F;
                const int bb1 = (b2 >> 3) & 0x1F;
                int dr = b0 & 0x07;
                int dg = b1 & 0x07;
                int db = b2 & 0x07;
                if(dr >= 4) dr -= 8;
                if(dg >= 4) dg -= 8;
                if(db >= 4) db -= 8;
                const int br2 = (br1 + dr) & 0x1F;
                const int bg2 = (bg1 + dg) & 0x1F;
                const int bb2 = (bb1 + db) & 0x1F;
                r1 = (br1 << 3) | (br1 >> 2);
                g1 = (bg1 << 3) | (bg1 >> 2);
                bl1 = (bb1 << 3) | (bb1 >> 2);
                r2 = (br2 << 3) | (br2 >> 2);
                g2 = (bg2 << 3) | (bg2 >> 2);
                bl2 = (bb2 << 3) | (bb2 >> 2);
            } else {
                const int br1 = (b0 >> 4) & 0x0F;
                const int br2 = b0 & 0x0F;
                const int bg1 = (b1 >> 4) & 0x0F;
                const int bg2 = b1 & 0x0F;
                const int bb1 = (b2 >> 4) & 0x0F;
                const int bb2 = b2 & 0x0F;
                r1 = (br1 << 4) | br1;
                g1 = (bg1 << 4) | bg1;
                bl1 = (bb1 << 4) | bb1;
                r2 = (br2 << 4) | br2;
                g2 = (bg2 << 4) | bg2;
                bl2 = (bb2 << 4) | bb2;
            }
            const uint32_t msb = (static_cast<uint32_t>(src[4]) << 8) |
                                  static_cast<uint32_t>(src[5]);
            const uint32_t lsb = (static_cast<uint32_t>(src[6]) << 8) |
                                  static_cast<uint32_t>(src[7]);
            for(size_t py = 0; py < 4u; ++py) {
                const size_t y = by * 4u + py;
                if(y >= h) break;
                for(size_t px = 0; px < 4u; ++px) {
                    const size_t x = bx * 4u + px;
                    if(x >= w) break;
                    const uint32_t bitIdx = static_cast<uint32_t>(px * 4u + py);
                    const uint32_t idx = (((msb >> bitIdx) & 1u) << 1) |
                                          ((lsb >> bitIdx) & 1u);
                    const bool sub2 = flip ? (py >= 2u) : (px >= 2u);
                    const int mod = kModifierTables[sub2 ? table2 : table1][idx];
                    const int br = sub2 ? r2 : r1;
                    const int bg = sub2 ? g2 : g1;
                    const int bb = sub2 ? bl2 : bl1;
                    uint8_t *dst = rgba.data() + (y * w + x) * 4u;
                    dst[0] = ClampEtc1Byte(br + mod);
                    dst[1] = ClampEtc1Byte(bg + mod);
                    dst[2] = ClampEtc1Byte(bb + mod);
                    dst[3] = 255u;
                }
            }
        }
    }
    return true;
}

void UploadEtc1Fallback(bool image, GLenum target, GLint level,
                        GLint xoffset, GLint yoffset,
                        GLsizei width, GLsizei height, GLint border,
                        size_t imageSize, const void *data) {
    if(width < 0 || height < 0 || (!image && (xoffset < 0 || yoffset < 0))) {
        SetBridgeError(GL_INVALID_VALUE);
        return;
    }
    if(width == 0 || height == 0) {
        if(image) {
            UploadRgba8WithTightUnpack(true, target, level, 0, 0,
                width, height, border, nullptr);
        }
        return;
    }
    std::vector<uint8_t> rgba;
    if(!DecodeEtc1ToRGBA8(static_cast<const uint8_t *>(data), imageSize,
                         width, height, rgba)) {
        SetBridgeError(GL_INVALID_VALUE);
        return;
    }
    UploadRgba8WithTightUnpack(image, target, level, xoffset, yoffset,
        width, height, border, rgba.data());
}

void UploadPalettedFallback(GLenum target, GLint level, GLenum format,
                            GLsizei width, GLsizei height, GLint border,
                            const PalettedFormatInfo &info,
                            size_t imageSize, const void *data) {
    if(width < 0 || height < 0) {
        SetBridgeError(GL_INVALID_VALUE);
        return;
    }
    GLint maxTexSize = 0;
    glGetIntegerv(GL_MAX_TEXTURE_SIZE, &maxTexSize);
    if(maxTexSize > 0 && (width > maxTexSize || height > maxTexSize)) {
        SetBridgeError(GL_INVALID_VALUE);
        return;
    }
    if(width == 0 || height == 0) {
        if(level >= 0) {
            UploadRgba8WithTightUnpack(true, target, level, 0, 0,
                width, height, border, nullptr);
        } else {
            SetBridgeError(GL_INVALID_VALUE);
        }
        return;
    }
    size_t paletteBytes = 0;
    if(!CheckedByteCount(info.paletteEntries, info.entryBytes, paletteBytes) ||
       !data || imageSize < paletteBytes) {
        SetBridgeError(GL_INVALID_VALUE);
        return;
    }
    const int64_t numLevels = (level < 0)
        ? (1 - static_cast<int64_t>(level))
        : 1;
    const size_t remainingAfterPalette = imageSize - paletteBytes;
    const bool allowEmpty1x1Paletted4 =
        (width == 1 && height == 1 && numLevels == 1 &&
         info.indexBits == 4u && remainingAfterPalette == 0);
    if(numLevels <= 0 ||
       (!allowEmpty1x1Paletted4 &&
        static_cast<uint64_t>(numLevels) > remainingAfterPalette)) {
        SetBridgeError(GL_INVALID_VALUE);
        return;
    }

    struct MipPlan {
        GLint level;
        size_t width;
        size_t height;
        size_t pixelCount;
        size_t indexOffset;
        size_t indexBytes;
    };
    std::vector<MipPlan> mips;
    mips.reserve(static_cast<size_t>(numLevels));
    size_t curW = static_cast<size_t>(width);
    size_t curH = static_cast<size_t>(height);
    size_t offset = paletteBytes;
    for(int64_t i = 0; i < numLevels; ++i) {
        size_t pixelCount = 0;
        size_t rgbaBytes = 0;
        if(!CheckedByteCount(curW, curH, pixelCount) ||
           !CheckedByteCount(pixelCount, 4u, rgbaBytes)) {
            SetBridgeError(GL_INVALID_VALUE);
            return;
        }
        const size_t indexBytes = (info.indexBits == 4u)
            ? ((pixelCount + 1u) / 2u)
            : pixelCount;
        const bool isTailTiny = (curW == 1u && curH == 1u);
        if(offset > imageSize) {
            if(!isTailTiny) {
                SetBridgeError(GL_INVALID_VALUE);
                return;
            }
        } else if(indexBytes > imageSize - offset && !isTailTiny &&
                  !(i > 0 && (curW <= 2u && curH <= 2u))) {
            SetBridgeError(GL_INVALID_VALUE);
            return;
        }
        const GLint dstLevel = (level < 0) ? static_cast<GLint>(i) : level;
        mips.push_back({dstLevel, curW, curH, pixelCount, offset, indexBytes});
        offset = (offset <= imageSize && indexBytes <= imageSize - offset)
            ? (offset + indexBytes)
            : imageSize;
        curW = std::max<size_t>(1u, curW >> 1);
        curH = std::max<size_t>(1u, curH >> 1);
    }

    const uint8_t *bytes = static_cast<const uint8_t *>(data);
    uint8_t palette[256][4] = {};
    for(size_t i = 0; i < info.paletteEntries; ++i) {
        DecodePaletteEntry(format, bytes + i * info.entryBytes, palette[i]);
    }

    std::vector<uint8_t> rgba;
    std::vector<uint8_t> paddedIndices;
    for(const MipPlan &mip : mips) {
        rgba.resize(mip.pixelCount * 4u);
        const size_t available = (mip.indexOffset < imageSize)
            ? (imageSize - mip.indexOffset)
            : 0u;
        const uint8_t *indices = nullptr;
        if(available >= mip.indexBytes) {
            indices = bytes + mip.indexOffset;
        } else {
            // Zero-pad short/missing 1x1 or tail mip index slices safely.
            paddedIndices.assign(mip.indexBytes, 0u);
            if(available > 0u) {
                memcpy(paddedIndices.data(), bytes + mip.indexOffset,
                    available);
            }
            indices = paddedIndices.data();
        }
        uint8_t *dst = rgba.data();
        if(info.indexBits == 4u) {
            for(size_t p = 0; p < mip.pixelCount; ++p) {
                const uint8_t packed = indices[p >> 1];
                // OES_compressed_paletted_texture: high nibble is even pixel.
                const size_t idx = (p & 1u)
                    ? (packed & 0x0Fu)
                    : ((packed >> 4) & 0x0Fu);
                const size_t safeIdx =
                    (idx < info.paletteEntries) ? idx : 0u;
                memcpy(dst + p * 4u, palette[safeIdx], 4u);
            }
        } else {
            for(size_t p = 0; p < mip.pixelCount; ++p) {
                const size_t idx = indices[p];
                const size_t safeIdx =
                    (idx < info.paletteEntries) ? idx : 0u;
                memcpy(dst + p * 4u, palette[safeIdx], 4u);
            }
        }
        UploadRgba8WithTightUnpack(true, target, mip.level, 0, 0,
            static_cast<GLsizei>(mip.width), static_cast<GLsizei>(mip.height),
            border, rgba.data());
    }
}

// GLSL ES 1.00 fragment shader default float precision injection helpers.
bool IsGlslIdentStart(char ch) {
    const unsigned char c = static_cast<unsigned char>(ch);
    return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_';
}

bool IsGlslIdentChar(char ch) {
    const unsigned char c = static_cast<unsigned char>(ch);
    return IsGlslIdentStart(ch) || (c >= '0' && c <= '9');
}

bool IsGlslWhitespace(char ch) {
    return ch == ' ' || ch == '\t' || ch == '\r' ||
           ch == '\n' || ch == '\v' || ch == '\f';
}

void SkipGlslPreprocessorLine(const std::string &src, size_t &pos) {
    while(pos < src.size()) {
        const char ch = src[pos];
        if(ch == '\\') {
            if(pos + 1 < src.size() && src[pos + 1] == '\n') {
                pos += 2;
                continue;
            }
            if(pos + 2 < src.size() && src[pos + 1] == '\r' &&
               src[pos + 2] == '\n') {
                pos += 3;
                continue;
            }
        } else if(ch == '\n') {
            ++pos;
            return;
        } else if(ch == '/' && pos + 1 < src.size() && src[pos + 1] == '/') {
            pos += 2;
            while(pos < src.size() && src[pos] != '\n') ++pos;
            if(pos < src.size()) ++pos;
            return;
        } else if(ch == '/' && pos + 1 < src.size() && src[pos + 1] == '*') {
            pos += 2;
            while(pos + 1 < src.size() &&
                  !(src[pos] == '*' && src[pos + 1] == '/')) {
                ++pos;
            }
            pos = (pos + 1 < src.size()) ? pos + 2 : src.size();
            continue;
        }
        ++pos;
    }
}

std::string ReadGlslPreprocessorDirective(const std::string &src,
                                          size_t hashPos,
                                          size_t &argStart) {
    size_t pos = hashPos + 1;
    while(pos < src.size() && (src[pos] == ' ' || src[pos] == '\t')) ++pos;
    const size_t nameStart = pos;
    while(pos < src.size() && IsGlslIdentChar(src[pos])) ++pos;
    argStart = pos;
    return src.substr(nameStart, pos - nameStart);
}

bool NextGlslToken(const std::string &src, size_t &pos, bool &atLineStart,
                   std::string &token) {
    token.clear();
    while(pos < src.size()) {
        const char ch = src[pos];
        if(IsGlslWhitespace(ch)) {
            if(ch == '\n') atLineStart = true;
            ++pos;
            continue;
        }
        if(ch == '/' && pos + 1 < src.size()) {
            if(src[pos + 1] == '/') {
                pos += 2;
                while(pos < src.size() && src[pos] != '\n') ++pos;
                if(pos < src.size()) {
                    ++pos;
                    atLineStart = true;
                }
                continue;
            }
            if(src[pos + 1] == '*') {
                pos += 2;
                while(pos + 1 < src.size() &&
                      !(src[pos] == '*' && src[pos + 1] == '/')) {
                    if(src[pos] == '\n') atLineStart = true;
                    ++pos;
                }
                pos = (pos + 1 < src.size()) ? pos + 2 : src.size();
                continue;
            }
        }
        if(atLineStart && ch == '#') {
            SkipGlslPreprocessorLine(src, pos);
            atLineStart = true;
            continue;
        }
        atLineStart = false;
        if(IsGlslIdentStart(ch)) {
            const size_t start = pos++;
            while(pos < src.size() && IsGlslIdentChar(src[pos])) ++pos;
            token = src.substr(start, pos - start);
            return true;
        }
        token.assign(1, ch);
        ++pos;
        return true;
    }
    return false;
}

bool MatchGlslConditionalExtensionBlock(const std::string &src,
                                        size_t startPos,
                                        size_t &blockEndOut,
                                        bool &hasExtensionOut) {
    blockEndOut = startPos;
    hasExtensionOut = false;
    size_t pos = startPos;
    int depth = 0;
    bool atLineStart = true;
    while(pos < src.size()) {
        const char ch = src[pos];
        if(IsGlslWhitespace(ch)) {
            if(ch == '\n') atLineStart = true;
            ++pos;
            continue;
        }
        if(ch == '/' && pos + 1 < src.size()) {
            if(src[pos + 1] == '/') {
                pos += 2;
                while(pos < src.size() && src[pos] != '\n') ++pos;
                if(pos < src.size()) {
                    ++pos;
                    atLineStart = true;
                }
                continue;
            }
            if(src[pos + 1] == '*') {
                pos += 2;
                while(pos + 1 < src.size() &&
                      !(src[pos] == '*' && src[pos + 1] == '/')) {
                    if(src[pos] == '\n') atLineStart = true;
                    ++pos;
                }
                pos = (pos + 1 < src.size()) ? pos + 2 : src.size();
                continue;
            }
        }
        if(atLineStart && ch == '#') {
            size_t argStart = 0;
            const std::string directive =
                ReadGlslPreprocessorDirective(src, pos, argStart);
            size_t lineEnd = pos;
            SkipGlslPreprocessorLine(src, lineEnd);
            if(directive == "if" || directive == "ifdef" ||
               directive == "ifndef") {
                ++depth;
            } else if(directive == "endif") {
                --depth;
                if(depth == 0) {
                    blockEndOut = lineEnd;
                    return hasExtensionOut;
                }
                if(depth < 0) return false;
            } else if(directive == "elif" || directive == "else") {
                if(depth <= 0) return false;
            } else if(directive == "extension") {
                hasExtensionOut = true;
            } else {
                return false;
            }
            atLineStart = (lineEnd > pos && src[lineEnd - 1] == '\n');
            pos = lineEnd;
            continue;
        }
        return false;
    }
    return false;
}

bool PatchFragmentShaderPrecision(std::string &src) {
    // Pass 1: find insertion point after leading whitespace, comments,
    // #version, and leading #extension directives; also skip GLSL ES 3.00+.
    size_t pos = 0;
    size_t insertPos = 0;
    bool atLineStart = true;
    bool hasBody = false;
    while(pos < src.size()) {
        const char ch = src[pos];
        if(IsGlslWhitespace(ch)) {
            if(ch == '\n') atLineStart = true;
            ++pos;
            insertPos = pos;
            continue;
        }
        if(ch == '/' && pos + 1 < src.size()) {
            if(src[pos + 1] == '/') {
                pos += 2;
                while(pos < src.size() && src[pos] != '\n') ++pos;
                if(pos < src.size()) {
                    ++pos;
                    atLineStart = true;
                }
                insertPos = pos;
                continue;
            }
            if(src[pos + 1] == '*') {
                pos += 2;
                while(pos + 1 < src.size() &&
                      !(src[pos] == '*' && src[pos + 1] == '/')) {
                    if(src[pos] == '\n') atLineStart = true;
                    ++pos;
                }
                pos = (pos + 1 < src.size()) ? pos + 2 : src.size();
                insertPos = pos;
                continue;
            }
        }
        if(atLineStart && ch == '#') {
            size_t argStart = 0;
            const std::string directive =
                ReadGlslPreprocessorDirective(src, pos, argStart);
            if(directive == "version") {
                size_t vpos = argStart;
                while(vpos < src.size() &&
                      (src[vpos] == ' ' || src[vpos] == '\t')) {
                    ++vpos;
                }
                uint32_t version = 0;
                bool hasDigits = false;
                while(vpos < src.size() &&
                      src[vpos] >= '0' && src[vpos] <= '9') {
                    hasDigits = true;
                    if(version < 100000u) {
                        version = version * 10u +
                            static_cast<uint32_t>(src[vpos] - '0');
                    }
                    ++vpos;
                }
                if(hasDigits && version >= 300u) return false;
                SkipGlslPreprocessorLine(src, pos);
                atLineStart = true;
                insertPos = pos;
                continue;
            }
            if(directive == "extension") {
                SkipGlslPreprocessorLine(src, pos);
                atLineStart = true;
                insertPos = pos;
                continue;
            }
            if(directive == "if" || directive == "ifdef" ||
               directive == "ifndef") {
                size_t blockEnd = pos;
                bool hasExt = false;
                if(MatchGlslConditionalExtensionBlock(src, pos, blockEnd,
                                                      hasExt) && hasExt) {
                    pos = blockEnd;
                    atLineStart = (pos > 0 && src[pos - 1] == '\n');
                    insertPos = pos;
                    continue;
                }
            }
            // Non-version/non-extension preprocessor directive ends prologue.
            hasBody = true;
            break;
        }
        hasBody = true;
        break;
    }
    if(!hasBody) return false;

    // Pass 2: check outside comments and preprocessor lines whether a
    // precision <lowp|mediump|highp|macro> float; statement is already declared.
    // Preserves UDK-style commented precision directives and avoids clobbering
    // existing precision highp float; declarations (e.g. BioShock).
    size_t scanPos = 0;
    bool scanLineStart = true;
    std::string t0, t1, t2, t3;
    std::string tok;
    while(NextGlslToken(src, scanPos, scanLineStart, tok)) {
        t0.swap(t1);
        t1.swap(t2);
        t2.swap(t3);
        t3.swap(tok);
        if(t0 == "precision" && !t1.empty() &&
           IsGlslIdentStart(t1[0]) &&
           t2 == "float" && t3 == ";") {
            return false;
        }
    }

    static constexpr const char kDefaultPrecision[] =
        "\nprecision mediump float;\n";
    src.insert(insertPos, kDefaultPrecision, sizeof(kDefaultPrecision) - 1);
    return true;
}

bool GlslRangeContainsIdent(const std::string &src, size_t start, size_t end,
                            const char *ident) {
    const size_t targetLen = strlen(ident);
    size_t pos = start;
    while(pos < end) {
        const char ch = src[pos];
        if(ch == '/' && pos + 1 < end) {
            if(src[pos + 1] == '/') {
                pos += 2;
                while(pos < end && src[pos] != '\n') ++pos;
                if(pos < end) ++pos;
                continue;
            }
            if(src[pos + 1] == '*') {
                pos += 2;
                while(pos + 1 < end &&
                      !(src[pos] == '*' && src[pos + 1] == '/')) {
                    ++pos;
                }
                pos = (pos + 1 < end) ? pos + 2 : end;
                continue;
            }
        }
        if(IsGlslIdentStart(ch)) {
            const size_t identStart = pos++;
            while(pos < end && IsGlslIdentChar(src[pos])) ++pos;
            const bool prevOk =
                (identStart == 0) || !IsGlslIdentChar(src[identStart - 1]);
            const bool nextOk =
                (pos == src.size()) || !IsGlslIdentChar(src[pos]);
            if(prevOk && nextOk && (pos - identStart) == targetLen &&
               src.compare(identStart, targetLen, ident) == 0) {
                return true;
            }
            continue;
        }
        ++pos;
    }
    return false;
}

size_t FindGlslShadowHelperInsertPos(const std::string &src) {
    auto skipTrivia = [&](size_t &p, bool &lineStart) {
        while(p < src.size()) {
            const char ch = src[p];
            if(IsGlslWhitespace(ch)) {
                if(ch == '\n') lineStart = true;
                ++p;
                continue;
            }
            if(ch == '/' && p + 1 < src.size()) {
                if(src[p + 1] == '/') {
                    p += 2;
                    while(p < src.size() && src[p] != '\n') ++p;
                    if(p < src.size()) {
                        ++p;
                        lineStart = true;
                    }
                    continue;
                }
                if(src[p + 1] == '*') {
                    p += 2;
                    while(p + 1 < src.size() &&
                          !(src[p] == '*' && src[p + 1] == '/')) {
                        if(src[p] == '\n') lineStart = true;
                        ++p;
                    }
                    p = (p + 1 < src.size()) ? p + 2 : src.size();
                    continue;
                }
            }
            break;
        }
    };
    auto nextSimpleToken = [&](size_t &p, bool &lineStart,
                               std::string &tok) -> bool {
        skipTrivia(p, lineStart);
        if(p >= src.size() || (lineStart && src[p] == '#')) return false;
        lineStart = false;
        if(IsGlslIdentStart(src[p])) {
            const size_t start = p++;
            while(p < src.size() && IsGlslIdentChar(src[p])) ++p;
            tok = src.substr(start, p - start);
            return true;
        }
        tok.assign(1, src[p++]);
        return true;
    };

    size_t p = 0;
    size_t insertPos = 0;
    bool lineStart = true;
    while(p < src.size()) {
        skipTrivia(p, lineStart);
        insertPos = p;
        if(p >= src.size()) break;
        if(lineStart && src[p] == '#') {
            size_t argStart = 0;
            const std::string directive =
                ReadGlslPreprocessorDirective(src, p, argStart);
            if(directive == "version" || directive == "extension") {
                SkipGlslPreprocessorLine(src, p);
                lineStart = true;
                insertPos = p;
                continue;
            }
            if(directive == "if" || directive == "ifdef" ||
               directive == "ifndef") {
                size_t blockEnd = p;
                bool hasExt = false;
                if(MatchGlslConditionalExtensionBlock(src, p, blockEnd,
                                                      hasExt) && hasExt) {
                    p = blockEnd;
                    lineStart = (p > 0 && src[p - 1] == '\n');
                    insertPos = p;
                    continue;
                }
            }
            break;
        }
        size_t tp = p;
        bool tLineStart = lineStart;
        std::string t0, t1, t2, t3;
        if(nextSimpleToken(tp, tLineStart, t0) && t0 == "precision" &&
           nextSimpleToken(tp, tLineStart, t1) &&
           (t1 == "lowp" || t1 == "mediump" || t1 == "highp") &&
           nextSimpleToken(tp, tLineStart, t2) && t2 == "float" &&
           nextSimpleToken(tp, tLineStart, t3) && t3 == ";") {
            p = tp;
            lineStart = tLineStart;
            insertPos = p;
            continue;
        }
        break;
    }
    return insertPos;
}

bool IsGlslES300OrHigher(const std::string &src) {
    size_t pos = 0;
    bool atLineStart = true;
    while(pos < src.size()) {
        const char ch = src[pos];
        if(IsGlslWhitespace(ch)) {
            if(ch == '\n') atLineStart = true;
            ++pos;
            continue;
        }
        if(ch == '/' && pos + 1 < src.size()) {
            if(src[pos + 1] == '/') {
                pos += 2;
                while(pos < src.size() && src[pos] != '\n') ++pos;
                if(pos < src.size()) {
                    ++pos;
                    atLineStart = true;
                }
                continue;
            }
            if(src[pos + 1] == '*') {
                pos += 2;
                while(pos + 1 < src.size() &&
                      !(src[pos] == '*' && src[pos + 1] == '/')) {
                    if(src[pos] == '\n') atLineStart = true;
                    ++pos;
                }
                pos = (pos + 1 < src.size()) ? pos + 2 : src.size();
                continue;
            }
        }
        if(atLineStart && ch == '#') {
            size_t argStart = 0;
            const std::string directive =
                ReadGlslPreprocessorDirective(src, pos, argStart);
            if(directive == "version") {
                size_t vpos = argStart;
                while(vpos < src.size() &&
                      (src[vpos] == ' ' || src[vpos] == '\t')) {
                    ++vpos;
                }
                uint32_t version = 0;
                bool hasDigits = false;
                while(vpos < src.size() &&
                      src[vpos] >= '0' && src[vpos] <= '9') {
                    hasDigits = true;
                    if(version < 100000u) {
                        version = version * 10u +
                            static_cast<uint32_t>(src[vpos] - '0');
                    }
                    ++vpos;
                }
                return hasDigits && version >= 300u;
            }
            SkipGlslPreprocessorLine(src, pos);
            atLineStart = true;
            continue;
        }
        break;
    }
    return false;
}

size_t FindGlslExtensionInsertPos(const std::string &src) {
    size_t pos = 0;
    bool atLineStart = true;
    while(pos < src.size()) {
        const char ch = src[pos];
        if(IsGlslWhitespace(ch)) {
            if(ch == '\n') atLineStart = true;
            ++pos;
            continue;
        }
        if(ch == '/' && pos + 1 < src.size()) {
            if(src[pos + 1] == '/') {
                pos += 2;
                while(pos < src.size() && src[pos] != '\n') ++pos;
                if(pos < src.size()) {
                    ++pos;
                    atLineStart = true;
                }
                continue;
            }
            if(src[pos + 1] == '*') {
                pos += 2;
                while(pos + 1 < src.size() &&
                      !(src[pos] == '*' && src[pos + 1] == '/')) {
                    if(src[pos] == '\n') atLineStart = true;
                    ++pos;
                }
                pos = (pos + 1 < src.size()) ? pos + 2 : src.size();
                continue;
            }
        }
        if(atLineStart && ch == '#') {
            size_t argStart = 0;
            const std::string directive =
                ReadGlslPreprocessorDirective(src, pos, argStart);
            if(directive == "version") {
                SkipGlslPreprocessorLine(src, pos);
                return pos;
            }
        }
        break;
    }
    return 0;
}

bool HoistGlslExtensions(std::string &src) {
    if(src.find("#extension") == std::string::npos &&
       src.find("extension") == std::string::npos) {
        return false;
    }
    if(IsGlslES300OrHigher(src)) return false;

    const size_t versionEnd = FindGlslExtensionInsertPos(src);
    std::string hoisted;
    std::string body;
    body.reserve(src.size() - versionEnd);

    size_t pos = versionEnd;
    bool atLineStart = true;
    bool seenNonPrologue = false;
    int condDepth = 0;
    while(pos < src.size()) {
        const char ch = src[pos];
        if(IsGlslWhitespace(ch)) {
            body.push_back(ch);
            if(ch == '\n') atLineStart = true;
            ++pos;
            continue;
        }
        if(ch == '/' && pos + 1 < src.size()) {
            if(src[pos + 1] == '/') {
                const size_t start = pos;
                pos += 2;
                while(pos < src.size() && src[pos] != '\n') ++pos;
                if(pos < src.size()) {
                    ++pos;
                    atLineStart = true;
                }
                body.append(src, start, pos - start);
                continue;
            }
            if(src[pos + 1] == '*') {
                const size_t start = pos;
                pos += 2;
                while(pos + 1 < src.size() &&
                      !(src[pos] == '*' && src[pos + 1] == '/')) {
                    if(src[pos] == '\n') atLineStart = true;
                    ++pos;
                }
                pos = (pos + 1 < src.size()) ? pos + 2 : src.size();
                body.append(src, start, pos - start);
                continue;
            }
        }
        if(atLineStart && ch == '#') {
            size_t argStart = 0;
            const std::string directive =
                ReadGlslPreprocessorDirective(src, pos, argStart);
            size_t lineEnd = pos;
            SkipGlslPreprocessorLine(src, lineEnd);
            if(directive == "if" || directive == "ifdef" ||
               directive == "ifndef") {
                if(condDepth == 0) {
                    size_t blockEnd = pos;
                    bool hasExt = false;
                    if(MatchGlslConditionalExtensionBlock(src, pos, blockEnd,
                                                          hasExt) && hasExt) {
                        if(seenNonPrologue) {
                            hoisted.append(src, pos, blockEnd - pos);
                            if(!hoisted.empty() && hoisted.back() != '\n') {
                                hoisted.push_back('\n');
                            }
                            for(size_t k = pos; k < blockEnd; ++k) {
                                if(src[k] == '\n') body.push_back('\n');
                            }
                        } else {
                            body.append(src, pos, blockEnd - pos);
                        }
                        atLineStart =
                            (blockEnd > pos && src[blockEnd - 1] == '\n');
                        pos = blockEnd;
                        continue;
                    }
                }
                ++condDepth;
                seenNonPrologue = true;
                body.append(src, pos, lineEnd - pos);
            } else if(directive == "endif") {
                if(condDepth > 0) --condDepth;
                seenNonPrologue = true;
                body.append(src, pos, lineEnd - pos);
            } else if(directive == "extension" && condDepth == 0 &&
                      seenNonPrologue) {
                hoisted.append(src, pos, lineEnd - pos);
                if(!hoisted.empty() && hoisted.back() != '\n') {
                    hoisted.push_back('\n');
                }
                for(size_t k = pos; k < lineEnd; ++k) {
                    if(src[k] == '\n') body.push_back('\n');
                }
            } else {
                if(directive != "extension" && directive != "version") {
                    seenNonPrologue = true;
                }
                body.append(src, pos, lineEnd - pos);
            }
            atLineStart = (lineEnd > pos && src[lineEnd - 1] == '\n');
            pos = lineEnd;
            continue;
        }
        seenNonPrologue = true;
        body.push_back(ch);
        atLineStart = false;
        ++pos;
    }

    if(hoisted.empty()) return false;
    std::string out;
    out.reserve(versionEnd + hoisted.size() + body.size() + 2);
    out.append(src, 0, versionEnd);
    if(!out.empty() && out.back() != '\n') out.push_back('\n');
    out.append(hoisted);
    out.append(body);
    src.swap(out);
    return true;
}

bool GlslSourceHasExtensionDirective(const std::string &src,
                                     const char *extName) {
    size_t pos = 0;
    bool atLineStart = true;
    while(pos < src.size()) {
        const char ch = src[pos];
        if(IsGlslWhitespace(ch)) {
            if(ch == '\n') atLineStart = true;
            ++pos;
            continue;
        }
        if(ch == '/' && pos + 1 < src.size()) {
            if(src[pos + 1] == '/') {
                pos += 2;
                while(pos < src.size() && src[pos] != '\n') ++pos;
                if(pos < src.size()) {
                    ++pos;
                    atLineStart = true;
                }
                continue;
            }
            if(src[pos + 1] == '*') {
                pos += 2;
                while(pos + 1 < src.size() &&
                      !(src[pos] == '*' && src[pos + 1] == '/')) {
                    if(src[pos] == '\n') atLineStart = true;
                    ++pos;
                }
                pos = (pos + 1 < src.size()) ? pos + 2 : src.size();
                continue;
            }
        }
        if(atLineStart && ch == '#') {
            size_t argStart = 0;
            const std::string directive =
                ReadGlslPreprocessorDirective(src, pos, argStart);
            size_t lineEnd = pos;
            SkipGlslPreprocessorLine(src, lineEnd);
            if(directive == "extension" &&
               GlslRangeContainsIdent(src, argStart, lineEnd, extName)) {
                return true;
            }
            atLineStart = (lineEnd > pos && src[lineEnd - 1] == '\n');
            pos = lineEnd;
            continue;
        }
        atLineStart = false;
        ++pos;
    }
    return false;
}

bool PatchGlslTextureLodAnd3D(std::string &src, bool isFragment) {
    const bool maybeLod = isFragment &&
        (src.find("texture2DLod") != std::string::npos ||
         src.find("textureCubeLod") != std::string::npos);
    const bool maybe3D =
        src.find("sampler3D") != std::string::npos ||
        src.find("texture3D") != std::string::npos;
    if(!maybeLod && !maybe3D) return false;
    if(IsGlslES300OrHigher(src)) return false;

    const bool hasLodExtDirective = maybeLod &&
        GlslSourceHasExtensionDirective(src, "GL_EXT_shader_texture_lod");
    const bool supportsLodExt = maybeLod &&
        ContextSupportsExtension("GL_EXT_shader_texture_lod");
    const bool has3DExtDirective = maybe3D &&
        GlslSourceHasExtensionDirective(src, "GL_OES_texture_3D");
    const bool supports3DExt = maybe3D &&
        ContextSupportsExtension("GL_OES_texture_3D");

    std::string out;
    out.reserve(src.size() + 256);
    size_t pos = 0;
    bool atLineStart = true;
    bool modified = false;
    bool usedTex2DLod = false;
    bool usedTexCubeLod = false;
    bool used3D = false;

    while(pos < src.size()) {
        const char ch = src[pos];
        if(IsGlslWhitespace(ch)) {
            out.push_back(ch);
            if(ch == '\n') atLineStart = true;
            ++pos;
            continue;
        }
        if(ch == '/' && pos + 1 < src.size()) {
            if(src[pos + 1] == '/') {
                const size_t start = pos;
                pos += 2;
                while(pos < src.size() && src[pos] != '\n') ++pos;
                if(pos < src.size()) {
                    ++pos;
                    atLineStart = true;
                }
                out.append(src, start, pos - start);
                continue;
            }
            if(src[pos + 1] == '*') {
                const size_t start = pos;
                pos += 2;
                while(pos + 1 < src.size() &&
                      !(src[pos] == '*' && src[pos + 1] == '/')) {
                    if(src[pos] == '\n') atLineStart = true;
                    ++pos;
                }
                pos = (pos + 1 < src.size()) ? pos + 2 : src.size();
                out.append(src, start, pos - start);
                continue;
            }
        }
        if(atLineStart && ch == '#') {
            size_t lineEnd = pos;
            SkipGlslPreprocessorLine(src, lineEnd);
            out.append(src, pos, lineEnd - pos);
            atLineStart = (lineEnd > pos && src[lineEnd - 1] == '\n');
            pos = lineEnd;
            continue;
        }
        if(IsGlslIdentStart(ch)) {
            const size_t start = pos++;
            while(pos < src.size() && IsGlslIdentChar(src[pos])) ++pos;
            const size_t len = pos - start;
            const bool prevOk =
                (start == 0) || !IsGlslIdentChar(src[start - 1]);
            const bool nextOk =
                (pos == src.size()) || !IsGlslIdentChar(src[pos]);
            if(prevOk && nextOk) {
                if(isFragment && len == 12 &&
                   src.compare(start, len, "texture2DLod") == 0) {
                    if(supportsLodExt) {
                        out.append("texture2DLodEXT");
                    } else {
                        out.append("lc32_texture2DLod");
                    }
                    usedTex2DLod = true;
                    modified = true;
                } else if(isFragment && len == 14 &&
                          src.compare(start, len, "textureCubeLod") == 0) {
                    if(supportsLodExt) {
                        out.append("textureCubeLodEXT");
                    } else {
                        out.append("lc32_textureCubeLod");
                    }
                    usedTexCubeLod = true;
                    modified = true;
                } else {
                    if(maybe3D &&
                       ((len == 9 &&
                         src.compare(start, len, "sampler3D") == 0) ||
                        (len == 9 &&
                         src.compare(start, len, "texture3D") == 0))) {
                        used3D = true;
                    }
                    out.append(src, start, len);
                }
            } else {
                out.append(src, start, len);
            }
            atLineStart = false;
            continue;
        }
        out.push_back(ch);
        atLineStart = false;
        ++pos;
    }

    const bool needLodExt =
        (usedTex2DLod || usedTexCubeLod) && supportsLodExt &&
        !hasLodExtDirective;
    const bool need3DExt = used3D && supports3DExt && !has3DExtDirective;
    const bool needLodWrappers =
        (usedTex2DLod || usedTexCubeLod) && !supportsLodExt;
    if(!modified && !needLodExt && !need3DExt && !needLodWrappers) {
        return false;
    }

    if(needLodWrappers) {
        const size_t insertPos = FindGlslShadowHelperInsertPos(out);
        std::string helpers;
        if(insertPos > 0 && out[insertPos - 1] != '\n') {
            helpers.push_back('\n');
        }
        if(usedTex2DLod) {
            helpers.append(
                "vec4 lc32_texture2DLod(sampler2D s, vec2 uv, float lod) "
                "{ return texture2D(s, uv); }\n");
        }
        if(usedTexCubeLod) {
            helpers.append(
                "vec4 lc32_textureCubeLod(samplerCube s, vec3 dir, float lod) "
                "{ return textureCube(s, dir); }\n");
        }
        out.insert(insertPos, helpers);
        modified = true;
    }

    if(needLodExt || need3DExt) {
        const size_t extPos = FindGlslExtensionInsertPos(out);
        std::string exts;
        if(extPos > 0 && out[extPos - 1] != '\n') exts.push_back('\n');
        if(needLodExt) {
            exts.append("#extension GL_EXT_shader_texture_lod : enable\n");
        }
        if(need3DExt) {
            exts.append("#extension GL_OES_texture_3D : enable\n");
        }
        out.insert(extPos, exts);
        modified = true;
    }

    if(!modified) return false;
    src.swap(out);
    return true;
}

GLuint AttribSlotCount(GLenum type, GLint size) {
    GLuint perElem = 1;
    switch(type) {
        case GL_FLOAT_MAT2: perElem = 2; break;
        case GL_FLOAT_MAT3: perElem = 3; break;
        case GL_FLOAT_MAT4: perElem = 4; break;
        default: perElem = 1; break;
    }
    return perElem * static_cast<GLuint>(std::max<GLint>(1, size));
}

// Shared GLSL lexer/editing helpers for Modern Combat 4 global initializer
// hoisting and PowerVR cross-stage program link reconciliation.
struct GlslToken {
    std::string text;
    size_t start = 0;
    size_t end = 0;
};

std::vector<GlslToken> TokenizeGlsl(const std::string &src) {
    std::vector<GlslToken> tokens;
    size_t pos = 0;
    bool atLineStart = true;
    while(pos < src.size()) {
        const char ch = src[pos];
        if(IsGlslWhitespace(ch)) {
            if(ch == '\n') atLineStart = true;
            ++pos;
            continue;
        }
        if(ch == '/' && pos + 1 < src.size()) {
            if(src[pos + 1] == '/') {
                pos += 2;
                while(pos < src.size() && src[pos] != '\n') ++pos;
                if(pos < src.size()) {
                    ++pos;
                    atLineStart = true;
                }
                continue;
            }
            if(src[pos + 1] == '*') {
                pos += 2;
                while(pos + 1 < src.size() &&
                      !(src[pos] == '*' && src[pos + 1] == '/')) {
                    if(src[pos] == '\n') atLineStart = true;
                    ++pos;
                }
                pos = (pos + 1 < src.size()) ? pos + 2 : src.size();
                continue;
            }
        }
        if(atLineStart && ch == '#') {
            SkipGlslPreprocessorLine(src, pos);
            atLineStart = true;
            continue;
        }
        atLineStart = false;
        if(IsGlslIdentStart(ch)) {
            const size_t start = pos++;
            while(pos < src.size() && IsGlslIdentChar(src[pos])) ++pos;
            tokens.push_back({src.substr(start, pos - start), start, pos});
            continue;
        }
        if((ch >= '0' && ch <= '9') ||
           (ch == '.' && pos + 1 < src.size() &&
            src[pos + 1] >= '0' && src[pos + 1] <= '9')) {
            const size_t start = pos++;
            while(pos < src.size()) {
                const char nc = src[pos];
                if((nc >= '0' && nc <= '9') || nc == '.' ||
                   nc == 'e' || nc == 'E' ||
                   nc == 'x' || nc == 'X' ||
                   (nc >= 'a' && nc <= 'f') || (nc >= 'A' && nc <= 'F') ||
                   nc == 'u' || nc == 'U') {
                    if((nc == 'e' || nc == 'E') && pos + 1 < src.size() &&
                       (src[pos + 1] == '+' || src[pos + 1] == '-')) {
                        pos += 2;
                        continue;
                    }
                    ++pos;
                    continue;
                }
                break;
            }
            tokens.push_back({src.substr(start, pos - start), start, pos});
            continue;
        }
        tokens.push_back({std::string(1, ch), pos, pos + 1});
        ++pos;
    }
    return tokens;
}

std::unordered_set<std::string> CollectGlslMacroNames(const std::string &src) {
    std::unordered_set<std::string> macros;
    size_t pos = 0;
    bool atLineStart = true;
    while(pos < src.size()) {
        const char ch = src[pos];
        if(IsGlslWhitespace(ch)) {
            if(ch == '\n') atLineStart = true;
            ++pos;
            continue;
        }
        if(ch == '/' && pos + 1 < src.size()) {
            if(src[pos + 1] == '/') {
                pos += 2;
                while(pos < src.size() && src[pos] != '\n') ++pos;
                if(pos < src.size()) {
                    ++pos;
                    atLineStart = true;
                }
                continue;
            }
            if(src[pos + 1] == '*') {
                pos += 2;
                while(pos + 1 < src.size() &&
                      !(src[pos] == '*' && src[pos + 1] == '/')) {
                    if(src[pos] == '\n') atLineStart = true;
                    ++pos;
                }
                pos = (pos + 1 < src.size()) ? pos + 2 : src.size();
                continue;
            }
        }
        if(atLineStart && ch == '#') {
            size_t argStart = 0;
            const std::string directive =
                ReadGlslPreprocessorDirective(src, pos, argStart);
            size_t lineEnd = pos;
            SkipGlslPreprocessorLine(src, lineEnd);
            if(directive == "define") {
                size_t p = argStart;
                while(p < lineEnd && (src[p] == ' ' || src[p] == '\t')) ++p;
                const size_t nameStart = p;
                while(p < lineEnd && IsGlslIdentChar(src[p])) ++p;
                if(p > nameStart) {
                    macros.insert(src.substr(nameStart, p - nameStart));
                }
            }
            atLineStart = (lineEnd > pos && src[lineEnd - 1] == '\n');
            pos = lineEnd;
            continue;
        }
        atLineStart = false;
        ++pos;
    }
    return macros;
}

bool IsGlslPrecisionQualifier(const std::string &tok) {
    return tok == "lowp" || tok == "mediump" || tok == "highp";
}

bool IsGlslFloatMathType(const std::string &tok) {
    return tok == "float" || tok == "vec2" || tok == "vec3" || tok == "vec4" ||
           tok == "mat2" || tok == "mat3" || tok == "mat4";
}

bool IsGlslBuiltinValueType(const std::string &tok) {
    return IsGlslFloatMathType(tok) ||
           tok == "int" || tok == "ivec2" || tok == "ivec3" || tok == "ivec4" ||
           tok == "bool" || tok == "bvec2" || tok == "bvec3" || tok == "bvec4";
}

std::string GlslZeroExprForType(const std::string &type) {
    if(type == "float") return "0.0";
    if(type == "vec2") return "vec2(0.0)";
    if(type == "vec3") return "vec3(0.0)";
    if(type == "vec4") return "vec4(0.0)";
    if(type == "int") return "0";
    if(type == "ivec2") return "ivec2(0)";
    if(type == "ivec3") return "ivec3(0)";
    if(type == "ivec4") return "ivec4(0)";
    if(type == "bool") return "false";
    if(type == "bvec2") return "bvec2(false)";
    if(type == "bvec3") return "bvec3(false)";
    if(type == "bvec4") return "bvec4(false)";
    if(type == "mat2") return "mat2(0.0)";
    if(type == "mat3") return "mat3(0.0)";
    if(type == "mat4") return "mat4(0.0)";
    return std::string();
}

int GlslPrecisionRank(const std::string &prec) {
    if(prec == "lowp") return 1;
    if(prec == "mediump") return 2;
    if(prec == "highp") return 3;
    return 0;
}

const char *GlslPrecisionName(int rank) {
    if(rank == 1) return "lowp";
    if(rank == 2) return "mediump";
    if(rank == 3) return "highp";
    return "";
}

bool FindGlslMainBodyBounds(const std::vector<GlslToken> &tokens,
                            size_t &mainStartOffset,
                            size_t &openBraceOffset,
                            size_t &closeBraceOffset) {
    mainStartOffset = std::string::npos;
    openBraceOffset = std::string::npos;
    closeBraceOffset = std::string::npos;
    int braceDepth = 0;
    for(size_t i = 0; i < tokens.size(); ++i) {
        if(tokens[i].text == "{") {
            ++braceDepth;
            continue;
        }
        if(tokens[i].text == "}") {
            if(braceDepth > 0) --braceDepth;
            continue;
        }
        if(braceDepth == 0 && tokens[i].text == "void" &&
           i + 3 < tokens.size() && tokens[i + 1].text == "main" &&
           tokens[i + 2].text == "(") {
            size_t j = i + 3;
            int parenDepth = 1;
            while(j < tokens.size() && parenDepth > 0) {
                if(tokens[j].text == "(") ++parenDepth;
                else if(tokens[j].text == ")") --parenDepth;
                ++j;
            }
            if(parenDepth == 0 && j < tokens.size() &&
               tokens[j].text == "{") {
                const size_t openIdx = j;
                int bodyDepth = 0;
                for(size_t k = openIdx; k < tokens.size(); ++k) {
                    if(tokens[k].text == "{") ++bodyDepth;
                    else if(tokens[k].text == "}") {
                        --bodyDepth;
                        if(bodyDepth == 0) {
                            mainStartOffset = tokens[i].start;
                            openBraceOffset = tokens[openIdx].end;
                            closeBraceOffset = tokens[k].start;
                            return true;
                        }
                    }
                }
            }
        }
    }
    return false;
}

bool ParseSimpleDecimalInt(const std::string &tok, int &out) {
    if(tok.empty()) return false;
    long long val = 0;
    for(char ch : tok) {
        if(ch < '0' || ch > '9') return false;
        val = val * 10 + (ch - '0');
        if(val > 1000000) return false;
    }
    out = static_cast<int>(val);
    return val > 0;
}

struct GlslSpanEdit {
    size_t start = 0;
    size_t end = 0;
    std::string replacement;
};

void ApplyGlslSpanEdits(std::string &src, std::vector<GlslSpanEdit> &edits) {
    if(edits.empty()) return;
    std::sort(edits.begin(), edits.end(),
        [](const GlslSpanEdit &a, const GlslSpanEdit &b) {
            if(a.start != b.start) return a.start > b.start;
            return a.end > b.end;
        });
    size_t lastAppliedStart = std::string::npos;
    for(const GlslSpanEdit &edit : edits) {
        if(edit.start > edit.end || edit.end > src.size()) continue;
        if(edit.end > lastAppliedStart) continue;
        src.replace(edit.start, edit.end - edit.start, edit.replacement);
        lastAppliedStart = edit.start;
    }
}

bool HoistNonConstantGlobalInitializers(std::string &src) {
    if(src.find('=') == std::string::npos || src.find("main") == std::string::npos) {
        return false;
    }
    if(IsGlslES300OrHigher(src)) return false;

    const std::vector<GlslToken> tokens = TokenizeGlsl(src);
    size_t mainStart = 0, mainOpen = 0, mainClose = 0;
    if(!FindGlslMainBodyBounds(tokens, mainStart, mainOpen, mainClose)) {
        return false;
    }

    const std::unordered_set<std::string> macros = CollectGlslMacroNames(src);
    std::unordered_set<std::string> nonConstVars;
    std::unordered_set<std::string> constVars;
    int braceDepth = 0;
    for(size_t i = 0; i < tokens.size(); ++i) {
        if(tokens[i].text == "{") { ++braceDepth; continue; }
        if(tokens[i].text == "}") { if(braceDepth > 0) --braceDepth; continue; }
        if(braceDepth != 0) continue;
        const std::string &t = tokens[i].text;
        if(t == "uniform" || t == "attribute" || t == "varying" || t == "const") {
            const bool isConst = (t == "const");
            size_t j = i + 1;
            while(j < tokens.size() && tokens[j].text != ";") {
                if(IsGlslIdentStart(tokens[j].text[0]) &&
                   !IsGlslPrecisionQualifier(tokens[j].text) &&
                   !IsGlslBuiltinValueType(tokens[j].text)) {
                    if(j + 1 < tokens.size() &&
                       (tokens[j + 1].text == "," ||
                        tokens[j + 1].text == ";" ||
                        tokens[j + 1].text == "=" ||
                        tokens[j + 1].text == "[")) {
                        if(isConst) constVars.insert(tokens[j].text);
                        else nonConstVars.insert(tokens[j].text);
                    }
                }
                ++j;
            }
            i = j;
        }
    }

    std::vector<GlslSpanEdit> edits;
    std::vector<std::string> initStmts;
    braceDepth = 0;
    for(size_t i = 0; i < tokens.size(); ++i) {
        if(tokens[i].text == "{") { ++braceDepth; continue; }
        if(tokens[i].text == "}") { if(braceDepth > 0) --braceDepth; continue; }
        if(braceDepth != 0) continue;

        size_t j = i;
        if(IsGlslPrecisionQualifier(tokens[j].text)) {
            ++j;
            if(j >= tokens.size()) break;
        }
        const std::string &typeTok = tokens[j].text;
        if(!IsGlslBuiltinValueType(typeTok)) {
            if(tokens[i].text == "uniform" || tokens[i].text == "attribute" ||
               tokens[i].text == "varying" || tokens[i].text == "const" ||
               tokens[i].text == "precision" || tokens[i].text == "struct") {
                while(i < tokens.size() && tokens[i].text != ";" &&
                      tokens[i].text != "{") {
                    ++i;
                }
                if(i < tokens.size() && tokens[i].text == "{") {
                    --i;
                }
            }
            continue;
        }
        if(j + 3 >= tokens.size()) continue;
        const GlslToken &nameTok = tokens[j + 1];
        if(!IsGlslIdentStart(nameTok.text[0])) continue;
        if(tokens[j + 2].text != "=") {
            // Skip plain declarations / function definitions.
            continue;
        }
        size_t semi = j + 3;
        int parenDepth = 0;
        bool hasTopComma = false;
        while(semi < tokens.size()) {
            if(tokens[semi].text == "(") ++parenDepth;
            else if(tokens[semi].text == ")") { if(parenDepth > 0) --parenDepth; }
            else if(parenDepth == 0 && tokens[semi].text == ",") {
                hasTopComma = true;
                break;
            } else if(parenDepth == 0 && tokens[semi].text == ";") {
                break;
            } else if(parenDepth == 0 && tokens[semi].text == "{") {
                semi = tokens.size();
                break;
            }
            ++semi;
        }
        if(hasTopComma || semi >= tokens.size() || tokens[semi].text != ";") {
            continue;
        }

        // Determine whether the initializer expression is clearly non-constant.
        bool isNonConstant = false;
        for(size_t k = j + 3; k < semi; ++k) {
            const std::string &tk = tokens[k].text;
            if(!IsGlslIdentStart(tk[0])) continue;
            if(tk == "true" || tk == "false") continue;
            if(IsGlslBuiltinValueType(tk)) continue;
            if(macros.find(tk) != macros.end() ||
               constVars.find(tk) != constVars.end()) {
                continue;
            }
            if(nonConstVars.find(tk) != nonConstVars.end()) {
                isNonConstant = true;
                break;
            }
            if(k + 1 < semi && tokens[k + 1].text == "(") {
                isNonConstant = true;
                break;
            }
        }
        if(isNonConstant) {
            const std::string expr = src.substr(
                tokens[j + 3].start, tokens[semi].start - tokens[j + 3].start);
            edits.push_back({nameTok.end, tokens[semi].start, ""});
            initStmts.push_back("    " + nameTok.text + " = " + expr + ";\n");
            nonConstVars.insert(nameTok.text);
        } else {
            nonConstVars.insert(nameTok.text);
        }
        i = semi;
    }

    if(initStmts.empty()) return false;
    std::string block;
    block.push_back('\n');
    for(const std::string &s : initStmts) block.append(s);
    edits.push_back({mainOpen, mainOpen, std::move(block)});
    ApplyGlslSpanEdits(src, edits);
    return true;
}

std::string StripGlslComments(const std::string &src) {
    std::string out;
    out.reserve(src.size());
    size_t pos = 0;
    while(pos < src.size()) {
        const char ch = src[pos];
        if(ch == '/' && pos + 1 < src.size()) {
            if(src[pos + 1] == '/') {
                pos += 2;
                while(pos < src.size() && src[pos] != '\n') ++pos;
                if(pos < src.size()) {
                    out.push_back('\n');
                    ++pos;
                }
                continue;
            }
            if(src[pos + 1] == '*') {
                pos += 2;
                bool sawNewline = false;
                while(pos + 1 < src.size() &&
                      !(src[pos] == '*' && src[pos + 1] == '/')) {
                    if(src[pos] == '\n') {
                        out.push_back('\n');
                        sawNewline = true;
                    }
                    ++pos;
                }
                if(pos + 1 < src.size()) {
                    pos += 2;
                } else {
                    pos = src.size();
                }
                if(!sawNewline) out.push_back(' ');
                continue;
            }
        }
        out.push_back(ch);
        ++pos;
    }
    return out;
}

bool PatchFragmentShaderShadowSamplers(std::string &src, bool isFragment);

bool GlslContainsIdentifier(const std::string &src, const char *ident) {
    const size_t len = strlen(ident);
    size_t pos = 0;
    while((pos = src.find(ident, pos)) != std::string::npos) {
        const bool leftOk = (pos == 0) || !IsGlslIdentChar(src[pos - 1]);
        const bool rightOk = (pos + len >= src.size()) ||
                             !IsGlslIdentChar(src[pos + len]);
        if(leftOk && rightOk) return true;
        pos += len;
    }
    return false;
}

bool GlslHasExtensionDirective(const std::string &src, const char *extName) {
    const size_t extLen = strlen(extName);
    size_t pos = 0;
    bool atLineStart = true;
    while(pos < src.size()) {
        const char ch = src[pos];
        if(atLineStart && ch == '#') {
            size_t argStart = 0;
            const std::string directive =
                ReadGlslPreprocessorDirective(src, pos, argStart);
            if(directive == "extension") {
                size_t lineEnd = pos;
                SkipGlslPreprocessorLine(src, lineEnd);
                const std::string line = src.substr(argStart, lineEnd - argStart);
                size_t found = line.find(extName);
                while(found != std::string::npos) {
                    const bool leftOk = (found == 0) ||
                        !IsGlslIdentChar(line[found - 1]);
                    const bool rightOk = (found + extLen >= line.size()) ||
                        !IsGlslIdentChar(line[found + extLen]);
                    if(leftOk && rightOk) return true;
                    found = line.find(extName, found + extLen);
                }
                pos = lineEnd;
                atLineStart = true;
                continue;
            }
        }
        if(ch == '\n') atLineStart = true;
        else if(!IsGlslWhitespace(ch)) atLineStart = false;
        ++pos;
    }
    return false;
}

bool EnsureGlslExtensionEnabled(std::string &src, const char *extName) {
    if(GlslHasExtensionDirective(src, extName)) return false;
    const size_t insertPos = FindGlslExtensionInsertPos(src);
    std::string directive = "#extension ";
    directive += extName;
    directive += " : enable\n";
    if(insertPos > 0 && src[insertPos - 1] != '\n') {
        directive.insert(directive.begin(), '\n');
    }
    src.insert(insertPos, directive);
    return true;
}

bool DeduplicateGlslExtensions(std::string &src) {
    if(src.find("#extension") == std::string::npos) return false;
    std::unordered_set<std::string> seen;
    std::string out;
    out.reserve(src.size());
    bool modified = false;
    int condDepth = 0;
    size_t pos = 0;
    while(pos < src.size()) {
        size_t lineEnd = src.find('\n', pos);
        const bool hasNewline = (lineEnd != std::string::npos);
        const size_t segEnd = hasNewline ? lineEnd : src.size();
        const std::string line = src.substr(pos, segEnd - pos);

        size_t i = 0;
        while(i < line.size() && (line[i] == ' ' || line[i] == '\t')) ++i;
        bool dropLine = false;
        if(i < line.size() && line[i] == '#') {
            size_t d = i + 1;
            while(d < line.size() && (line[d] == ' ' || line[d] == '\t')) ++d;
            size_t dEnd = d;
            while(dEnd < line.size() && IsGlslIdentChar(line[dEnd])) ++dEnd;
            const std::string directive = line.substr(d, dEnd - d);
            if(directive == "if" || directive == "ifdef" || directive == "ifndef") {
                ++condDepth;
            } else if(directive == "endif") {
                if(condDepth > 0) --condDepth;
            } else if(directive == "extension" && condDepth == 0) {
                size_t n = dEnd;
                while(n < line.size() && (line[n] == ' ' || line[n] == '\t')) ++n;
                size_t nEnd = n;
                while(nEnd < line.size() && IsGlslIdentChar(line[nEnd])) ++nEnd;
                if(nEnd > n) {
                    const std::string extName = line.substr(n, nEnd - n);
                    if(extName != "all" && !seen.insert(extName).second) {
                        dropLine = true;
                        modified = true;
                    }
                }
            }
        }
        if(!dropLine) {
            out.append(line);
        }
        if(hasNewline) {
            out.push_back('\n');
            pos = lineEnd + 1;
        } else {
            break;
        }
    }
    if(modified) src.swap(out);
    return modified;
}

bool NormalizeGlslVersionDirective(std::string &src) {
    size_t pos = 0;
    bool modified = false;
    while(pos < src.size()) {
        size_t lineEnd = src.find('\n', pos);
        if(lineEnd == std::string::npos) lineEnd = src.size();
        size_t p = pos;
        while(p < lineEnd && (src[p] == ' ' || src[p] == '\t')) ++p;
        if(p < lineEnd && src[p] == '#') {
            size_t d = p + 1;
            while(d < lineEnd && (src[d] == ' ' || src[d] == '\t')) ++d;
            if(src.compare(d, 7, "version") == 0 &&
               (d + 7 >= lineEnd || IsGlslWhitespace(src[d + 7]))) {
                size_t a = d + 7;
                while(a < lineEnd && (src[a] == ' ' || src[a] == '\t')) ++a;
                size_t numEnd = a;
                while(numEnd < lineEnd && src[numEnd] >= '0' && src[numEnd] <= '9')
                    ++numEnd;
                const std::string verNum = src.substr(a, numEnd - a);
                size_t restStart = numEnd;
                while(restStart < lineEnd &&
                      (src[restStart] == ' ' || src[restStart] == '\t'))
                    ++restStart;
                size_t restEnd = lineEnd;
                while(restEnd > restStart &&
                      (src[restEnd - 1] == ' ' || src[restEnd - 1] == '\t' ||
                       src[restEnd - 1] == '\r'))
                    --restEnd;
                const std::string tail = src.substr(restStart, restEnd - restStart);
                if((verNum == "100" && tail == "es") || verNum == "120") {
                    const std::string replacement = "#version 100";
                    src.replace(p, restEnd - p, replacement);
                    modified = true;
                    break;
                }
            }
            break;
        }
        if(p < lineEnd) break;
        pos = lineEnd + 1;
    }
    return modified;
}

bool ReconcileFragColorAndFragData(std::string &src) {
    if(IsGlslES300OrHigher(src)) return false;
    const bool hasFragColor = GlslContainsIdentifier(src, "gl_FragColor");
    const bool hasFragData = GlslContainsIdentifier(src, "gl_FragData");
    if(!hasFragData) return false;

    // Scan for gl_FragData[N] indices outside preprocessor/strings.
    bool usesNonZeroIndex = false;
    std::vector<std::pair<size_t, size_t>> zeroRanges;
    size_t pos = 0;
    bool atLineStart = true;
    while(pos < src.size()) {
        const char ch = src[pos];
        if(ch == '\n') { atLineStart = true; ++pos; continue; }
        if(atLineStart && ch == '#') {
            while(pos < src.size() && src[pos] != '\n') ++pos;
            continue;
        }
        if(!IsGlslWhitespace(ch)) atLineStart = false;
        if(ch == '"') {
            ++pos;
            while(pos < src.size() && src[pos] != '"') {
                if(src[pos] == '\\' && pos + 1 < src.size()) pos += 2;
                else ++pos;
            }
            if(pos < src.size()) ++pos;
            continue;
        }
        if(IsGlslIdentStart(ch)) {
            const size_t start = pos;
            ++pos;
            while(pos < src.size() && IsGlslIdentChar(src[pos])) ++pos;
            if(pos - start == 11 &&
               src.compare(start, 11, "gl_FragData") == 0) {
                size_t p = pos;
                while(p < src.size() && IsGlslWhitespace(src[p])) ++p;
                if(p < src.size() && src[p] == '[') {
                    ++p;
                    while(p < src.size() && IsGlslWhitespace(src[p])) ++p;
                    size_t idxStart = p;
                    while(p < src.size() && src[p] >= '0' && src[p] <= '9') ++p;
                    size_t idxEnd = p;
                    while(p < src.size() && IsGlslWhitespace(src[p])) ++p;
                    if(p < src.size() && src[p] == ']' && idxEnd > idxStart) {
                        const std::string idxText =
                            src.substr(idxStart, idxEnd - idxStart);
                        if(idxText == "0") {
                            zeroRanges.push_back({start, p + 1});
                        } else {
                            usesNonZeroIndex = true;
                        }
                        pos = p + 1;
                        continue;
                    }
                }
                usesNonZeroIndex = true;
            }
            continue;
        }
        ++pos;
    }

    if(usesNonZeroIndex) {
        return EnsureGlslExtensionEnabled(src, "GL_EXT_draw_buffers");
    }
    if(hasFragColor && !zeroRanges.empty()) {
        for(auto it = zeroRanges.rbegin(); it != zeroRanges.rend(); ++it) {
            src.replace(it->first, it->second - it->first, "gl_FragColor");
        }
        return true;
    }
    return false;
}

bool RenameReservedMetalKeywords(std::string &src) {
    if(IsGlslES300OrHigher(src)) return false;
    static const char *const kReservedKeywords[] = {
        "sample", "half", "filter", "input", "output", "texture",
        "centroid", "flat", "smooth", "common", "active"
    };
    auto isReserved = [](const std::string &tok) -> bool {
        for(const char *kw : kReservedKeywords) {
            if(tok == kw) return true;
        }
        return false;
    };

    // Quick pre-check to avoid tokenizing clean shaders.
    bool anyCandidate = false;
    for(const char *kw : kReservedKeywords) {
        if(GlslContainsIdentifier(src, kw)) {
            anyCandidate = true;
            break;
        }
    }
    if(!anyCandidate) return false;

    // Collect uniform/attribute/varying names so cross-stage linkage and
    // glGetUniformLocation/glGetAttribLocation names stay untouched.
    const std::vector<GlslToken> tokens = TokenizeGlsl(src);
    std::unordered_set<std::string> interfaceNames;
    int braceDepth = 0;
    for(size_t i = 0; i < tokens.size(); ++i) {
        if(tokens[i].text == "{") { ++braceDepth; continue; }
        if(tokens[i].text == "}") { if(braceDepth > 0) --braceDepth; continue; }
        if(braceDepth != 0) continue;
        const std::string &t = tokens[i].text;
        if(t == "uniform" || t == "attribute" || t == "varying") {
            size_t j = i + 1;
            if(j < tokens.size() && IsGlslPrecisionQualifier(tokens[j].text))
                ++j;
            if(j < tokens.size() && IsGlslIdentStart(tokens[j].text[0]))
                ++j; // skip type
            while(j < tokens.size() && tokens[j].text != ";") {
                if(IsGlslIdentStart(tokens[j].text[0])) {
                    interfaceNames.insert(tokens[j].text);
                }
                while(j < tokens.size() && tokens[j].text != "," &&
                      tokens[j].text != ";") {
                    ++j;
                }
                if(j < tokens.size() && tokens[j].text == ",") ++j;
            }
            i = j;
        }
    }

    // Token-aware whole-word replacement skipping preprocessor directives and
    // string literals (comments are already stripped).
    std::string out;
    out.reserve(src.size() + 32);
    bool modified = false;
    size_t pos = 0;
    bool atLineStart = true;
    while(pos < src.size()) {
        const char ch = src[pos];
        if(ch == '\n') {
            out.push_back(ch);
            atLineStart = true;
            ++pos;
            continue;
        }
        if(atLineStart && ch == '#') {
            const size_t start = pos;
            while(pos < src.size() && src[pos] != '\n') ++pos;
            out.append(src, start, pos - start);
            continue;
        }
        if(!IsGlslWhitespace(ch)) atLineStart = false;
        if(ch == '"') {
            const size_t start = pos;
            ++pos;
            while(pos < src.size() && src[pos] != '"') {
                if(src[pos] == '\\' && pos + 1 < src.size()) pos += 2;
                else ++pos;
            }
            if(pos < src.size()) ++pos;
            out.append(src, start, pos - start);
            continue;
        }
        if(IsGlslIdentStart(ch)) {
            const size_t start = pos;
            ++pos;
            while(pos < src.size() && IsGlslIdentChar(src[pos])) ++pos;
            const std::string ident = src.substr(start, pos - start);
            if(isReserved(ident) && interfaceNames.find(ident) == interfaceNames.end()) {
                out.append("_lc32_kw_");
                out.append(ident);
                modified = true;
            } else {
                out.append(ident);
            }
            continue;
        }
        out.push_back(ch);
        ++pos;
    }
    if(modified) src.swap(out);
    return modified;
}

bool PatchGlslShaderSource(std::string &source, bool isFragment) {
    std::string stripped = StripGlslComments(source);
    bool modified = (stripped != source);
    if(modified) source.swap(stripped);
    modified = NormalizeGlslVersionDirective(source) || modified;
    modified = HoistGlslExtensions(source) || modified;
    modified = DeduplicateGlslExtensions(source) || modified;
    if(isFragment) {
        if(!IsGlslES300OrHigher(source) &&
           (GlslContainsIdentifier(source, "dFdx") ||
            GlslContainsIdentifier(source, "dFdy") ||
            GlslContainsIdentifier(source, "fwidth"))) {
            modified = EnsureGlslExtensionEnabled(source,
                "GL_OES_standard_derivatives") || modified;
        }
        if(GlslContainsIdentifier(source, "gl_LastFragData")) {
            modified = EnsureGlslExtensionEnabled(source,
                "GL_EXT_shader_framebuffer_fetch") || modified;
        }
        modified = ReconcileFragColorAndFragData(source) || modified;
        modified = PatchFragmentShaderPrecision(source) || modified;
    }
    if(!ContextSupportsShadowSamplers()) {
        modified = PatchFragmentShaderShadowSamplers(source, isFragment) ||
                   modified;
    }
    modified = PatchGlslTextureLodAnd3D(source, isFragment) || modified;
    modified = HoistNonConstantGlobalInitializers(source) || modified;
    modified = RenameReservedMetalKeywords(source) || modified;
    return modified;
}

struct GlslVarDeclInfo {
    std::string qualifier;
    std::string precision;
    std::string type;
    std::string name;
    std::string arraySpec;
    int arraySize = -1;
    size_t qualifierEnd = 0;
    size_t precStart = std::string::npos;
    size_t precEnd = std::string::npos;
    size_t arrayDigitsStart = std::string::npos;
    size_t arrayDigitsEnd = std::string::npos;
    bool isMultiDecl = false;
};

struct GlslStructFieldInfo {
    std::string name;
    std::string fullText;
};

struct GlslStructDefInfo {
    std::string name;
    size_t bodyStart = 0;
    size_t bodyEnd = 0;
    std::vector<GlslStructFieldInfo> fields;
};

std::string TrimGlslString(const std::string &s) {
    size_t start = 0;
    while(start < s.size() && IsGlslWhitespace(s[start])) ++start;
    size_t end = s.size();
    while(end > start && IsGlslWhitespace(s[end - 1])) --end;
    return s.substr(start, end - start);
}

void ParseGlslTopLevelDecls(
        const std::string &src,
        const std::vector<GlslToken> &tokens,
        std::vector<GlslVarDeclInfo> &varyings,
        std::vector<GlslVarDeclInfo> &uniforms,
        std::vector<GlslStructDefInfo> &structs,
        std::string &defaultFloatPrecision) {
    varyings.clear();
    uniforms.clear();
    structs.clear();
    defaultFloatPrecision.clear();

    int braceDepth = 0;
    for(size_t i = 0; i < tokens.size(); ++i) {
        if(tokens[i].text == "{") { ++braceDepth; continue; }
        if(tokens[i].text == "}") { if(braceDepth > 0) --braceDepth; continue; }
        if(braceDepth != 0) continue;

        if(tokens[i].text == "precision" && i + 3 < tokens.size() &&
           IsGlslPrecisionQualifier(tokens[i + 1].text) &&
           tokens[i + 2].text == "float" && tokens[i + 3].text == ";") {
            defaultFloatPrecision = tokens[i + 1].text;
            i += 3;
            continue;
        }

        if(tokens[i].text == "struct" && i + 2 < tokens.size() &&
           IsGlslIdentStart(tokens[i + 1].text[0]) &&
           tokens[i + 2].text == "{") {
            const std::string structName = tokens[i + 1].text;
            const size_t openIdx = i + 2;
            int sDepth = 0;
            size_t closeIdx = tokens.size();
            bool hasNestedBrace = false;
            for(size_t k = openIdx; k < tokens.size(); ++k) {
                if(tokens[k].text == "{") {
                    ++sDepth;
                    if(sDepth > 1) hasNestedBrace = true;
                } else if(tokens[k].text == "}") {
                    --sDepth;
                    if(sDepth == 0) {
                        closeIdx = k;
                        break;
                    }
                }
            }
            if(closeIdx < tokens.size() && !hasNestedBrace) {
                const size_t bodyStart = tokens[openIdx].end;
                const size_t bodyEnd = tokens[closeIdx].start;
                const std::string rawBody =
                    src.substr(bodyStart, bodyEnd - bodyStart);
                if(rawBody.find('#') == std::string::npos) {
                    GlslStructDefInfo def;
                    def.name = structName;
                    def.bodyStart = bodyStart;
                    def.bodyEnd = bodyEnd;
                    size_t fieldStartTok = openIdx + 1;
                    bool validFields = true;
                    for(size_t k = openIdx + 1; k < closeIdx; ++k) {
                        if(tokens[k].text == ";") {
                            if(k <= fieldStartTok) {
                                validFields = false;
                                break;
                            }
                            bool hasComma = false;
                            size_t nameTokIdx = k - 1;
                            for(size_t m = fieldStartTok; m < k; ++m) {
                                if(tokens[m].text == ",") hasComma = true;
                            }
                            if(hasComma) {
                                validFields = false;
                                break;
                            }
                            // Walk backwards past optional [N]
                            if(nameTokIdx > fieldStartTok &&
                               tokens[nameTokIdx].text == "]") {
                                while(nameTokIdx > fieldStartTok &&
                                      tokens[nameTokIdx].text != "[") {
                                    --nameTokIdx;
                                }
                                if(nameTokIdx > fieldStartTok) --nameTokIdx;
                            }
                            if(!IsGlslIdentStart(tokens[nameTokIdx].text[0])) {
                                validFields = false;
                                break;
                            }
                            const std::string fieldText = TrimGlslString(
                                src.substr(tokens[fieldStartTok].start,
                                           tokens[k].start -
                                               tokens[fieldStartTok].start));
                            def.fields.push_back(
                                {tokens[nameTokIdx].text, fieldText});
                            fieldStartTok = k + 1;
                        }
                    }
                    if(validFields && !def.fields.empty()) {
                        structs.push_back(std::move(def));
                    }
                }
            }
            if(closeIdx < tokens.size()) i = closeIdx;
            continue;
        }

        size_t qualIdx = i;
        if(tokens[qualIdx].text == "invariant" && qualIdx + 1 < tokens.size()) {
            ++qualIdx;
        }
        const std::string &qual = tokens[qualIdx].text;
        if(qual != "varying" && qual != "uniform") continue;

        size_t j = qualIdx + 1;
        std::string prec;
        size_t precStart = std::string::npos;
        size_t precEnd = std::string::npos;
        if(j < tokens.size() && IsGlslPrecisionQualifier(tokens[j].text)) {
            prec = tokens[j].text;
            precStart = tokens[j].start;
            precEnd = tokens[j].end;
            ++j;
        }
        if(j >= tokens.size() || !IsGlslIdentStart(tokens[j].text[0])) continue;
        const std::string typeTok = tokens[j].text;
        ++j;
        if(j >= tokens.size()) continue;

        size_t semi = j;
        size_t topCommaCount = 0;
        int bracketDepth = 0;
        while(semi < tokens.size() && tokens[semi].text != ";") {
            if(tokens[semi].text == "[") ++bracketDepth;
            else if(tokens[semi].text == "]") {
                if(bracketDepth > 0) --bracketDepth;
            } else if(tokens[semi].text == "," && bracketDepth == 0) {
                ++topCommaCount;
            }
            ++semi;
        }
        if(semi >= tokens.size()) continue;
        const bool isMulti = (topCommaCount > 0);

        size_t d = j;
        while(d < semi) {
            if(!IsGlslIdentStart(tokens[d].text[0])) {
                ++d;
                continue;
            }
            GlslVarDeclInfo info;
            info.qualifier = qual;
            info.precision = prec;
            info.type = typeTok;
            info.name = tokens[d].text;
            info.qualifierEnd = tokens[qualIdx].end;
            info.precStart = precStart;
            info.precEnd = precEnd;
            info.isMultiDecl = isMulti;
            ++d;
            if(d < semi && tokens[d].text == "[") {
                const size_t openBracket = tokens[d].start;
                ++d;
                if(d + 1 < semi && tokens[d + 1].text == "]") {
                    int parsed = -1;
                    if(ParseSimpleDecimalInt(tokens[d].text, parsed)) {
                        info.arraySize = parsed;
                        info.arrayDigitsStart = tokens[d].start;
                        info.arrayDigitsEnd = tokens[d].end;
                    }
                    info.arraySpec = src.substr(
                        openBracket, tokens[d + 1].end - openBracket);
                    d += 2;
                } else {
                    while(d < semi && tokens[d].text != "]") ++d;
                    if(d < semi) {
                        info.arraySpec = src.substr(
                            openBracket, tokens[d].end - openBracket);
                        ++d;
                    }
                }
            }
            if(qual == "varying") varyings.push_back(std::move(info));
            else uniforms.push_back(std::move(info));
            while(d < semi && tokens[d].text != ",") ++d;
            if(d < semi && tokens[d].text == ",") ++d;
        }
        i = semi;
    }
}

void ReconcileProgramShadersBeforeLink(GLuint program) {
    if(!program || CurrentContextIsES1() || !glIsProgram(program)) return;
    GLint attachedCount = 0;
    glGetProgramiv(program, GL_ATTACHED_SHADERS, &attachedCount);
    if(attachedCount < 2) return;
    std::vector<GLuint> attached(static_cast<size_t>(attachedCount), 0);
    GLsizei returnedCount = 0;
    glGetAttachedShaders(program, attachedCount, &returnedCount,
        attached.data());
    GLuint vs = 0;
    GLuint fs = 0;
    for(GLsizei i = 0; i < returnedCount; ++i) {
        GLint stype = 0;
        glGetShaderiv(attached[i], GL_SHADER_TYPE, &stype);
        if(stype == GL_VERTEX_SHADER && !vs) vs = attached[i];
        else if(stype == GL_FRAGMENT_SHADER && !fs) fs = attached[i];
    }
    if(!vs || !fs) return;

    GLenum vsType = 0, fsType = 0;
    std::string origVsSrc, origFsSrc;
    if(!LookupTrackedShaderSource(vs, vsType, origVsSrc) ||
       !LookupTrackedShaderSource(fs, fsType, origFsSrc)) {
        return;
    }
    if(IsGlslES300OrHigher(origVsSrc) || IsGlslES300OrHigher(origFsSrc)) {
        return;
    }

    std::string vsSrc = origVsSrc;
    std::string fsSrc = origFsSrc;
    bool vsModified = false;
    bool fsModified = false;

    const std::vector<GlslToken> vsTokens = TokenizeGlsl(vsSrc);
    const std::vector<GlslToken> fsTokens = TokenizeGlsl(fsSrc);
    std::vector<GlslVarDeclInfo> vsVaryings, vsUniforms, fsVaryings, fsUniforms;
    std::vector<GlslStructDefInfo> vsStructs, fsStructs;
    std::string vsDefaultFloatPrec, fsDefaultFloatPrec;
    ParseGlslTopLevelDecls(vsSrc, vsTokens, vsVaryings, vsUniforms, vsStructs,
        vsDefaultFloatPrec);
    ParseGlslTopLevelDecls(fsSrc, fsTokens, fsVaryings, fsUniforms, fsStructs,
        fsDefaultFloatPrec);

    std::unordered_set<std::string> vsStructNames;
    for(const auto &s : vsStructs) vsStructNames.insert(s.name);
    std::unordered_set<std::string> fsStructNames;
    for(const auto &s : fsStructs) fsStructNames.insert(s.name);

    std::vector<GlslSpanEdit> vsEdits;
    std::vector<GlslSpanEdit> fsEdits;

    // 1. Cross-stage uniform struct field-union.
    std::unordered_set<std::string> uniformTypes;
    for(const auto &u : vsUniforms) uniformTypes.insert(u.type);
    for(const auto &u : fsUniforms) uniformTypes.insert(u.type);
    for(const auto &vsStruct : vsStructs) {
        if(uniformTypes.find(vsStruct.name) == uniformTypes.end()) continue;
        auto fsIt = std::find_if(fsStructs.begin(), fsStructs.end(),
            [&](const GlslStructDefInfo &s) { return s.name == vsStruct.name; });
        if(fsIt == fsStructs.end()) continue;

        std::unordered_set<std::string> vsFieldNames, fsFieldNames;
        for(const auto &f : vsStruct.fields) vsFieldNames.insert(f.name);
        for(const auto &f : fsIt->fields) fsFieldNames.insert(f.name);

        bool differs = false;
        std::vector<GlslStructFieldInfo> unified = vsStruct.fields;
        for(const auto &f : fsIt->fields) {
            if(vsFieldNames.find(f.name) == vsFieldNames.end()) {
                unified.push_back(f);
                differs = true;
            }
        }
        for(const auto &f : vsStruct.fields) {
            if(fsFieldNames.find(f.name) == fsFieldNames.end()) {
                differs = true;
                break;
            }
        }
        if(differs) {
            std::string body("\n");
            for(const auto &f : unified) {
                body.append("    ");
                body.append(f.fullText);
                body.append(";\n");
            }
            vsEdits.push_back({vsStruct.bodyStart, vsStruct.bodyEnd, body});
            fsEdits.push_back({fsIt->bodyStart, fsIt->bodyEnd, body});
            vsModified = true;
            fsModified = true;
        }
    }

    // 2. Cross-stage uniform array max-size promotion & precision reconciliation.
    const std::unordered_set<std::string> vsMacros =
        CollectGlslMacroNames(vsSrc);
    const std::unordered_set<std::string> fsMacros =
        CollectGlslMacroNames(fsSrc);
    const bool precisionMacrosDefined =
        vsMacros.count("lowp") || vsMacros.count("mediump") ||
        vsMacros.count("highp") ||
        fsMacros.count("lowp") || fsMacros.count("mediump") ||
        fsMacros.count("highp");

    std::unordered_map<std::string, const GlslVarDeclInfo *> vsUniformMap;
    for(const auto &u : vsUniforms) vsUniformMap[u.name] = &u;
    for(const auto &fsU : fsUniforms) {
        auto it = vsUniformMap.find(fsU.name);
        if(it == vsUniformMap.end()) continue;
        const GlslVarDeclInfo &vsU = *it->second;

        // Uniform array max-size promotion.
        if(vsU.arraySize > 0 && fsU.arraySize > 0 &&
           vsU.arraySize != fsU.arraySize &&
           vsU.arrayDigitsStart != std::string::npos &&
           fsU.arrayDigitsStart != std::string::npos) {
            const int maxSize = std::max(vsU.arraySize, fsU.arraySize);
            const std::string sizeStr = std::to_string(maxSize);
            if(vsU.arraySize < maxSize) {
                vsEdits.push_back(
                    {vsU.arrayDigitsStart, vsU.arrayDigitsEnd, sizeStr});
                vsModified = true;
            } else {
                fsEdits.push_back(
                    {fsU.arrayDigitsStart, fsU.arrayDigitsEnd, sizeStr});
                fsModified = true;
            }
        }

        // Uniform precision reconciliation (guarding against Real Racing 3
        // #define lowp / #define mediump macros).
        if(!precisionMacrosDefined && vsU.type == fsU.type &&
           IsGlslFloatMathType(vsU.type)) {
            const int vsEffRank = !vsU.precision.empty()
                ? GlslPrecisionRank(vsU.precision)
                : (!vsDefaultFloatPrec.empty()
                    ? GlslPrecisionRank(vsDefaultFloatPrec)
                    : 3); // GLSL ES vertex default is highp.
            const int fsEffRank = !fsU.precision.empty()
                ? GlslPrecisionRank(fsU.precision)
                : (!fsDefaultFloatPrec.empty()
                    ? GlslPrecisionRank(fsDefaultFloatPrec)
                    : 0);
            if(vsEffRank > 0 && fsEffRank > 0 && vsEffRank != fsEffRank) {
                const int targetRank = std::max(vsEffRank, fsEffRank);
                const char *targetPrec = GlslPrecisionName(targetRank);
                if(vsEffRank < targetRank) {
                    if(vsU.precStart != std::string::npos) {
                        vsEdits.push_back(
                            {vsU.precStart, vsU.precEnd, targetPrec});
                        vsModified = true;
                    } else if(!vsU.isMultiDecl) {
                        vsEdits.push_back({vsU.qualifierEnd, vsU.qualifierEnd,
                            std::string(" ") + targetPrec});
                        vsModified = true;
                    }
                }
                if(fsEffRank < targetRank) {
                    if(fsU.precStart != std::string::npos) {
                        fsEdits.push_back(
                            {fsU.precStart, fsU.precEnd, targetPrec});
                        fsModified = true;
                    } else if(!fsU.isMultiDecl) {
                        fsEdits.push_back({fsU.qualifierEnd, fsU.qualifierEnd,
                            std::string(" ") + targetPrec});
                        fsModified = true;
                    }
                }
            }
        }
    }

    // 2b. Cross-stage varying precision reconciliation (matching uniforms).
    if(!precisionMacrosDefined) {
        std::unordered_map<std::string, const GlslVarDeclInfo *> vsVaryingPrecMap;
        for(const auto &v : vsVaryings) vsVaryingPrecMap[v.name] = &v;
        for(const auto &fsV : fsVaryings) {
            auto it = vsVaryingPrecMap.find(fsV.name);
            if(it == vsVaryingPrecMap.end()) continue;
            const GlslVarDeclInfo &vsV = *it->second;
            if(vsV.type != fsV.type || !IsGlslFloatMathType(vsV.type)) continue;
            const int vsEffRank = !vsV.precision.empty()
                ? GlslPrecisionRank(vsV.precision)
                : (!vsDefaultFloatPrec.empty()
                    ? GlslPrecisionRank(vsDefaultFloatPrec)
                    : 3); // GLSL ES vertex default is highp.
            const int fsEffRank = !fsV.precision.empty()
                ? GlslPrecisionRank(fsV.precision)
                : (!fsDefaultFloatPrec.empty()
                    ? GlslPrecisionRank(fsDefaultFloatPrec)
                    : 0);
            if(vsEffRank > 0 && fsEffRank > 0 && vsEffRank != fsEffRank) {
                const int targetRank = std::max(vsEffRank, fsEffRank);
                const char *targetPrec = GlslPrecisionName(targetRank);
                if(vsEffRank < targetRank) {
                    if(vsV.precStart != std::string::npos) {
                        vsEdits.push_back(
                            {vsV.precStart, vsV.precEnd, targetPrec});
                        vsModified = true;
                    } else if(!vsV.isMultiDecl) {
                        vsEdits.push_back({vsV.qualifierEnd, vsV.qualifierEnd,
                            std::string(" ") + targetPrec});
                        vsModified = true;
                    }
                }
                if(fsEffRank < targetRank) {
                    if(fsV.precStart != std::string::npos) {
                        fsEdits.push_back(
                            {fsV.precStart, fsV.precEnd, targetPrec});
                        fsModified = true;
                    } else if(!fsV.isMultiDecl) {
                        fsEdits.push_back({fsV.qualifierEnd, fsV.qualifierEnd,
                            std::string(" ") + targetPrec});
                        fsModified = true;
                    }
                }
            }
        }
    }

    // 3. Fragment-only varying auto-injection into VS (Gangstar Vegas).
    std::unordered_set<std::string> vsVaryingNames;
    for(const auto &v : vsVaryings) vsVaryingNames.insert(v.name);
    std::string injectedDecls;
    std::string injectedInits;
    for(const auto &fv : fsVaryings) {
        if(vsVaryingNames.find(fv.name) != vsVaryingNames.end()) continue;
        if(!fv.arraySpec.empty() && fv.arraySize <= 0) continue;
        const bool isBuiltin = IsGlslBuiltinValueType(fv.type);
        if(!isBuiltin && vsStructNames.find(fv.type) == vsStructNames.end()) {
            continue;
        }
        const std::string zeroExpr = GlslZeroExprForType(fv.type);
        if(zeroExpr.empty()) continue;

        injectedDecls.append("varying ");
        if(!fv.precision.empty()) {
            injectedDecls.append(fv.precision);
            injectedDecls.push_back(' ');
        }
        injectedDecls.append(fv.type);
        injectedDecls.push_back(' ');
        injectedDecls.append(fv.name);
        injectedDecls.append(fv.arraySpec);
        injectedDecls.append(";\n");

        if(fv.arraySize > 16) {
            injectedInits.append("    for (int _lc32_i = 0; _lc32_i < ");
            injectedInits.append(std::to_string(fv.arraySize));
            injectedInits.append("; ++_lc32_i) ");
            injectedInits.append(fv.name);
            injectedInits.append("[_lc32_i] = ");
            injectedInits.append(zeroExpr);
            injectedInits.append(";\n");
        } else if(fv.arraySize > 0) {
            for(int idx = 0; idx < fv.arraySize; ++idx) {
                injectedInits.append("    ");
                injectedInits.append(fv.name);
                injectedInits.push_back('[');
                injectedInits.append(std::to_string(idx));
                injectedInits.append("] = ");
                injectedInits.append(zeroExpr);
                injectedInits.append(";\n");
            }
        } else if(fv.arraySpec.empty()) {
            injectedInits.append("    ");
            injectedInits.append(fv.name);
            injectedInits.append(" = ");
            injectedInits.append(zeroExpr);
            injectedInits.append(";\n");
        }
        vsVaryingNames.insert(fv.name);
    }

    if(!injectedDecls.empty()) {
        size_t mainStart = 0, mainOpen = 0, mainClose = 0;
        if(FindGlslMainBodyBounds(vsTokens, mainStart, mainOpen, mainClose)) {
            vsEdits.push_back({mainStart, mainStart, injectedDecls});
            if(!injectedInits.empty()) {
                vsEdits.push_back({mainClose, mainClose, injectedInits});
            }
            vsModified = true;
        }
    }

    if(!vsModified && !fsModified) return;

    ApplyGlslSpanEdits(vsSrc, vsEdits);
    ApplyGlslSpanEdits(fsSrc, fsEdits);

    auto uploadAndCompile = [](GLuint shader, const std::string &src) -> bool {
        const GLchar *ptr = src.c_str();
        const GLint len = static_cast<GLint>(src.size());
        glShaderSource(shader, 1, &ptr, &len);
        glCompileShader(shader);
        GLint status = GL_FALSE;
        glGetShaderiv(shader, GL_COMPILE_STATUS, &status);
        return status == GL_TRUE;
    };

    bool vsOk = true;
    bool fsOk = true;
    if(vsModified) vsOk = uploadAndCompile(vs, vsSrc);
    if(fsModified) fsOk = uploadAndCompile(fs, fsSrc);

    if(!vsOk || !fsOk) {
        // Roll back both stages to original sources if reconciliation failed.
        if(vsModified) (void)uploadAndCompile(vs, origVsSrc);
        if(fsModified) (void)uploadAndCompile(fs, origFsSrc);
        return;
    }

    if(vsModified) RecordTrackedShaderSource(vs, GL_VERTEX_SHADER, vsSrc);
    if(fsModified) RecordTrackedShaderSource(fs, GL_FRAGMENT_SHADER, fsSrc);
}

void LinkProgramWithOptionalReverseAttribs(GLuint program) {
    ReconcileProgramShadersBeforeLink(program);
    glLinkProgram(program);
    if(!ReverseAttribLocationsEnabled() || !program ||
       CurrentContextIsES1() || !glIsProgram(program)) {
        return;
    }
    GLint linkStatus = GL_FALSE;
    glGetProgramiv(program, GL_LINK_STATUS, &linkStatus);
    if(linkStatus == GL_FALSE) return;
    GLint activeCount = 0;
    glGetProgramiv(program, GL_ACTIVE_ATTRIBUTES, &activeCount);
    if(activeCount <= 1) return;
    GLint maxNameLen = 0;
    glGetProgramiv(program, GL_ACTIVE_ATTRIBUTE_MAX_LENGTH, &maxNameLen);
    if(maxNameLen <= 0) return;
    GLint maxAttribs = 0;
    glGetIntegerv(GL_MAX_VERTEX_ATTRIBS, &maxAttribs);

    struct AttribEntry {
        std::string name;
        GLuint slots;
    };
    std::vector<GLchar> nameBuf(static_cast<size_t>(maxNameLen) + 1);
    std::vector<AttribEntry> otherAttribs;
    AttribEntry posAttrib = {};
    GLuint totalSlots = 0;
    for(GLint i = 0; i < activeCount; ++i) {
        GLsizei len = 0;
        GLint size = 0;
        GLenum type = 0;
        glGetActiveAttrib(program, static_cast<GLuint>(i),
            static_cast<GLsizei>(nameBuf.size()), &len, &size, &type,
            nameBuf.data());
        if(len <= 0) continue;
        std::string name(nameBuf.data(), static_cast<size_t>(len));
        if(name.compare(0, 3, "gl_") == 0) continue;
        const GLuint slots = AttribSlotCount(type, size);
        totalSlots += slots;
        if(posAttrib.name.empty() &&
           (name == "position" || name == "a_position" ||
            name == "vPosition")) {
            posAttrib = {std::move(name), slots};
        } else {
            otherAttribs.push_back({std::move(name), slots});
        }
    }
    if(posAttrib.name.empty() || otherAttribs.empty()) return;
    if(maxAttribs > 0 && totalSlots > static_cast<GLuint>(maxAttribs)) return;

    GLuint nextLoc = 0;
    for(const AttribEntry &entry : otherAttribs) {
        glBindAttribLocation(program, nextLoc, entry.name.c_str());
        nextLoc += entry.slots;
    }
    glBindAttribLocation(program, nextLoc, posAttrib.name.c_str());
    glLinkProgram(program);
}

bool PatchFragmentShaderShadowSamplers(std::string &src,
                                       bool isFragment = true) {
    if(isFragment) {
        if(src.find(kShadowSamplersExtension) == std::string::npos &&
           src.find("sampler2DShadow") == std::string::npos &&
           src.find("shadow2DEXT") == std::string::npos &&
           src.find("shadow2DProjEXT") == std::string::npos) {
            return false;
        }
    } else if(src.find(kShadowSamplersExtension) == std::string::npos) {
        return false;
    }

    // Pass 1: skip empty/comment-only shaders and GLSL ES 3.00+.
    size_t pos = 0;
    bool atLineStart = true;
    bool hasBody = false;
    while(pos < src.size()) {
        const char ch = src[pos];
        if(IsGlslWhitespace(ch)) {
            if(ch == '\n') atLineStart = true;
            ++pos;
            continue;
        }
        if(ch == '/' && pos + 1 < src.size()) {
            if(src[pos + 1] == '/') {
                pos += 2;
                while(pos < src.size() && src[pos] != '\n') ++pos;
                if(pos < src.size()) {
                    ++pos;
                    atLineStart = true;
                }
                continue;
            }
            if(src[pos + 1] == '*') {
                pos += 2;
                while(pos + 1 < src.size() &&
                      !(src[pos] == '*' && src[pos + 1] == '/')) {
                    if(src[pos] == '\n') atLineStart = true;
                    ++pos;
                }
                pos = (pos + 1 < src.size()) ? pos + 2 : src.size();
                continue;
            }
        }
        if(atLineStart && ch == '#') {
            size_t argStart = 0;
            const std::string directive =
                ReadGlslPreprocessorDirective(src, pos, argStart);
            if(directive == "version") {
                size_t vpos = argStart;
                while(vpos < src.size() &&
                      (src[vpos] == ' ' || src[vpos] == '\t')) {
                    ++vpos;
                }
                uint32_t version = 0;
                bool hasDigits = false;
                while(vpos < src.size() &&
                      src[vpos] >= '0' && src[vpos] <= '9') {
                    hasDigits = true;
                    if(version < 100000u) {
                        version = version * 10u +
                            static_cast<uint32_t>(src[vpos] - '0');
                    }
                    ++vpos;
                }
                if(hasDigits && version >= 300u) return false;
                SkipGlslPreprocessorLine(src, pos);
                atLineStart = true;
                continue;
            }
            if(directive == "extension") {
                SkipGlslPreprocessorLine(src, pos);
                atLineStart = true;
                continue;
            }
            hasBody = true;
            break;
        }
        hasBody = true;
        break;
    }
    if(!hasBody) return false;

    // Pass 2: rewrite GL_EXT_shadow_samplers directives and tokens outside
    // comments.
    std::string out;
    out.reserve(src.size() + 192);
    pos = 0;
    atLineStart = true;
    bool modified = false;
    bool usedShadow2D = false;
    bool usedShadow2DProj = false;
    while(pos < src.size()) {
        const char ch = src[pos];
        if(IsGlslWhitespace(ch)) {
            out.push_back(ch);
            if(ch == '\n') atLineStart = true;
            ++pos;
            continue;
        }
        if(ch == '/' && pos + 1 < src.size()) {
            if(src[pos + 1] == '/') {
                const size_t start = pos;
                pos += 2;
                while(pos < src.size() && src[pos] != '\n') ++pos;
                if(pos < src.size()) {
                    ++pos;
                    atLineStart = true;
                }
                out.append(src, start, pos - start);
                continue;
            }
            if(src[pos + 1] == '*') {
                const size_t start = pos;
                pos += 2;
                while(pos + 1 < src.size() &&
                      !(src[pos] == '*' && src[pos + 1] == '/')) {
                    if(src[pos] == '\n') atLineStart = true;
                    ++pos;
                }
                pos = (pos + 1 < src.size()) ? pos + 2 : src.size();
                out.append(src, start, pos - start);
                continue;
            }
        }
        if(atLineStart && ch == '#') {
            size_t argStart = 0;
            const std::string directive =
                ReadGlslPreprocessorDirective(src, pos, argStart);
            if(directive == "define") {
                out.push_back(ch);
                atLineStart = false;
                ++pos;
                continue;
            }
            size_t lineEnd = pos;
            SkipGlslPreprocessorLine(src, lineEnd);
            if(directive == "extension" &&
               GlslRangeContainsIdent(src, argStart, lineEnd,
                                      kShadowSamplersExtension)) {
                out.append("// ");
                modified = true;
            }
            out.append(src, pos, lineEnd - pos);
            if(lineEnd > pos && src[lineEnd - 1] == '\n') {
                atLineStart = true;
            }
            pos = lineEnd;
            continue;
        }
        if(IsGlslIdentStart(ch)) {
            const size_t start = pos++;
            while(pos < src.size() && IsGlslIdentChar(src[pos])) ++pos;
            const size_t len = pos - start;
            const bool prevOk =
                (start == 0) || !IsGlslIdentChar(src[start - 1]);
            const bool nextOk =
                (pos == src.size()) || !IsGlslIdentChar(src[pos]);
            if(isFragment && prevOk && nextOk) {
                if(len == 15 &&
                   src.compare(start, len, "sampler2DShadow") == 0) {
                    out.append("sampler2D");
                    modified = true;
                } else if(len == 11 &&
                          src.compare(start, len, "shadow2DEXT") == 0) {
                    out.append("lc32_shadow2DEXT");
                    usedShadow2D = true;
                    modified = true;
                } else if(len == 15 &&
                          src.compare(start, len, "shadow2DProjEXT") == 0) {
                    out.append("lc32_shadow2DProjEXT");
                    usedShadow2DProj = true;
                    modified = true;
                } else {
                    out.append(src, start, len);
                }
            } else {
                out.append(src, start, len);
            }
            atLineStart = false;
            continue;
        }
        out.push_back(ch);
        atLineStart = false;
        ++pos;
    }

    if(!modified) return false;

    if(usedShadow2D || usedShadow2DProj) {
        const size_t insertPos = FindGlslShadowHelperInsertPos(out);
        std::string helpers;
        if(insertPos > 0 && out[insertPos - 1] != '\n') {
            helpers.push_back('\n');
        }
        if(usedShadow2D) {
            helpers.append(
                "float lc32_shadow2DEXT(sampler2D s, vec3 p) "
                "{ return texture2D(s, p.xy).r >= p.z ? 1.0 : 0.0; }\n");
        }
        if(usedShadow2DProj) {
            helpers.append(
                "float lc32_shadow2DProjEXT(sampler2D s, vec4 p) "
                "{ return texture2D(s, p.xy / p.w).r >= (p.z / p.w) ? 1.0 : 0.0; }\n");
        }
        out.insert(insertPos, helpers);
    }

    src.swap(out);
    return true;
}

} // namespace

@implementation LC32EAGLContextStateLifetime

- (void)dealloc {
    RemoveClientArrayState(_contextKey);
    RemoveSingleSampleMsaaState(_contextKey);
    RemoveRenderbufferFormatState(_contextKey);
    RemovePvrtcTexStorageState(_contextKey);
    RemoveFboSyncState(_contextKey);
    [super dealloc];
}

@end

@implementation LC32EAGLSharegroupStateLifetime

- (void)dealloc {
    RemoveAuxiliarySharegroupState(_sharegroupKey);
    [super dealloc];
}

@end

@implementation EAGLContext (LC32EAGLCompatibility)

+ (void)load {
    Class contextClass = self;
    Method initApi = class_getInstanceMethod(
        contextClass, @selector(initWithAPI:));
    Method upgradedInitApi = class_getInstanceMethod(
        contextClass, @selector(lc32_initWithAPI:));
    if(initApi && upgradedInitApi) {
        method_exchangeImplementations(initApi, upgradedInitApi);
    }
    Method initApiShare = class_getInstanceMethod(
        contextClass, @selector(initWithAPI:sharegroup:));
    Method upgradedInitApiShare = class_getInstanceMethod(
        contextClass, @selector(lc32_initWithAPI:sharegroup:));
    if(initApiShare && upgradedInitApiShare) {
        method_exchangeImplementations(initApiShare, upgradedInitApiShare);
    }
    Method storage = class_getInstanceMethod(
        contextClass, @selector(renderbufferStorage:fromDrawable:));
    Method normalizedStorage = class_getInstanceMethod(
        contextClass, @selector(lc32_renderbufferStorage:fromDrawable:));
    if(storage && normalizedStorage) {
        method_exchangeImplementations(storage, normalizedStorage);
    }
    Method present = class_getInstanceMethod(
        contextClass, @selector(presentRenderbuffer:));
    Method pacedPresent = class_getInstanceMethod(
        contextClass, @selector(lc32_presentRenderbuffer:));
    if(present && pacedPresent) {
        method_exchangeImplementations(present, pacedPresent);
    }
}

- (instancetype)lc32_initWithAPI:(EAGLRenderingAPI)api {
    if(NoGLES3Enabled() && api == kEAGLRenderingAPIOpenGLES3) {
        [self release];
        return nil;
    }
    if(ForceGLES1ContextEnabled() && api != kEAGLRenderingAPIOpenGLES1) {
        api = kEAGLRenderingAPIOpenGLES1;
    } else if(PreferGLES2ContextEnabled() && api == kEAGLRenderingAPIOpenGLES1) {
        api = kEAGLRenderingAPIOpenGLES2;
    }
    return [self lc32_initWithAPI:api];
}

- (instancetype)lc32_initWithAPI:(EAGLRenderingAPI)api
                      sharegroup:(EAGLSharegroup *)sharegroup {
    if(NoGLES3Enabled() && api == kEAGLRenderingAPIOpenGLES3) {
        [self release];
        return nil;
    }
    if(ForceGLES1ContextEnabled() && api != kEAGLRenderingAPIOpenGLES1) {
        api = kEAGLRenderingAPIOpenGLES1;
    } else if(PreferGLES2ContextEnabled() && api == kEAGLRenderingAPIOpenGLES1) {
        api = kEAGLRenderingAPIOpenGLES2;
    }
    return [self lc32_initWithAPI:api sharegroup:sharegroup];
}

- (BOOL)lc32_presentRenderbuffer:(NSUInteger)target {
    const int limitFps = ConfiguredLimitFps();
    if(limitFps > 0 && self.guest_selfOrNull) {
        using Clock = std::chrono::steady_clock;
        static std::mutex framePaceMutex;
        static Clock::time_point nextFrameTime;
        const auto interval = std::chrono::duration_cast<Clock::duration>(
            std::chrono::duration<double>(1.0 / static_cast<double>(limitFps)));
        Clock::time_point sleepTarget;
        bool shouldSleep = false;
        {
            std::lock_guard<std::mutex> lock(framePaceMutex);
            const auto now = Clock::now();
            if(nextFrameTime.time_since_epoch().count() == 0 ||
               now > nextFrameTime + interval) {
                nextFrameTime = now + interval;
            } else {
                sleepTarget = nextFrameTime;
                shouldSleep = sleepTarget > now;
                nextFrameTime += interval;
            }
        }
        if(shouldSleep) {
            std::this_thread::sleep_until(sleepTarget);
        }
    }
    return [self lc32_presentRenderbuffer:target];
}

// Issue #73 (Terraria / Everyplay): forward private Everyplay renderbuffer
// hooks straight through to the standard EAGLContext methods.
- (BOOL)renderbufferStorageEveryplay:(NSUInteger)target
                        fromDrawable:(id<EAGLDrawable>)drawable {
    return [self renderbufferStorage:target fromDrawable:drawable];
}

- (BOOL)presentRenderbufferEveryplay:(NSUInteger)target {
    return [self presentRenderbuffer:target];
}

- (BOOL)lc32_renderbufferStorage:(NSUInteger)target
                    fromDrawable:(id<EAGLDrawable>)drawable {
    CAEAGLLayer *drawableLayer = nil;
    BOOL requestedRGB565 = NO;
    if([(id)drawable isKindOfClass:CAEAGLLayer.class]) {
        drawableLayer = (CAEAGLLayer *)(id)drawable;
        NSDictionary *properties = drawableLayer.drawableProperties;
        NSMutableDictionary *normalized =
            [NSMutableDictionary dictionaryWithCapacity:properties.count];
        for(id key in properties) {
            id value = properties[key];
            const BOOL retainedBackingKey =
                [key isEqual:kEAGLDrawablePropertyRetainedBacking] ||
                [key isEqual:@"EAGLDrawablePropertyRetainedBacking"];
            if(retainedBackingKey) {
                if(@available(iOS 26.0, *)) {
                    /*
                     * iOS 26 rejects layer-backed storage whenever the
                     * retained-backing property is present, including the
                     * historically valid @YES value. Retained backing is an
                     * optional hint, so omit it on that runtime.
                     */
                    continue;
                }
                if(![value boolValue]) {
                    /*
                     * Recent Simulator OpenGLES rejects the retained-backing
                     * key even when its value is the native @NO singleton.
                     * Omitting a false value is exactly equivalent.
                     */
                    continue;
                }
            }

            id normalizedKey = key;
            id normalizedValue = value;
            if(retainedBackingKey) {
                normalizedKey = kEAGLDrawablePropertyRetainedBacking;
                normalizedValue = [value boolValue] ? @YES : @NO;
            } else if([key isEqual:@"EAGLDrawablePropertyColorFormat"]) {
                normalizedKey = kEAGLDrawablePropertyColorFormat;
                if([value isEqual:@"EAGLColorFormat8888"] ||
                        [value isEqual:@"EAGLColorFormatRGBA8"]) {
                    normalizedValue = kEAGLColorFormatRGBA8;
                } else if([value isEqual:kEAGLColorFormatSRGBA8] ||
                        [value isEqual:@"EAGLColorFormatSRGBA8"]) {
                    normalizedValue = kEAGLColorFormatSRGBA8;
                } else if([value isEqual:kEAGLColorFormatRGB565] ||
                        [value isEqual:@"EAGLColorFormat565"] ||
                        [value isEqual:@"EAGLColorFormatRGB565"]) {
                    normalizedValue = kEAGLColorFormatRGB565;
                    requestedRGB565 = YES;
                }
            }
            normalized[normalizedKey] = normalizedValue;
        }
        // Core Animation can keep an equal-valued properties dictionary,
        // retaining the guest's color-format string instead of our native
        // constant. EAGL on iOS 15 compares those values by identity. Force
        // replacement only when normalization changes the color-format object.
        if(properties[kEAGLDrawablePropertyColorFormat] !=
                normalized[kEAGLDrawablePropertyColorFormat]) {
            drawableLayer.drawableProperties = nil;
        }
        drawableLayer.drawableProperties = normalized;
        // Clamp guest CAEAGLLayer.contentsScale to the guest main screen scale
        // (capped at 2.0) to avoid oversized drawables/border artifacts in
        // legacy games such as Real Racing 2 and BioShock.
        CGFloat maxScale = 2.0;
        Class screenClass = NSClassFromString(@"UIScreen");
        if(screenClass && [screenClass respondsToSelector:@selector(mainScreen)]) {
            id mainScreen = [screenClass performSelector:@selector(mainScreen)];
            if(mainScreen) {
                id scaleValue = [mainScreen valueForKey:@"scale"];
                if([scaleValue respondsToSelector:@selector(doubleValue)]) {
                    const double s = [scaleValue doubleValue];
                    if(s > 0.0 && s < static_cast<double>(maxScale)) {
                        maxScale = static_cast<CGFloat>(s);
                    }
                }
            }
        }
        if(drawableLayer.contentsScale > maxScale) {
            drawableLayer.contentsScale = maxScale;
        }
    }

    BOOL result = [self lc32_renderbufferStorage:target
                                    fromDrawable:drawable];
    if(!result && requestedRGB565 && drawableLayer) {
        /*
         * Recent Simulator OpenGLES builds no longer allocate RGB565 layer
         * storage even though the legacy constant remains exported. Old
         * games commonly request it to save memory. Preserve RGB565 where
         * the host still supports it, but promote a rejected request to the
         * universally supported RGBA8 format so the renderbuffer is usable.
         */
        NSMutableDictionary *fallback =
            [drawableLayer.drawableProperties mutableCopy];
        fallback[kEAGLDrawablePropertyColorFormat] =
            kEAGLColorFormatRGBA8;
        drawableLayer.drawableProperties = fallback;
        [fallback release];
        result = [self lc32_renderbufferStorage:target
                                    fromDrawable:drawable];
    }
    result = ReconcileDrawableStorage(self, target, drawable, drawableLayer,
        result);
    if(result && drawableLayer && target == GL_RENDERBUFFER &&
       self == EAGLContext.currentContext) {
        // Clear freshly allocated drawable renderbuffer storage to opaque black
        // so uninitialized green/garbage borders never flash on first frame.
        GLint rbName = 0;
        glGetIntegerv(GL_RENDERBUFFER_BINDING, &rbName);
        if(rbName > 0) {
            PreservePendingGLErrors();
            const bool es1 = CurrentContextIsES1();
            GLint prevFbo = 0;
            GLfloat prevClear[4] = {0.0f, 0.0f, 0.0f, 0.0f};
            GLboolean prevMask[4] = {GL_TRUE, GL_TRUE, GL_TRUE, GL_TRUE};
            const GLboolean prevScissor = glIsEnabled(GL_SCISSOR_TEST);
            glGetIntegerv(es1 ? GL_FRAMEBUFFER_BINDING_OES
                              : GL_FRAMEBUFFER_BINDING, &prevFbo);
            glGetFloatv(GL_COLOR_CLEAR_VALUE, prevClear);
            glGetBooleanv(GL_COLOR_WRITEMASK, prevMask);
            GLuint tempFbo = 0;
            if(es1) {
                glGenFramebuffersOES(1, &tempFbo);
                glBindFramebufferOES(GL_FRAMEBUFFER_OES, tempFbo);
                glFramebufferRenderbufferOES(GL_FRAMEBUFFER_OES,
                    GL_COLOR_ATTACHMENT0_OES, GL_RENDERBUFFER_OES,
                    static_cast<GLuint>(rbName));
                if(glCheckFramebufferStatusOES(GL_FRAMEBUFFER_OES) ==
                   GL_FRAMEBUFFER_COMPLETE_OES) {
                    if(prevScissor) glDisable(GL_SCISSOR_TEST);
                    glColorMask(GL_TRUE, GL_TRUE, GL_TRUE, GL_TRUE);
                    glClearColor(0.0f, 0.0f, 0.0f, 1.0f);
                    glClear(GL_COLOR_BUFFER_BIT);
                    glColorMask(prevMask[0], prevMask[1], prevMask[2],
                        prevMask[3]);
                    glClearColor(prevClear[0], prevClear[1], prevClear[2],
                        prevClear[3]);
                    if(prevScissor) glEnable(GL_SCISSOR_TEST);
                }
                glBindFramebufferOES(GL_FRAMEBUFFER_OES,
                    static_cast<GLuint>(prevFbo));
                if(tempFbo) glDeleteFramebuffersOES(1, &tempFbo);
            } else {
                glGenFramebuffers(1, &tempFbo);
                glBindFramebuffer(GL_FRAMEBUFFER, tempFbo);
                glFramebufferRenderbuffer(GL_FRAMEBUFFER,
                    GL_COLOR_ATTACHMENT0, GL_RENDERBUFFER,
                    static_cast<GLuint>(rbName));
                if(glCheckFramebufferStatus(GL_FRAMEBUFFER) ==
                   GL_FRAMEBUFFER_COMPLETE) {
                    if(prevScissor) glDisable(GL_SCISSOR_TEST);
                    glColorMask(GL_TRUE, GL_TRUE, GL_TRUE, GL_TRUE);
                    glClearColor(0.0f, 0.0f, 0.0f, 1.0f);
                    glClear(GL_COLOR_BUFFER_BIT);
                    glColorMask(prevMask[0], prevMask[1], prevMask[2],
                        prevMask[3]);
                    glClearColor(prevClear[0], prevClear[1], prevClear[2],
                        prevClear[3]);
                    if(prevScissor) glEnable(GL_SCISSOR_TEST);
                }
                glBindFramebuffer(GL_FRAMEBUFFER,
                    static_cast<GLuint>(prevFbo));
                if(tempFbo) glDeleteFramebuffers(1, &tempFbo);
            }
            for(int i = 0; i < 8; ++i) {
                if(glGetError() == GL_NO_ERROR) break;
            }
        }
    }
    if(result && drawableLayer && !pthread_main_np()) {
        // Storage publishes the drawable's image queue through Core Animation.
        // Legacy render threads often have no run loop to commit that implicit
        // transaction, leaving valid GL frames invisible. Flush once at storage
        // creation/reallocation, not at every presentRenderbuffer: call.
        [CATransaction flush];
    }
    return result;
}

@end

extern "C" void LC32_OpenGLES_ProfileReport(double seconds) {
    static ProfileOpTiming lastTiming[kProfileOpcodeCount];
    static ProfileStagingTotals lastStaging;
    static double ticksToNs = 0.0;
    if(ticksToNs == 0.0) {
        mach_timebase_info_data_t tb = {};
        mach_timebase_info(&tb);
        if(tb.denom) ticksToNs = static_cast<double>(tb.numer) /
                                 static_cast<double>(tb.denom);
    }
    if(seconds <= 0.0 || ticksToNs == 0.0) return;

    struct OpWindow {
        uint32_t op;
        uint64_t calls;
        uint64_t totalTicks;
        uint64_t nativeCalls;
        uint64_t nativeTicks;
    };
    std::vector<OpWindow> top;
    uint64_t totalCalls = 0;
    uint64_t totalTicks = 0;
    for(uint32_t op = 0; op < kProfileOpcodeCount; ++op) {
        const uint64_t calls =
            profileOpTiming[op].calls.load(std::memory_order_relaxed);
        const uint64_t ticks =
            profileOpTiming[op].totalTicks.load(std::memory_order_relaxed);
        const uint64_t natCalls =
            profileOpTiming[op].nativeCalls.load(std::memory_order_relaxed);
        const uint64_t natTicks =
            profileOpTiming[op].nativeDriverTicks.load(std::memory_order_relaxed);
        const uint64_t dCalls = calls - lastTiming[op].calls;
        const uint64_t dTicks = ticks - lastTiming[op].totalTicks;
        const uint64_t dNatCalls = natCalls - lastTiming[op].nativeCalls;
        const uint64_t dNatTicks = natTicks - lastTiming[op].nativeDriverTicks;
        lastTiming[op] = {calls, ticks, natCalls, natTicks};
        if(dCalls) {
            totalCalls += dCalls;
            totalTicks += dTicks;
            top.push_back({op, dCalls, dTicks, dNatCalls, dNatTicks});
        }
    }
    std::sort(top.begin(), top.end(),
        [](const OpWindow &a, const OpWindow &b) {
            return a.totalTicks > b.totalTicks;
        });
    if(totalCalls) {
        fprintf(stderr, "LC32PROF   GL calls: %.0f/s (%.2f ms/s)\n",
            static_cast<double>(totalCalls) / seconds,
            static_cast<double>(totalTicks) * ticksToNs / 1e6 / seconds);
        std::string breakdown;
        const size_t limit = std::min<size_t>(top.size(), 6);
        for(size_t i = 0; i < limit; ++i) {
            const OpWindow &w = top[i];
            const double totNs = static_cast<double>(w.totalTicks) * ticksToNs /
                                 static_cast<double>(w.calls);
            const double natNs = w.nativeCalls
                ? static_cast<double>(w.nativeTicks) * ticksToNs /
                  static_cast<double>(w.nativeCalls)
                : 0.0;
            char buf[96];
            snprintf(buf, sizeof(buf), " op%u=%.0f(%.0f+%.0f)x%llu",
                w.op, totNs, natNs, std::max(0.0, totNs - natNs),
                static_cast<unsigned long long>(w.calls));
            breakdown.append(buf);
        }
        if(!breakdown.empty()) {
            fprintf(stderr, "LC32PROF   GL ns/call (tot=nat+br):%s\n",
                breakdown.c_str());
        }
    }

    const uint64_t sDraws =
        profileStagingTotals.draws.load(std::memory_order_relaxed);
    const uint64_t sArrays =
        profileStagingTotals.arrays.load(std::memory_order_relaxed);
    const uint64_t sZeroCopy =
        profileStagingTotals.zeroCopyArrays.load(std::memory_order_relaxed);
    const uint64_t sBytes =
        profileStagingTotals.bytes.load(std::memory_order_relaxed);
    const uint64_t sCopied =
        profileStagingTotals.copiedBytes.load(std::memory_order_relaxed);
    const uint64_t sSetup =
        profileStagingTotals.setupTicks.load(std::memory_order_relaxed);
    const uint64_t sCopy =
        profileStagingTotals.copyTicks.load(std::memory_order_relaxed);
    const uint64_t sGLState =
        profileStagingTotals.glStateTicks.load(std::memory_order_relaxed);

    const uint64_t dDraws = sDraws - lastStaging.draws;
    const uint64_t dArrays = sArrays - lastStaging.arrays;
    const uint64_t dZeroCopy = sZeroCopy - lastStaging.zeroCopyArrays;
    const uint64_t dBytes = sBytes - lastStaging.bytes;
    const uint64_t dCopied = sCopied - lastStaging.copiedBytes;
    const uint64_t dSetup = sSetup - lastStaging.setupTicks;
    const uint64_t dCopy = sCopy - lastStaging.copyTicks;
    const uint64_t dGLState = sGLState - lastStaging.glStateTicks;
    lastStaging = {sDraws, sArrays, sZeroCopy, sBytes, sCopied,
                   sSetup, sCopy, sGLState};
    if(dDraws) {
        const double setupNs = static_cast<double>(dSetup) * ticksToNs;
        const double copyNs = static_cast<double>(dCopy) * ticksToNs;
        const double glStateNs = static_cast<double>(dGLState) * ticksToNs;
        const double totNs = setupNs + copyNs + glStateNs;
        fprintf(stderr,
            "LC32PROF   GL staging: %.0f draws/s (%.1f arrays/draw, "
            "%.0f%% zc, %.2f MB/s total, %.2f MB/s copied): "
            "tot %.2fms/s = setup %.2f + copy %.2f + glstate %.2f\n",
            static_cast<double>(dDraws) / seconds,
            static_cast<double>(dArrays) / static_cast<double>(dDraws),
            dArrays ? (100.0 * static_cast<double>(dZeroCopy) /
                       static_cast<double>(dArrays)) : 0.0,
            static_cast<double>(dBytes) / (1024.0 * 1024.0) / seconds,
            static_cast<double>(dCopied) / (1024.0 * 1024.0) / seconds,
            totNs / 1e6 / seconds,
            setupNs / 1e6 / seconds,
            copyNs / 1e6 / seconds,
            glStateNs / 1e6 / seconds);
    }
}

static uint32_t DispatchOpenGLESBody(uint32_t opcode,
                                     const LC32OpenGLESCall &call,
                                     GLProfileSample *profileSample);

extern "C" uint32_t LC32_OpenGLES_Dispatch(uint32_t opcode,
                                            uint32_t guestCall,
                                            uint32_t) {
    LC32OpenGLESCall call;
    if(!ReadCall(guestCall, call)) return 0;
    DrainDeferredGuestMappingFrees();

    if(__builtin_expect(LC32ProfileActive != 0, 0)) {
        const uint64_t start = mach_absolute_time();
        GLProfileSample sample;
        const uint32_t result = DispatchOpenGLESBody(opcode, call, &sample);
        const uint64_t elapsed = mach_absolute_time() - start;
        if(opcode < kProfileOpcodeCount) {
            auto &slot = profileOpTiming[opcode];
            slot.calls.fetch_add(1, std::memory_order_relaxed);
            slot.totalTicks.fetch_add(elapsed, std::memory_order_relaxed);
            if(sample.nativeRecorded) {
                const uint64_t clamped = std::min(sample.nativeTicks, elapsed);
                slot.nativeCalls.fetch_add(1, std::memory_order_relaxed);
                slot.nativeDriverTicks.fetch_add(clamped,
                    std::memory_order_relaxed);
            }
        }
        if(sample.stagingRecorded) {
            profileStagingTotals.draws.fetch_add(1, std::memory_order_relaxed);
            profileStagingTotals.arrays.fetch_add(sample.stagingArrays,
                std::memory_order_relaxed);
            profileStagingTotals.zeroCopyArrays.fetch_add(
                sample.stagingZeroCopyArrays, std::memory_order_relaxed);
            profileStagingTotals.bytes.fetch_add(sample.stagingBytes,
                std::memory_order_relaxed);
            profileStagingTotals.copiedBytes.fetch_add(
                sample.stagingCopiedBytes, std::memory_order_relaxed);
            profileStagingTotals.setupTicks.fetch_add(sample.stagingSetupTicks,
                std::memory_order_relaxed);
            profileStagingTotals.copyTicks.fetch_add(sample.stagingCopyTicks,
                std::memory_order_relaxed);
            profileStagingTotals.glStateTicks.fetch_add(
                sample.stagingGLStateTicks, std::memory_order_relaxed);
        }
        return result;
    }
    return DispatchOpenGLESBody(opcode, call, nullptr);
}

static uint32_t DispatchOpenGLESBody(uint32_t opcode,
                                     const LC32OpenGLESCall &call,
                                     GLProfileSample *profileSample) {

#define REQUIRE(count) do { if(!RequireSlots(call, (count))) return 0; } while(0)
#define U(index) SlotU32(call, (index))
#define Q(index) SlotU64(call, (index))
#define I(index) SlotI32(call, (index))
#define F(index) SlotFloat(call, (index))

    switch(static_cast<LC32OpenGLESOpcode>(opcode)) {
        case LC32OpenGLESOpEAGLGetVersion: {
            REQUIRE(2);
            unsigned int major = 0, minor = 0;
            EAGLGetVersion(&major, &minor);
            if(U(0)) WriteGuestArray(U(0), &major, 1);
            if(U(1)) WriteGuestArray(U(1), &minor, 1);
            return 0;
        }
        case LC32OpenGLESOpGetStringLength: {
            REQUIRE(1);
            if(U(0) == GL_EXTENSIONS) {
                std::string extensions;
                if(!BuildAugmentedExtensionsString(extensions)) return 0;
                const size_t length = extensions.size() + 1;
                return length <= UINT32_MAX ? static_cast<uint32_t>(length) : 0;
            }
            if(U(0) == GL_RENDERER) {
                if(const char *spoofed = SpoofedGLRendererString()) {
                    const size_t length = strlen(spoofed) + 1;
                    return length <= UINT32_MAX ? static_cast<uint32_t>(length) : 0;
                }
            }
            const GLubyte *value = glGetString(U(0));
            if(!value) return 0;
            size_t length = strlen(reinterpret_cast<const char *>(value)) + 1;
            return length <= UINT32_MAX ? static_cast<uint32_t>(length) : 0;
        }
        case LC32OpenGLESOpGetStringCopy: {
            REQUIRE(3);
            if(U(0) == GL_EXTENSIONS) {
                std::string extensions;
                if(!BuildAugmentedExtensionsString(extensions)) return 0;
                const size_t length = extensions.size() + 1;
                if(length > U(2) || length > UINT32_MAX ||
                   !WriteGuestBytes(U(1), extensions.c_str(), length)) return 0;
                return static_cast<uint32_t>(length);
            }
            if(U(0) == GL_RENDERER) {
                if(const char *spoofed = SpoofedGLRendererString()) {
                    const size_t length = strlen(spoofed) + 1;
                    if(length > U(2) || length > UINT32_MAX ||
                       !WriteGuestBytes(U(1), spoofed, length)) return 0;
                    return static_cast<uint32_t>(length);
                }
            }
            const GLubyte *value = glGetString(U(0));
            if(!value) return 0;
            size_t length = strlen(reinterpret_cast<const char *>(value)) + 1;
            if(length > U(2) || length > UINT32_MAX ||
               !WriteGuestBytes(U(1), value, length)) return 0;
            return static_cast<uint32_t>(length);
        }
        case LC32OpenGLESOpGetError: {
            REQUIRE(0);
            if(IgnoreGLErrorsEnabled()) {
                bridgeError = GL_NO_ERROR;
                for(int i = 0; i < 64; ++i) {
                    if(glGetError() == GL_NO_ERROR) break;
                }
                return GL_NO_ERROR;
            }
            if(bridgeError != GL_NO_ERROR) {
                GLenum result = bridgeError;
                bridgeError = GL_NO_ERROR;
                return result;
            }
            return glGetError();
        }
        case LC32OpenGLESOpGetIntegerv:
            if(TryDispatchAugmentedStateGetter<GLint>(call)) return 0;
            return DispatchStateGetter<GLint>(call,
                [](GLenum pname, GLint *values) { glGetIntegerv(pname, values); });
        case LC32OpenGLESOpGetBooleanv:
            if(TryDispatchAugmentedStateGetter<GLboolean>(call)) return 0;
            return DispatchStateGetter<GLboolean>(call,
                [](GLenum pname, GLboolean *values) { glGetBooleanv(pname, values); });
        case LC32OpenGLESOpGetFloatv:
            if(TryDispatchAugmentedStateGetter<GLfloat>(call)) return 0;
            return DispatchStateGetter<GLfloat>(call,
                [](GLenum pname, GLfloat *values) { glGetFloatv(pname, values); });
        case LC32OpenGLESOpGetFixedv:
            return DispatchStateGetter<GLfixed>(call,
                [](GLenum pname, GLfixed *values) { glGetFixedv(pname, values); });
        case LC32OpenGLESOpActiveTexture: REQUIRE(1); glActiveTexture(U(0)); return 0;
        case LC32OpenGLESOpActiveShaderProgramEXT:
            REQUIRE(2); glActiveShaderProgramEXT(U(0), U(1)); return 0;
        case LC32OpenGLESOpAttachShader: REQUIRE(2); glAttachShader(U(0), U(1)); return 0;
        case LC32OpenGLESOpBeginQueryEXT:
            REQUIRE(2); glBeginQueryEXT(U(0), U(1)); return 0;
        case LC32OpenGLESOpBeginTransformFeedback:
            REQUIRE(1); glBeginTransformFeedback(U(0)); return 0;
        case LC32OpenGLESOpBindBuffer: REQUIRE(2); glBindBuffer(U(0), U(1)); return 0;
        case LC32OpenGLESOpBindBufferBase:
            REQUIRE(3); glBindBufferBase(U(0), U(1), U(2)); return 0;
        case LC32OpenGLESOpBindBufferRange:
            REQUIRE(5); glBindBufferRange(U(0), U(1), U(2), I(3), I(4)); return 0;
        case LC32OpenGLESOpBindFramebuffer:
            REQUIRE(2);
            if(CurrentContextIsES1())
                glBindFramebufferOES(U(0), U(1));
            else
                glBindFramebuffer(U(0), U(1));
            if(U(1) != 0)
                ReplaySharegroupFboAttachmentsIfNeeded(U(0), U(1));
            return 0;
        case LC32OpenGLESOpBindRenderbuffer:
            REQUIRE(2);
            if(CurrentContextIsES1())
                glBindRenderbufferOES(U(0), U(1));
            else
                glBindRenderbuffer(U(0), U(1));
            return 0;
        case LC32OpenGLESOpBindTexture:
            REQUIRE(2);
            glBindTexture(U(0), U(1));
            ApplyNpotTextureClampIfNeeded(U(0));
            return 0;
        case LC32OpenGLESOpBindProgramPipelineEXT:
            REQUIRE(1); glBindProgramPipelineEXT(U(0)); return 0;
        case LC32OpenGLESOpBindSampler:
            REQUIRE(2); glBindSampler(U(0), U(1)); return 0;
        case LC32OpenGLESOpBindTransformFeedback:
            REQUIRE(2); glBindTransformFeedback(U(0), U(1)); return 0;
        case LC32OpenGLESOpBindVertexArrayOES:
            REQUIRE(1);
            glBindVertexArrayOES(U(0));
            {
                GLint bound = 0;
                glGetIntegerv(GL_VERTEX_ARRAY_BINDING_OES, &bound);
                if(static_cast<GLuint>(bound) == U(0))
                    SetCurrentVertexArray(U(0));
            }
            return 0;
        case LC32OpenGLESOpBlendColor: REQUIRE(4); glBlendColor(F(0), F(1), F(2), F(3)); return 0;
        case LC32OpenGLESOpBlendEquation:
            REQUIRE(1);
            if(CurrentContextIsES1())
                glBlendEquationOES(U(0));
            else
                glBlendEquation(U(0));
            return 0;
        case LC32OpenGLESOpBlendEquationSeparate:
            REQUIRE(2);
            if(CurrentContextIsES1())
                glBlendEquationSeparateOES(U(0), U(1));
            else
                glBlendEquationSeparate(U(0), U(1));
            return 0;
        case LC32OpenGLESOpBlendFunc: REQUIRE(2); glBlendFunc(U(0), U(1)); return 0;
        case LC32OpenGLESOpBlendFuncSeparate:
            REQUIRE(4);
            if(CurrentContextIsES1())
                glBlendFuncSeparateOES(U(0), U(1), U(2), U(3));
            else
                glBlendFuncSeparate(U(0), U(1), U(2), U(3));
            return 0;
        case LC32OpenGLESOpBlitFramebuffer:
            REQUIRE(10);
            glBlitFramebuffer(I(0), I(1), I(2), I(3), I(4), I(5), I(6),
                I(7), U(8), U(9));
            return 0;
        case LC32OpenGLESOpCheckFramebufferStatus:
            REQUIRE(1);
            return CurrentContextIsES1()
                ? glCheckFramebufferStatusOES(U(0))
                : glCheckFramebufferStatus(U(0));
        case LC32OpenGLESOpClientWaitSyncAPPLE: {
            REQUIRE(3);
            GLsync sync = LookupSync(U(0));
            if(!sync) {
                SetBridgeError(GL_INVALID_VALUE);
                return GL_WAIT_FAILED_APPLE;
            }
            return glClientWaitSyncAPPLE(sync, U(1), Q(2));
        }
        case LC32OpenGLESOpClear: REQUIRE(1); glClear(U(0)); return 0;
        case LC32OpenGLESOpClearBufferfi:
            REQUIRE(4); glClearBufferfi(U(0), I(1), F(2), I(3)); return 0;
        case LC32OpenGLESOpClearColor: REQUIRE(4); glClearColor(F(0), F(1), F(2), F(3)); return 0;
        case LC32OpenGLESOpClearDepthf: REQUIRE(1); glClearDepthf(F(0)); return 0;
        case LC32OpenGLESOpClearStencil: REQUIRE(1); glClearStencil(I(0)); return 0;
        case LC32OpenGLESOpColorMask: REQUIRE(4); glColorMask(U(0), U(1), U(2), U(3)); return 0;
        case LC32OpenGLESOpCompileShader: REQUIRE(1); glCompileShader(U(0)); return 0;
        case LC32OpenGLESOpCopyTexImage2D: REQUIRE(8); glCopyTexImage2D(U(0), I(1), U(2), I(3), I(4), I(5), I(6), I(7)); return 0;
        case LC32OpenGLESOpCopyTexSubImage2D: REQUIRE(8); glCopyTexSubImage2D(U(0), I(1), I(2), I(3), I(4), I(5), I(6), I(7)); return 0;
        case LC32OpenGLESOpCopyBufferSubData: {
            REQUIRE(5);
            std::lock_guard<std::mutex> lock(mappedBufferMutex);
            LC32_GL_TIME_NATIVE(glCopyBufferSubData(U(0), U(1), I(2), I(3), I(4)));
            return 0;
        }
        case LC32OpenGLESOpCopyTexSubImage3D:
            REQUIRE(9); glCopyTexSubImage3D(U(0), I(1), I(2), I(3), I(4),
                I(5), I(6), I(7), I(8)); return 0;
        case LC32OpenGLESOpCopyTextureLevelsAPPLE:
            REQUIRE(4); glCopyTextureLevelsAPPLE(U(0), U(1), I(2), I(3)); return 0;
        case LC32OpenGLESOpCreateProgram: REQUIRE(0); return glCreateProgram();
        case LC32OpenGLESOpCreateShader: REQUIRE(1); return glCreateShader(U(0));
        case LC32OpenGLESOpCullFace: REQUIRE(1); glCullFace(U(0)); return 0;
        case LC32OpenGLESOpDeleteBuffers:
            return DispatchObjectInputArray(call,
                [](GLsizei n, const GLuint *values) {
                    const uintptr_t sharegroupKey =
                        CurrentGLSharegroupKey();
                    for(GLsizei index = 0; index < n; ++index) {
                        uint32_t guestPointer = 0;
                        {
                            std::lock_guard<std::mutex> lock(
                                mappedBufferMutex);
                            glDeleteBuffers(1, values + index);
                            guestPointer = RetireMappedBufferLocked(
                                sharegroupKey, values[index]);
                        }
                        ReleaseGuestMappingPointer(guestPointer);
                    }
                });
        case LC32OpenGLESOpDeleteFramebuffers:
            if(CurrentContextIsES1()) {
                return DispatchObjectInputArray(call,
                    [](GLsizei n, const GLuint *v) {
                        ClearTrackedFboAttachments(n, v);
                        glDeleteFramebuffersOES(n, v);
                    });
            }
            return DispatchObjectInputArray(call,
                [](GLsizei n, const GLuint *v) {
                    ClearTrackedFboAttachments(n, v);
                    glDeleteFramebuffers(n, v);
                });
        case LC32OpenGLESOpDeleteRenderbuffers:
            return DispatchObjectInputArray(call,
                [](GLsizei n, const GLuint *v) {
                    ForgetDrawableRenderbuffers(n, v);
                    ClearSingleSampleMsaaRenderbuffers(n, v);
                    ClearTrackedRenderbuffers(n, v);
                    if(CurrentContextIsES1()) glDeleteRenderbuffersOES(n, v);
                    else glDeleteRenderbuffers(n, v);
                });
        case LC32OpenGLESOpDeleteTextures:
            return DispatchObjectInputArray(call,
                [](GLsizei n, const GLuint *v) {
                    ClearPvrtcTexStorageTextures(n, v);
                    ClearTrackedTextureExtraState(n, v);
                    glDeleteTextures(n, v);
                });
        case LC32OpenGLESOpDeleteProgramPipelinesEXT:
            return DispatchObjectInputArray(call,
                [](GLsizei n, const GLuint *v) {
                    glDeleteProgramPipelinesEXT(n, v);
                });
        case LC32OpenGLESOpDeleteQueriesEXT:
            return DispatchObjectInputArray(call,
                [](GLsizei n, const GLuint *v) { glDeleteQueriesEXT(n, v); });
        case LC32OpenGLESOpDeleteSamplers:
            return DispatchObjectInputArray(call,
                [](GLsizei n, const GLuint *v) { glDeleteSamplers(n, v); });
        case LC32OpenGLESOpDeleteTransformFeedbacks:
            return DispatchObjectInputArray(call,
                [](GLsizei n, const GLuint *v) {
                    glDeleteTransformFeedbacks(n, v);
                });
        case LC32OpenGLESOpDeleteVertexArraysOES:
            return DispatchObjectInputArray(call, [](GLsizei n, const GLuint *v) {
                glDeleteVertexArraysOES(n, v);
                ForgetVertexArrayStates(n, v);
            });
        case LC32OpenGLESOpDeleteProgram:
            REQUIRE(1);
            ForgetProgramAttributes(U(0));
            glDeleteProgram(U(0));
            ForgetProgramAttributes(U(0));
            return 0;
        case LC32OpenGLESOpDeleteShader:
            REQUIRE(1);
            ClearTrackedShaderSource(U(0));
            glDeleteShader(U(0));
            return 0;
        case LC32OpenGLESOpDeleteSyncAPPLE: {
            REQUIRE(1);
            if(!U(0)) return 0;
            GLsync sync = TakeSync(U(0));
            if(!sync) {
                SetBridgeError(GL_INVALID_VALUE);
                return 0;
            }
            glDeleteSyncAPPLE(sync);
            return 0;
        }
        case LC32OpenGLESOpDepthFunc: REQUIRE(1); glDepthFunc(U(0)); return 0;
        case LC32OpenGLESOpDepthMask: REQUIRE(1); glDepthMask(U(0)); return 0;
        case LC32OpenGLESOpDepthRangef: REQUIRE(2); glDepthRangef(F(0), F(1)); return 0;
        case LC32OpenGLESOpDetachShader: REQUIRE(2); glDetachShader(U(0), U(1)); return 0;
        case LC32OpenGLESOpDisable: {
            REQUIRE(1);
            const GLenum cap = U(0);
            if(cap == 0x1D00u || cap == 0x1D01u || cap == 0x0C50u) return 0;
            glDisable(cap);
            return 0;
        }
        case LC32OpenGLESOpDisableVertexAttribArray:
            REQUIRE(1);
            glDisableVertexAttribArray(U(0));
            if(VertexAttribIndexValid(U(0)))
                SetVertexAttribArrayEnabled(U(0), false);
            return 0;
        case LC32OpenGLESOpDrawArrays: {
            REQUIRE(3);
            const int32_t first = I(1);
            const int32_t count = I(2);
            if(first < 0 || count < 0) {
                SetBridgeError(GL_INVALID_VALUE);
                return 0;
            }
            if(count == 0) {
                glDrawArrays(U(0), first, count);
                return 0;
            }
            const size_t maximumIndex = static_cast<size_t>(first) +
                static_cast<size_t>(count) - 1;
            std::vector<StagedClientArray> staged;
            if(!StageClientArrays(maximumIndex, staged, profileSample)) return 0;
            ApplyNpotTextureClampIfNeeded(GL_TEXTURE_2D, true);
            LC32_GL_TIME_NATIVE(glDrawArrays(U(0), first, count));
            return 0;
        }
        case LC32OpenGLESOpDrawArraysInstancedEXT: {
            REQUIRE(4);
            const int32_t first = I(1);
            const int32_t count = I(2);
            const int32_t instanceCount = I(3);
            if(first < 0 || count < 0 || instanceCount < 0) {
                SetBridgeError(GL_INVALID_VALUE);
                return 0;
            }
            if(!count || !instanceCount) {
                LC32_GL_TIME_NATIVE(glDrawArraysInstancedEXT(U(0), first, count, instanceCount));
                return 0;
            }
            const size_t maximumIndex = static_cast<size_t>(first) +
                static_cast<size_t>(count) - 1;
            std::vector<StagedClientArray> staged;
            if(!StageClientArrays(maximumIndex,
                    static_cast<size_t>(instanceCount), staged,
                    profileSample)) return 0;
            ApplyNpotTextureClampIfNeeded(GL_TEXTURE_2D, true);
            LC32_GL_TIME_NATIVE(glDrawArraysInstancedEXT(U(0), first, count, instanceCount));
            return 0;
        }
        case LC32OpenGLESOpEnable: {
            REQUIRE(1);
            const GLenum cap = U(0);
            if(cap == 0x1D00u || cap == 0x1D01u || cap == 0x0C50u) return 0;
            glEnable(cap);
            return 0;
        }
        case LC32OpenGLESOpEnableVertexAttribArray:
            REQUIRE(1);
            glEnableVertexAttribArray(U(0));
            if(VertexAttribIndexValid(U(0)))
                SetVertexAttribArrayEnabled(U(0), true);
            return 0;
        case LC32OpenGLESOpEndQueryEXT:
            REQUIRE(1); glEndQueryEXT(U(0)); return 0;
        case LC32OpenGLESOpEndTransformFeedback:
            REQUIRE(0); glEndTransformFeedback(); return 0;
        case LC32OpenGLESOpFinish: REQUIRE(0); glFinish(); return 0;
        case LC32OpenGLESOpFenceSyncAPPLE: {
            REQUIRE(2);
            GLsync sync = glFenceSyncAPPLE(U(0), U(1));
            if(!sync) return 0;
            const uint32_t token = PublishSync(sync);
            if(!token) {
                glDeleteSyncAPPLE(sync);
                SetBridgeError(GL_OUT_OF_MEMORY);
            }
            return token;
        }
        case LC32OpenGLESOpFlush: REQUIRE(0); glFlush(); return 0;
        case LC32OpenGLESOpFramebufferRenderbuffer:
            REQUIRE(4);
            if(MaybeAutoPackDepthStencil(U(0), U(1), U(2), U(3))) {
                RecordFboAttachment(U(0), U(1), GL_RENDERBUFFER, 0, U(3), 0, 0);
                return 0;
            }
            if(CurrentContextIsES1())
                glFramebufferRenderbufferOES(
                    U(0), U(1), U(2), U(3));
            else
                glFramebufferRenderbuffer(U(0), U(1), U(2), U(3));
            RecordFboAttachment(U(0), U(1), GL_RENDERBUFFER, 0, U(3), 0, 0);
            return 0;
        case LC32OpenGLESOpFramebufferTexture2D:
            REQUIRE(5);
            if(CurrentContextIsES1())
                glFramebufferTexture2DOES(
                    U(0), U(1), U(2), U(3), I(4));
            else
                glFramebufferTexture2D(
                    U(0), U(1), U(2), U(3), I(4));
            RecordFboAttachment(U(0), U(1), GL_TEXTURE, U(2), U(3), I(4), 0);
            return 0;
        case LC32OpenGLESOpFramebufferTextureLayer:
            REQUIRE(5);
            glFramebufferTextureLayer(U(0), U(1), U(2), I(3), I(4));
            RecordFboAttachment(U(0), U(1), GL_TEXTURE, 0, U(2), I(3), I(4));
            return 0;
        case LC32OpenGLESOpFrontFace: REQUIRE(1); glFrontFace(U(0)); return 0;
        case LC32OpenGLESOpGenBuffers:
            return DispatchObjectOutputArray(call, [](GLsizei n, GLuint *v) { glGenBuffers(n, v); });
        case LC32OpenGLESOpGenFramebuffers:
            if(CurrentContextIsES1()) {
                return DispatchObjectOutputArray(call,
                    [](GLsizei n, GLuint *v) {
                        glGenFramebuffersOES(n, v);
                    });
            }
            return DispatchObjectOutputArray(call,
                [](GLsizei n, GLuint *v) { glGenFramebuffers(n, v); });
        case LC32OpenGLESOpGenRenderbuffers:
            if(CurrentContextIsES1()) {
                return DispatchObjectOutputArray(call,
                    [](GLsizei n, GLuint *v) {
                        glGenRenderbuffersOES(n, v);
                    });
            }
            return DispatchObjectOutputArray(call,
                [](GLsizei n, GLuint *v) { glGenRenderbuffers(n, v); });
        case LC32OpenGLESOpGenTextures:
            return DispatchObjectOutputArray(call, [](GLsizei n, GLuint *v) { glGenTextures(n, v); });
        case LC32OpenGLESOpGenProgramPipelinesEXT:
            return DispatchObjectOutputArray(call,
                [](GLsizei n, GLuint *v) { glGenProgramPipelinesEXT(n, v); });
        case LC32OpenGLESOpGenQueriesEXT:
            return DispatchObjectOutputArray(call,
                [](GLsizei n, GLuint *v) { glGenQueriesEXT(n, v); });
        case LC32OpenGLESOpGenSamplers:
            return DispatchObjectOutputArray(call,
                [](GLsizei n, GLuint *v) { glGenSamplers(n, v); });
        case LC32OpenGLESOpGenTransformFeedbacks:
            return DispatchObjectOutputArray(call,
                [](GLsizei n, GLuint *v) { glGenTransformFeedbacks(n, v); });
        case LC32OpenGLESOpGenVertexArraysOES:
            return DispatchObjectOutputArray(call, [](GLsizei n, GLuint *v) { glGenVertexArraysOES(n, v); });
        case LC32OpenGLESOpGenerateMipmap:
            REQUIRE(1);
            if(CurrentContextIsES1()) {
                glGenerateMipmapOES(U(0));
            } else {
                glGenerateMipmap(U(0));
            }
            RecordTex2DMipmapsGenerated(U(0));
            return 0;
        case LC32OpenGLESOpHint:
            REQUIRE(2);
            if(!CurrentContextIsES1()) {
                const GLenum target = U(0);
                // Tolerate benign legacy ES1 hint targets on ES2/ES3.
                if(target == 0x0C50u || target == 0x0C51u ||
                   target == 0x0C52u || target == 0x0C54u) {
                    return 0;
                }
            }
            glHint(U(0), U(1));
            return 0;
        case LC32OpenGLESOpIsBuffer: REQUIRE(1); return glIsBuffer(U(0));
        case LC32OpenGLESOpIsEnabled: REQUIRE(1); return glIsEnabled(U(0));
        case LC32OpenGLESOpIsFramebuffer:
            REQUIRE(1);
            return CurrentContextIsES1()
                ? glIsFramebufferOES(U(0)) : glIsFramebuffer(U(0));
        case LC32OpenGLESOpIsProgram: REQUIRE(1); return glIsProgram(U(0));
        case LC32OpenGLESOpIsRenderbuffer:
            REQUIRE(1);
            return CurrentContextIsES1()
                ? glIsRenderbufferOES(U(0)) : glIsRenderbuffer(U(0));
        case LC32OpenGLESOpIsShader: REQUIRE(1); return glIsShader(U(0));
        case LC32OpenGLESOpIsTexture: REQUIRE(1); return glIsTexture(U(0));
        case LC32OpenGLESOpIsProgramPipelineEXT:
            REQUIRE(1); return glIsProgramPipelineEXT(U(0));
        case LC32OpenGLESOpIsQueryEXT:
            REQUIRE(1); return glIsQueryEXT(U(0));
        case LC32OpenGLESOpIsSampler:
            REQUIRE(1); return glIsSampler(U(0));
        case LC32OpenGLESOpIsTransformFeedback:
            REQUIRE(1); return glIsTransformFeedback(U(0));
        case LC32OpenGLESOpIsVertexArrayOES:
            REQUIRE(1); return glIsVertexArrayOES(U(0));
        case LC32OpenGLESOpIsSyncAPPLE: {
            REQUIRE(1);
            GLsync sync = LookupSync(U(0));
            return sync ? glIsSyncAPPLE(sync) : GL_FALSE;
        }
        case LC32OpenGLESOpLineWidth: REQUIRE(1); glLineWidth(F(0)); return 0;
        case LC32OpenGLESOpLinkProgram:
            REQUIRE(1);
            ForgetProgramAttributes(U(0));
            LC32_GL_TIME_NATIVE(LinkProgramWithOptionalReverseAttribs(U(0)));
            ForgetProgramAttributes(U(0));
            return 0;
        case LC32OpenGLESOpPixelStorei: REQUIRE(2); glPixelStorei(U(0), I(1)); return 0;
        case LC32OpenGLESOpPauseTransformFeedback:
            REQUIRE(0); glPauseTransformFeedback(); return 0;
        case LC32OpenGLESOpPolygonOffset: REQUIRE(2); glPolygonOffset(F(0), F(1)); return 0;
        case LC32OpenGLESOpPopGroupMarkerEXT:
            REQUIRE(0); glPopGroupMarkerEXT(); return 0;
        case LC32OpenGLESOpProgramParameteriEXT:
            REQUIRE(3); glProgramParameteriEXT(U(0), U(1), I(2)); return 0;
        case LC32OpenGLESOpProgramUniform1fEXT:
            REQUIRE(3); glProgramUniform1fEXT(U(0), I(1), F(2)); return 0;
        case LC32OpenGLESOpProgramUniform2fEXT:
            REQUIRE(4); glProgramUniform2fEXT(U(0), I(1), F(2), F(3)); return 0;
        case LC32OpenGLESOpProgramUniform3fEXT:
            REQUIRE(5); glProgramUniform3fEXT(U(0), I(1), F(2), F(3), F(4)); return 0;
        case LC32OpenGLESOpProgramUniform4fEXT:
            REQUIRE(6); glProgramUniform4fEXT(U(0), I(1), F(2), F(3), F(4), F(5)); return 0;
        case LC32OpenGLESOpProgramUniform1iEXT:
            REQUIRE(3); glProgramUniform1iEXT(U(0), I(1), I(2)); return 0;
        case LC32OpenGLESOpProgramUniform2iEXT:
            REQUIRE(4); glProgramUniform2iEXT(U(0), I(1), I(2), I(3)); return 0;
        case LC32OpenGLESOpProgramUniform3iEXT:
            REQUIRE(5); glProgramUniform3iEXT(U(0), I(1), I(2), I(3), I(4)); return 0;
        case LC32OpenGLESOpProgramUniform4iEXT:
            REQUIRE(6); glProgramUniform4iEXT(U(0), I(1), I(2), I(3), I(4), I(5)); return 0;
        case LC32OpenGLESOpProgramUniform1uiEXT:
            REQUIRE(3); glProgramUniform1uiEXT(U(0), I(1), U(2)); return 0;
        case LC32OpenGLESOpProgramUniform2uiEXT:
            REQUIRE(4); glProgramUniform2uiEXT(U(0), I(1), U(2), U(3)); return 0;
        case LC32OpenGLESOpProgramUniform3uiEXT:
            REQUIRE(5); glProgramUniform3uiEXT(U(0), I(1), U(2), U(3), U(4)); return 0;
        case LC32OpenGLESOpProgramUniform4uiEXT:
            REQUIRE(6); glProgramUniform4uiEXT(U(0), I(1), U(2), U(3), U(4), U(5)); return 0;
        case LC32OpenGLESOpReadBuffer:
            REQUIRE(1); glReadBuffer(U(0)); return 0;
        case LC32OpenGLESOpReleaseShaderCompiler: REQUIRE(0); glReleaseShaderCompiler(); return 0;
        case LC32OpenGLESOpRenderbufferStorage: {
            REQUIRE(4);
            const GLenum promotedFormat =
                PromoteRenderbufferInternalFormat(U(1));
            ForgetBoundDrawableRenderbuffer(U(0));
            ClearBoundRenderbufferSingleSampleMsaa(U(0));
            if(CurrentContextIsES1())
                glRenderbufferStorageOES(U(0), promotedFormat, I(2), I(3));
            else
                glRenderbufferStorage(U(0), promotedFormat, I(2), I(3));
            RecordBoundRenderbufferStorageFormat(U(0), promotedFormat, I(2),
                I(3));
            return 0;
        }
        case LC32OpenGLESOpRenderbufferStorageMultisampleAPPLE: {
            REQUIRE(5);
            const GLenum target = U(0);
            const GLsizei samples = I(1);
            const GLenum internalformat =
                PromoteRenderbufferInternalFormat(U(2));
            const GLsizei width = I(3);
            const GLsizei height = I(4);
            ForgetBoundDrawableRenderbuffer(target);
            ClearBoundRenderbufferStorageFormat(target);
            const bool hasAppleMsaa =
                ContextSupportsExtension("GL_APPLE_framebuffer_multisample");
            const bool es3 = CurrentContextIsES3();
            if(samples > 0) {
                PreservePendingGLErrors();
                if(es3 && !hasAppleMsaa) {
                    glRenderbufferStorageMultisample(target, samples,
                        internalformat, width, height);
                } else {
                    glRenderbufferStorageMultisampleAPPLE(target, samples,
                        internalformat, width, height);
                }
                GLenum msaaError = glGetError();
                if(es3 && hasAppleMsaa &&
                   (msaaError == GL_INVALID_ENUM ||
                    msaaError == GL_INVALID_OPERATION)) {
                    glRenderbufferStorageMultisample(target, samples,
                        internalformat, width, height);
                    msaaError = glGetError();
                }
                if(msaaError == GL_INVALID_ENUM ||
                   msaaError == GL_INVALID_OPERATION ||
                   msaaError == GL_INVALID_VALUE) {
                    static std::once_flag msaaFallbackLogOnce;
                    std::call_once(msaaFallbackLogOnce, [&]() {
                        NSLog(@"[LC32 OpenGLES] glRenderbufferStorageMultisampleAPPLE "
                              "failed (err=0x%x, samples=%d, format=0x%x, %dx%d); "
                              "falling back to single-sample storage",
                              msaaError, samples, internalformat, width, height);
                    });
                    if(CurrentContextIsES1()) {
                        glRenderbufferStorageOES(target, internalformat,
                            width, height);
                    } else {
                        glRenderbufferStorage(target, internalformat,
                            width, height);
                    }
                    MarkBoundRenderbufferSingleSampleMsaa(target);
                    RecordBoundRenderbufferStorageFormat(target, internalformat,
                        width, height);
                } else if(msaaError != GL_NO_ERROR) {
                    SetBridgeError(msaaError);
                } else {
                    ClearBoundRenderbufferSingleSampleMsaa(target);
                }
            } else {
                ClearBoundRenderbufferSingleSampleMsaa(target);
                if(es3 && !hasAppleMsaa) {
                    glRenderbufferStorageMultisample(target, samples,
                        internalformat, width, height);
                } else {
                    glRenderbufferStorageMultisampleAPPLE(target, samples,
                        internalformat, width, height);
                }
            }
            return 0;
        }
        case LC32OpenGLESOpResolveMultisampleFramebufferAPPLE: {
            REQUIRE(0);
            const bool es3 = CurrentContextIsES3();
            const bool hasAppleMsaa =
                ContextSupportsExtension("GL_APPLE_framebuffer_multisample");
            GLint readFbo = 0;
            GLint drawFbo = 0;
#ifdef GL_READ_FRAMEBUFFER_BINDING
            if(es3) {
                glGetIntegerv(GL_READ_FRAMEBUFFER_BINDING, &readFbo);
                glGetIntegerv(GL_DRAW_FRAMEBUFFER_BINDING, &drawFbo);
            }
#endif
            GLuint readRb = 0;
            GLint readW = 0;
            GLint readH = 0;
            const bool haveReadSize =
                QueryReadColorAttachmentRenderbufferSize(readRb, readW, readH);
            if(readRb && IsRenderbufferSingleSampleMsaa(readRb)) {
                if(es3 && readFbo != drawFbo && haveReadSize) {
                    BlitFramebufferWithoutScissor(0, 0, readW, readH,
                        0, 0, readW, readH, GL_COLOR_BUFFER_BIT, GL_NEAREST);
                }
                return 0;
            }
            if(es3 && !hasAppleMsaa) {
                if(readFbo != drawFbo && haveReadSize) {
                    BlitFramebufferWithoutScissor(0, 0, readW, readH,
                        0, 0, readW, readH,
                        GL_COLOR_BUFFER_BIT, GL_NEAREST);
                }
                return 0;
            }
            if(es3) {
                PreservePendingGLErrors();
                glResolveMultisampleFramebufferAPPLE();
                const GLenum resolveError = glGetError();
                if(resolveError == GL_INVALID_ENUM ||
                   resolveError == GL_INVALID_OPERATION) {
                    if(readFbo != drawFbo && haveReadSize) {
                        BlitFramebufferWithoutScissor(0, 0, readW, readH,
                            0, 0, readW, readH,
                            GL_COLOR_BUFFER_BIT, GL_NEAREST);
                    } else {
                        SetBridgeError(resolveError);
                    }
                } else if(resolveError != GL_NO_ERROR) {
                    SetBridgeError(resolveError);
                }
                return 0;
            }
            glResolveMultisampleFramebufferAPPLE();
            return 0;
        }
        case LC32OpenGLESOpResumeTransformFeedback:
            REQUIRE(0); glResumeTransformFeedback(); return 0;
        case LC32OpenGLESOpSampleCoverage: REQUIRE(2); glSampleCoverage(F(0), U(1)); return 0;
        case LC32OpenGLESOpSamplerParameterf:
            REQUIRE(3); glSamplerParameterf(U(0), U(1), F(2)); return 0;
        case LC32OpenGLESOpSamplerParameteri:
            REQUIRE(3); glSamplerParameteri(U(0), U(1), I(2)); return 0;
        case LC32OpenGLESOpScissor: REQUIRE(4); glScissor(I(0), I(1), I(2), I(3)); return 0;
        case LC32OpenGLESOpStencilFunc: REQUIRE(3); glStencilFunc(U(0), I(1), U(2)); return 0;
        case LC32OpenGLESOpStencilFuncSeparate: REQUIRE(4); glStencilFuncSeparate(U(0), U(1), I(2), U(3)); return 0;
        case LC32OpenGLESOpStencilMask: REQUIRE(1); glStencilMask(U(0)); return 0;
        case LC32OpenGLESOpStencilMaskSeparate: REQUIRE(2); glStencilMaskSeparate(U(0), U(1)); return 0;
        case LC32OpenGLESOpStencilOp: REQUIRE(3); glStencilOp(U(0), U(1), U(2)); return 0;
        case LC32OpenGLESOpStencilOpSeparate: REQUIRE(4); glStencilOpSeparate(U(0), U(1), U(2), U(3)); return 0;
        case LC32OpenGLESOpTexParameterf: {
            REQUIRE(3);
            const GLenum target = U(0);
            const GLenum pname = U(1);
            GLfloat param = F(2);
            if(MaybeInterceptShadowCompareTexParameter(
                   target, pname, static_cast<GLint>(param))) {
                return 0;
            }
            if(pname == kGlGenerateMipmap && !CurrentContextIsES1()) {
                RecordGenerateMipmapFlag(target, param != 0.0f);
                return 0;
            }
            if(target == GL_TEXTURE_2D &&
               (pname == GL_TEXTURE_MIN_FILTER ||
                pname == GL_TEXTURE_WRAP_S ||
                pname == GL_TEXTURE_WRAP_T)) {
                RecordTex2DFilterOrWrap(
                    target, pname, static_cast<GLenum>(param));
                if(FixTextureMinFilterEnabled()) {
                    glTexParameterf(target, pname, param);
                    ApplyNpotTextureClampIfNeeded(target);
                    return 0;
                }
            }
            glTexParameterf(target, pname, param);
            return 0;
        }
        case LC32OpenGLESOpTexParameteri: {
            REQUIRE(3);
            const GLenum target = U(0);
            const GLenum pname = U(1);
            GLint param = I(2);
            if(MaybeInterceptShadowCompareTexParameter(target, pname, param)) {
                return 0;
            }
            if(pname == kGlGenerateMipmap && !CurrentContextIsES1()) {
                RecordGenerateMipmapFlag(target, param != 0);
                return 0;
            }
            if(target == GL_TEXTURE_2D &&
               (pname == GL_TEXTURE_MIN_FILTER ||
                pname == GL_TEXTURE_WRAP_S ||
                pname == GL_TEXTURE_WRAP_T)) {
                RecordTex2DFilterOrWrap(
                    target, pname, static_cast<GLenum>(param));
                if(FixTextureMinFilterEnabled()) {
                    glTexParameteri(target, pname, param);
                    ApplyNpotTextureClampIfNeeded(target);
                    return 0;
                }
            }
            glTexParameteri(target, pname, param);
            return 0;
        }
        case LC32OpenGLESOpTexStorage2DEXT: {
            REQUIRE(5);
            const GLenum target = U(0);
            const GLsizei levels = I(1);
            const GLenum internalformat = U(2);
            const GLsizei width = I(3);
            const GLsizei height = I(4);
            bool pvrtc2bpp = false;
            bool pvrtcAlpha = false;
            bool pvrtcSrgb = false;
            if(IsPvrtc1Format(internalformat, pvrtc2bpp, pvrtcAlpha,
                              &pvrtcSrgb) &&
               !(pvrtcSrgb ? ContextSupportsPVRTCSrgb()
                           : ContextSupportsPVRTC())) {
                if(levels <= 0 || width <= 0 || height <= 0) {
                    SetBridgeError(GL_INVALID_VALUE);
                    return 0;
                }
                if(!pvrtcSrgb &&
                   RecordPvrtcTexStorageForBoundTexture(target, levels, width,
                                                         height, pvrtc2bpp,
                                                         pvrtcAlpha)) {
                    return 0;
                }
            }
            ClearPvrtcTexStorageForBoundTexture(target);
            glTexStorage2DEXT(target, levels, internalformat, width, height);
            return 0;
        }
        case LC32OpenGLESOpTexStorage3D:
            REQUIRE(6); glTexStorage3D(U(0), I(1), U(2), I(3), I(4), I(5)); return 0;
        case LC32OpenGLESOpUniform1f: REQUIRE(2); glUniform1f(I(0), F(1)); return 0;
        case LC32OpenGLESOpUniform1i: REQUIRE(2); glUniform1i(I(0), I(1)); return 0;
        case LC32OpenGLESOpUniform2f: REQUIRE(3); glUniform2f(I(0), F(1), F(2)); return 0;
        case LC32OpenGLESOpUniform2i: REQUIRE(3); glUniform2i(I(0), I(1), I(2)); return 0;
        case LC32OpenGLESOpUniform3f: REQUIRE(4); glUniform3f(I(0), F(1), F(2), F(3)); return 0;
        case LC32OpenGLESOpUniform3i: REQUIRE(4); glUniform3i(I(0), I(1), I(2), I(3)); return 0;
        case LC32OpenGLESOpUniform4f: REQUIRE(5); glUniform4f(I(0), F(1), F(2), F(3), F(4)); return 0;
        case LC32OpenGLESOpUniform4i: REQUIRE(5); glUniform4i(I(0), I(1), I(2), I(3), I(4)); return 0;
        case LC32OpenGLESOpUniform1ui:
            REQUIRE(2); glUniform1ui(I(0), U(1)); return 0;
        case LC32OpenGLESOpUniform2ui:
            REQUIRE(3); glUniform2ui(I(0), U(1), U(2)); return 0;
        case LC32OpenGLESOpUniform3ui:
            REQUIRE(4); glUniform3ui(I(0), U(1), U(2), U(3)); return 0;
        case LC32OpenGLESOpUniform4ui:
            REQUIRE(5); glUniform4ui(I(0), U(1), U(2), U(3), U(4)); return 0;
        case LC32OpenGLESOpUniformBlockBinding:
            REQUIRE(3); glUniformBlockBinding(U(0), U(1), U(2)); return 0;
        case LC32OpenGLESOpUseProgram: REQUIRE(1); glUseProgram(U(0)); return 0;
        case LC32OpenGLESOpValidateProgram: REQUIRE(1); glValidateProgram(U(0)); return 0;
        case LC32OpenGLESOpUseProgramStagesEXT:
            REQUIRE(3); glUseProgramStagesEXT(U(0), U(1), U(2)); return 0;
        case LC32OpenGLESOpValidateProgramPipelineEXT:
            REQUIRE(1); glValidateProgramPipelineEXT(U(0)); return 0;
        case LC32OpenGLESOpVertexAttribDivisorEXT:
            REQUIRE(2);
            glVertexAttribDivisorEXT(U(0), U(1));
            if(VertexAttribIndexValid(U(0)))
                SetVertexAttribDivisor(U(0), U(1));
            return 0;
        case LC32OpenGLESOpWaitSyncAPPLE: {
            REQUIRE(3);
            GLsync sync = LookupSync(U(0));
            if(!sync) {
                SetBridgeError(GL_INVALID_VALUE);
                return 0;
            }
            glWaitSyncAPPLE(sync, U(1), Q(2));
            return 0;
        }
        case LC32OpenGLESOpVertexAttrib1f: REQUIRE(2); glVertexAttrib1f(U(0), F(1)); return 0;
        case LC32OpenGLESOpVertexAttrib2f: REQUIRE(3); glVertexAttrib2f(U(0), F(1), F(2)); return 0;
        case LC32OpenGLESOpVertexAttrib3f: REQUIRE(4); glVertexAttrib3f(U(0), F(1), F(2), F(3)); return 0;
        case LC32OpenGLESOpVertexAttrib4f: REQUIRE(5); glVertexAttrib4f(U(0), F(1), F(2), F(3), F(4)); return 0;
        case LC32OpenGLESOpVertexAttribI4i:
            REQUIRE(5); glVertexAttribI4i(U(0), I(1), I(2), I(3), I(4)); return 0;
        case LC32OpenGLESOpVertexAttribI4ui:
            REQUIRE(5); glVertexAttribI4ui(U(0), U(1), U(2), U(3), U(4)); return 0;
        case LC32OpenGLESOpViewport: REQUIRE(4); glViewport(I(0), I(1), I(2), I(3)); return 0;
        case LC32OpenGLESOpAlphaFunc: REQUIRE(2); glAlphaFunc(U(0), F(1)); return 0;
        case LC32OpenGLESOpAlphaFuncx: REQUIRE(2); glAlphaFuncx(U(0), I(1)); return 0;
        case LC32OpenGLESOpClearColorx: REQUIRE(4); glClearColorx(I(0), I(1), I(2), I(3)); return 0;
        case LC32OpenGLESOpClearDepthx: REQUIRE(1); glClearDepthx(I(0)); return 0;
        case LC32OpenGLESOpColor4f: REQUIRE(4); glColor4f(F(0), F(1), F(2), F(3)); return 0;
        case LC32OpenGLESOpColor4ub: REQUIRE(4); glColor4ub(U(0), U(1), U(2), U(3)); return 0;
        case LC32OpenGLESOpColor4x: REQUIRE(4); glColor4x(I(0), I(1), I(2), I(3)); return 0;
        case LC32OpenGLESOpDepthRangex: REQUIRE(2); glDepthRangex(I(0), I(1)); return 0;
        case LC32OpenGLESOpDisableClientState:
            REQUIRE(1);
            glDisableClientState(U(0));
            SetClientStateEnabled(U(0), false);
            return 0;
        case LC32OpenGLESOpEnableClientState:
            REQUIRE(1);
            glEnableClientState(U(0));
            SetClientStateEnabled(U(0), true);
            return 0;
        case LC32OpenGLESOpFogf: REQUIRE(2); glFogf(U(0), F(1)); return 0;
        case LC32OpenGLESOpFogx: REQUIRE(2); glFogx(U(0), I(1)); return 0;
        case LC32OpenGLESOpFrustumf: REQUIRE(6); glFrustumf(F(0), F(1), F(2), F(3), F(4), F(5)); return 0;
        case LC32OpenGLESOpFrustumx: REQUIRE(6); glFrustumx(I(0), I(1), I(2), I(3), I(4), I(5)); return 0;
        case LC32OpenGLESOpLightModelf: REQUIRE(2); glLightModelf(U(0), F(1)); return 0;
        case LC32OpenGLESOpLightModelx: REQUIRE(2); glLightModelx(U(0), I(1)); return 0;
        case LC32OpenGLESOpLightf: REQUIRE(3); glLightf(U(0), U(1), F(2)); return 0;
        case LC32OpenGLESOpLightx: REQUIRE(3); glLightx(U(0), U(1), I(2)); return 0;
        case LC32OpenGLESOpLineWidthx: REQUIRE(1); glLineWidthx(I(0)); return 0;
        case LC32OpenGLESOpLoadIdentity: REQUIRE(0); glLoadIdentity(); return 0;
        case LC32OpenGLESOpLogicOp: REQUIRE(1); glLogicOp(U(0)); return 0;
        case LC32OpenGLESOpMaterialf: REQUIRE(3); glMaterialf(U(0), U(1), F(2)); return 0;
        case LC32OpenGLESOpMaterialx: REQUIRE(3); glMaterialx(U(0), U(1), I(2)); return 0;
        case LC32OpenGLESOpMatrixMode: {
            REQUIRE(1);
            GLenum mode = U(0);
            if(mode == 0x0BA6u) mode = 0x1700u;
            glMatrixMode(mode);
            return 0;
        }
        case LC32OpenGLESOpMultiTexCoord4f: REQUIRE(5); glMultiTexCoord4f(U(0), F(1), F(2), F(3), F(4)); return 0;
        case LC32OpenGLESOpMultiTexCoord4x: REQUIRE(5); glMultiTexCoord4x(U(0), I(1), I(2), I(3), I(4)); return 0;
        case LC32OpenGLESOpNormal3f: REQUIRE(3); glNormal3f(F(0), F(1), F(2)); return 0;
        case LC32OpenGLESOpNormal3x: REQUIRE(3); glNormal3x(I(0), I(1), I(2)); return 0;
        case LC32OpenGLESOpOrthof: REQUIRE(6); glOrthof(F(0), F(1), F(2), F(3), F(4), F(5)); return 0;
        case LC32OpenGLESOpOrthox: REQUIRE(6); glOrthox(I(0), I(1), I(2), I(3), I(4), I(5)); return 0;
        case LC32OpenGLESOpPointParameterf: REQUIRE(2); glPointParameterf(U(0), F(1)); return 0;
        case LC32OpenGLESOpPointParameterx: REQUIRE(2); glPointParameterx(U(0), I(1)); return 0;
        case LC32OpenGLESOpPointSize: REQUIRE(1); glPointSize(F(0)); return 0;
        case LC32OpenGLESOpPointSizex: REQUIRE(1); glPointSizex(I(0)); return 0;
        case LC32OpenGLESOpPolygonOffsetx: REQUIRE(2); glPolygonOffsetx(I(0), I(1)); return 0;
        case LC32OpenGLESOpPopMatrix: REQUIRE(0); glPopMatrix(); return 0;
        case LC32OpenGLESOpPushMatrix: REQUIRE(0); glPushMatrix(); return 0;
        case LC32OpenGLESOpRotatef: REQUIRE(4); glRotatef(F(0), F(1), F(2), F(3)); return 0;
        case LC32OpenGLESOpRotatex: REQUIRE(4); glRotatex(I(0), I(1), I(2), I(3)); return 0;
        case LC32OpenGLESOpSampleCoveragex: REQUIRE(2); glSampleCoveragex(I(0), U(1)); return 0;
        case LC32OpenGLESOpScalef: REQUIRE(3); glScalef(F(0), F(1), F(2)); return 0;
        case LC32OpenGLESOpScalex: REQUIRE(3); glScalex(I(0), I(1), I(2)); return 0;
        case LC32OpenGLESOpShadeModel: REQUIRE(1); glShadeModel(U(0)); return 0;
        case LC32OpenGLESOpTexEnvx: REQUIRE(3); glTexEnvx(U(0), U(1), I(2)); return 0;
        case LC32OpenGLESOpTexParameterx: {
            REQUIRE(3);
            const GLenum target = U(0);
            const GLenum pname = U(1);
            GLfixed param = I(2);
            if(pname == kGlGenerateMipmap && !CurrentContextIsES1()) {
                RecordGenerateMipmapFlag(target, param != 0);
                return 0;
            }
            if(target == GL_TEXTURE_2D &&
               (pname == GL_TEXTURE_MIN_FILTER ||
                pname == GL_TEXTURE_WRAP_S ||
                pname == GL_TEXTURE_WRAP_T)) {
                RecordTex2DFilterOrWrap(
                    target, pname, static_cast<GLenum>(param));
                if(FixTextureMinFilterEnabled()) {
                    glTexParameterx(target, pname, param);
                    ApplyNpotTextureClampIfNeeded(target);
                    return 0;
                }
            }
            glTexParameterx(target, pname, param);
            return 0;
        }
        case LC32OpenGLESOpTranslatef: REQUIRE(3); glTranslatef(F(0), F(1), F(2)); return 0;
        case LC32OpenGLESOpTranslatex: REQUIRE(3); glTranslatex(I(0), I(1), I(2)); return 0;
        case LC32OpenGLESOpCurrentPaletteMatrixOES:
            REQUIRE(1); glCurrentPaletteMatrixOES(U(0)); return 0;
        case LC32OpenGLESOpLoadPaletteFromModelViewMatrixOES:
            REQUIRE(0); glLoadPaletteFromModelViewMatrixOES(); return 0;
        case LC32OpenGLESOpDrawTexfOES:
            REQUIRE(5); glDrawTexfOES(F(0), F(1), F(2), F(3), F(4)); return 0;
        case LC32OpenGLESOpDrawTexiOES:
            REQUIRE(5); glDrawTexiOES(I(0), I(1), I(2), I(3), I(4)); return 0;
        case LC32OpenGLESOpDrawTexsOES:
            REQUIRE(5); glDrawTexsOES(I(0), I(1), I(2), I(3), I(4)); return 0;
        case LC32OpenGLESOpDrawTexxOES:
            REQUIRE(5); glDrawTexxOES(I(0), I(1), I(2), I(3), I(4)); return 0;
        case LC32OpenGLESOpBindRenderbufferOES: REQUIRE(2); glBindRenderbufferOES(U(0), U(1)); return 0;
        case LC32OpenGLESOpFramebufferRenderbufferOES:
            REQUIRE(4);
            if(MaybeAutoPackDepthStencil(U(0), U(1), U(2), U(3))) {
                RecordFboAttachment(U(0), U(1), GL_RENDERBUFFER, 0, U(3), 0, 0);
                return 0;
            }
            glFramebufferRenderbufferOES(U(0), U(1), U(2), U(3));
            RecordFboAttachment(U(0), U(1), GL_RENDERBUFFER, 0, U(3), 0, 0);
            return 0;
        case LC32OpenGLESOpGenRenderbuffersOES:
            return DispatchObjectOutputArray(call, [](GLsizei n, GLuint *v) { glGenRenderbuffersOES(n, v); });
        case LC32OpenGLESOpRenderbufferStorageOES: {
            REQUIRE(4);
            const GLenum promotedFormat =
                PromoteRenderbufferInternalFormat(U(1));
            ForgetBoundDrawableRenderbuffer(U(0));
            ClearBoundRenderbufferSingleSampleMsaa(U(0));
            glRenderbufferStorageOES(U(0), promotedFormat, I(2), I(3));
            RecordBoundRenderbufferStorageFormat(U(0), promotedFormat, I(2),
                I(3));
            return 0;
        }
        default:
            break;
    }

    /* Pointer-bearing and variable-length calls are kept out of the terse cases. */
    switch(static_cast<LC32OpenGLESOpcode>(opcode)) {
        case LC32OpenGLESOpClearBufferfv:
        case LC32OpenGLESOpClearBufferiv:
        case LC32OpenGLESOpClearBufferuiv: {
            REQUIRE(3);
            const size_t count = ClearBufferElementCount(U(0));
            if(!count) {
                const GLuint dummy[4] = {};
                if(opcode == LC32OpenGLESOpClearBufferfv)
                    glClearBufferfv(U(0), I(1),
                        reinterpret_cast<const GLfloat *>(dummy));
                else if(opcode == LC32OpenGLESOpClearBufferiv)
                    glClearBufferiv(U(0), I(1),
                        reinterpret_cast<const GLint *>(dummy));
                else
                    glClearBufferuiv(U(0), I(1), dummy);
                return 0;
            }
            if(opcode == LC32OpenGLESOpClearBufferfv) {
                std::vector<GLfloat> values;
                if(!ReadGuestArray(U(2), count, values)) return 0;
                glClearBufferfv(U(0), I(1), values.data());
            } else if(opcode == LC32OpenGLESOpClearBufferiv) {
                std::vector<GLint> values;
                if(!ReadGuestArray(U(2), count, values)) return 0;
                glClearBufferiv(U(0), I(1), values.data());
            } else {
                std::vector<GLuint> values;
                if(!ReadGuestArray(U(2), count, values)) return 0;
                glClearBufferuiv(U(0), I(1), values.data());
            }
            return 0;
        }
        case LC32OpenGLESOpCompressedTexImage3D:
        case LC32OpenGLESOpCompressedTexSubImage3D: {
            const bool image = opcode == LC32OpenGLESOpCompressedTexImage3D;
            if(!RequireSlots(call, image ? 9 : 11)) return 0;
            const size_t sizeSlot = image ? 7 : 9;
            const size_t pointerSlot = image ? 8 : 10;
            const int32_t signedSize = I(sizeSlot);
            if(signedSize < 0) {
                SetBridgeError(GL_INVALID_VALUE);
                return 0;
            }
            GLint unpackBuffer = 0;
            glGetIntegerv(GL_PIXEL_UNPACK_BUFFER_BINDING, &unpackBuffer);
            std::vector<uint8_t> bytes;
            const void *data = nullptr;
            if(unpackBuffer) {
                data = reinterpret_cast<const void *>(
                    static_cast<uintptr_t>(U(pointerSlot)));
            } else if(signedSize && U(pointerSlot)) {
                if(!ReadGuestBytes(U(pointerSlot), signedSize, bytes)) return 0;
                data = bytes.data();
            } else if(signedSize && !image) {
                SetBridgeError(GL_INVALID_VALUE);
                return 0;
            }
            if(image) {
                glCompressedTexImage3D(U(0), I(1), U(2), I(3), I(4), I(5),
                    I(6), signedSize, data);
            } else {
                glCompressedTexSubImage3D(U(0), I(1), I(2), I(3), I(4),
                    I(5), I(6), I(7), U(8), signedSize, data);
            }
            return 0;
        }
        case LC32OpenGLESOpDrawBuffers: {
            REQUIRE(2);
            size_t count;
            if(!ReadCount(I(0), 1, count)) return 0;
            std::vector<GLenum> values;
            if(!ReadGuestArray(U(1), count, values)) return 0;
            glDrawBuffers(I(0), values.data());
            return 0;
        }
        case LC32OpenGLESOpInvalidateFramebuffer:
        case LC32OpenGLESOpInvalidateSubFramebuffer: {
            const uint32_t required =
                opcode == LC32OpenGLESOpInvalidateSubFramebuffer ? 7 : 3;
            if(!RequireSlots(call, required)) return 0;
            size_t count;
            if(!ReadCount(I(1), 1, count)) return 0;
            std::vector<GLenum> values;
            if(!ReadGuestArray(U(2), count, values)) return 0;
            if(opcode == LC32OpenGLESOpInvalidateFramebuffer)
                glInvalidateFramebuffer(U(0), I(1), values.data());
            else
                glInvalidateSubFramebuffer(U(0), I(1), values.data(),
                    I(3), I(4), I(5), I(6));
            return 0;
        }
        case LC32OpenGLESOpProgramBinary: {
            REQUIRE(4);
            // Program binaries are hidden from guests so host driver formats
            // never leak across architectures or driver versions.
            SetBridgeError(GL_INVALID_ENUM);
            return 0;
        }
        case LC32OpenGLESOpGetActiveUniformBlockName: {
            REQUIRE(5);
            return DispatchOutputString(call, 2, 3, 4,
                [&](GLsizei size, GLsizei *length, GLchar *name) {
                    glGetActiveUniformBlockName(U(0), U(1), size, length,
                        name);
                });
        }
        case LC32OpenGLESOpGetActiveUniformBlockiv: {
            REQUIRE(4);
            const size_t count = UniformBlockElementCount(U(0), U(1), U(2));
            if(count == std::numeric_limits<size_t>::max()) {
                SetBridgeError(GL_INVALID_VALUE);
                return 0;
            }
            std::vector<GLint> values(std::max<size_t>(count, 1));
            glGetActiveUniformBlockiv(U(0), U(1), U(2), values.data());
            WriteGuestArray(U(3), values.data(), count);
            return 0;
        }
        case LC32OpenGLESOpGetActiveUniformsiv: {
            REQUIRE(5);
            size_t count;
            if(!ReadCount(I(1), 1, count)) return 0;
            std::vector<GLuint> indices;
            std::vector<GLint> values(count);
            if(!ReadGuestArray(U(2), count, indices)) return 0;
            glGetActiveUniformsiv(U(0), I(1), indices.data(), U(3),
                values.data());
            WriteGuestArray(U(4), values.data(), count);
            return 0;
        }
        case LC32OpenGLESOpGetBufferParameteri64v: {
            REQUIRE(3);
            GLint64 value = 0;
            glGetBufferParameteri64v(U(0), U(1), &value);
            WriteGuestArray(U(2), &value, 1);
            return 0;
        }
        case LC32OpenGLESOpGetFragDataLocation: {
            REQUIRE(2);
            std::string name;
            if(!ReadGuestCString(U(1), name)) return static_cast<uint32_t>(-1);
            return static_cast<uint32_t>(
                glGetFragDataLocation(U(0), name.c_str()));
        }
        case LC32OpenGLESOpGetInteger64i_v: {
            REQUIRE(3);
            GLint64 value = 0;
            glGetInteger64i_v(U(0), U(1), &value);
            WriteGuestArray(U(2), &value, 1);
            return 0;
        }
        case LC32OpenGLESOpGetIntegeri_v: {
            REQUIRE(3);
            GLint value = 0;
            glGetIntegeri_v(U(0), U(1), &value);
            WriteGuestArray(U(2), &value, 1);
            return 0;
        }
        case LC32OpenGLESOpGetInternalformativ: {
            REQUIRE(5);
            size_t byteCount;
            if(!ReadCount(I(3), sizeof(GLint), byteCount)) return 0;
            if(!GuestRangeValid(U(4), byteCount) ||
               (byteCount && !U(4))) {
                SetBridgeError(GL_INVALID_VALUE);
                return 0;
            }
            const size_t count = byteCount / sizeof(GLint);
            std::vector<GLint> values;
            try {
                values.resize(count);
            } catch(const std::bad_alloc &) {
                SetBridgeError(GL_OUT_OF_MEMORY);
                return 0;
            }
            glGetInternalformativ(U(0), U(1), U(2), I(3),
                count ? values.data() : nullptr);
            WriteGuestArray(U(4), values.data(), count);
            return 0;
        }
        case LC32OpenGLESOpGetProgramBinary: {
            REQUIRE(5);
            const GLsizei zeroLength = 0;
            if(U(2)) WriteGuestArray(U(2), &zeroLength, 1);
            SetBridgeError(GL_INVALID_OPERATION);
            return 0;
        }
        case LC32OpenGLESOpGetSamplerParameterfv:
        case LC32OpenGLESOpGetSamplerParameteriv: {
            REQUIRE(3);
            const size_t count = SamplerParameterElementCount(U(1));
            if(!count) {
                SetBridgeError(GL_INVALID_ENUM);
                return 0;
            }
            if(opcode == LC32OpenGLESOpGetSamplerParameterfv) {
                std::vector<GLfloat> values(count);
                glGetSamplerParameterfv(U(0), U(1), values.data());
                WriteGuestArray(U(2), values.data(), count);
            } else {
                std::vector<GLint> values(count);
                glGetSamplerParameteriv(U(0), U(1), values.data());
                WriteGuestArray(U(2), values.data(), count);
            }
            return 0;
        }
        case LC32OpenGLESOpGetStringiLength: {
            REQUIRE(2);
            const GLubyte *value = QueryAugmentedStringi(U(0), U(1));
            if(!value) return 0;
            const size_t length =
                strlen(reinterpret_cast<const char *>(value)) + 1;
            return length <= UINT32_MAX ? static_cast<uint32_t>(length) : 0;
        }
        case LC32OpenGLESOpGetStringiCopy: {
            REQUIRE(4);
            const GLubyte *value = QueryAugmentedStringi(U(0), U(1));
            if(!value) return 0;
            const size_t length =
                strlen(reinterpret_cast<const char *>(value)) + 1;
            if(length > U(3) || length > UINT32_MAX ||
               !WriteGuestBytes(U(2), value, length)) return 0;
            return static_cast<uint32_t>(length);
        }
        case LC32OpenGLESOpGetTransformFeedbackVarying: {
            REQUIRE(7);
            const int32_t size = I(2);
            if(size < 0 || static_cast<size_t>(size) > kMaximumString ||
               (size && !U(6))) {
                SetBridgeError(GL_INVALID_VALUE);
                return 0;
            }
            std::vector<GLchar> name(static_cast<size_t>(size), 0);
            GLsizei length = 0;
            GLsizei varyingSize = 0;
            GLenum type = 0;
            glGetTransformFeedbackVarying(U(0), U(1), size, &length,
                &varyingSize, &type, size ? name.data() : nullptr);
            if(U(3)) WriteGuestArray(U(3), &length, 1);
            if(U(4)) WriteGuestArray(U(4), &varyingSize, 1);
            if(U(5)) WriteGuestArray(U(5), &type, 1);
            if(size) {
                const size_t written = std::min(static_cast<size_t>(size),
                    length >= 0 ? static_cast<size_t>(length) + 1 : size_t{0});
                WriteGuestArray(U(6), name.data(), written);
            }
            return 0;
        }
        case LC32OpenGLESOpGetUniformBlockIndex: {
            REQUIRE(2);
            std::string name;
            if(!ReadGuestCString(U(1), name)) return GL_INVALID_INDEX;
            return glGetUniformBlockIndex(U(0), name.c_str());
        }
        case LC32OpenGLESOpGetUniformIndices: {
            REQUIRE(4);
            size_t count;
            if(!ReadCount(I(1), 1, count)) return 0;
            std::vector<uint32_t> guestNames;
            if(!ReadGuestArray(U(2), count, guestNames)) return 0;
            std::vector<std::string> storage(count);
            std::vector<const GLchar *> names(count);
            size_t total = 0;
            for(size_t i = 0; i < count; ++i) {
                if(!ReadGuestCString(guestNames[i], storage[i])) return 0;
                if(storage[i].size() > kMaximumString - total) {
                    SetBridgeError(GL_INVALID_VALUE);
                    return 0;
                }
                total += storage[i].size();
                names[i] = storage[i].c_str();
            }
            std::vector<GLuint> indices(count);
            glGetUniformIndices(U(0), I(1), names.data(), indices.data());
            WriteGuestArray(U(3), indices.data(), count);
            return 0;
        }
        case LC32OpenGLESOpGetUniformuiv: {
            REQUIRE(3);
            const size_t count = UniformElementCount(U(0), I(1));
            if(!count) {
                SetBridgeError(GL_INVALID_OPERATION);
                return 0;
            }
            std::vector<GLuint> values(count);
            glGetUniformuiv(U(0), I(1), values.data());
            WriteGuestArray(U(2), values.data(), count);
            return 0;
        }
        case LC32OpenGLESOpGetVertexAttribIiv:
        case LC32OpenGLESOpGetVertexAttribIuiv: {
            REQUIRE(3);
            const size_t count = VertexAttribElementCount(U(1));
            if(!count) {
                SetBridgeError(GL_INVALID_ENUM);
                return 0;
            }
            if(opcode == LC32OpenGLESOpGetVertexAttribIiv) {
                std::vector<GLint> values(count);
                glGetVertexAttribIiv(U(0), U(1), values.data());
                WriteGuestArray(U(2), values.data(), count);
            } else {
                std::vector<GLuint> values(count);
                glGetVertexAttribIuiv(U(0), U(1), values.data());
                WriteGuestArray(U(2), values.data(), count);
            }
            return 0;
        }
        case LC32OpenGLESOpCompressedTexImage2D:
        case LC32OpenGLESOpCompressedTexSubImage2D: {
            const bool image = opcode == LC32OpenGLESOpCompressedTexImage2D;
            if(!RequireSlots(call, image ? 8 : 9)) return 0;
            const size_t sizeSlot = image ? 6 : 7;
            const size_t pointerSlot = image ? 7 : 8;
            const int32_t signedSize = I(sizeSlot);
            if(signedSize < 0) {
                SetBridgeError(GL_INVALID_VALUE);
                return 0;
            }
            GLint unpackBuffer = 0;
            if(CurrentContextIsES3())
                glGetIntegerv(GL_PIXEL_UNPACK_BUFFER_BINDING, &unpackBuffer);
            std::vector<uint8_t> bytes;
            const void *data = nullptr;
            if(unpackBuffer) {
                data = reinterpret_cast<const void *>(
                    static_cast<uintptr_t>(U(pointerSlot)));
            } else if(signedSize && U(pointerSlot)) {
                if(!ReadGuestBytes(U(pointerSlot), signedSize, bytes))
                    return 0;
                data = bytes.data();
            } else if(signedSize && !image) {
                SetBridgeError(GL_INVALID_VALUE);
                return 0;
            }
            const GLenum format = image ? U(2) : U(6);
            bool pvrtc2bpp = false;
            bool pvrtcAlpha = false;
            bool pvrtcSrgb = false;
            if(!unpackBuffer &&
               IsPvrtc1Format(format, pvrtc2bpp, pvrtcAlpha, &pvrtcSrgb)) {
                const GLenum target = U(0);
                const GLint level = I(1);
                const GLint xoffset = image ? 0 : I(2);
                const GLint yoffset = image ? 0 : I(3);
                const GLsizei width = image ? I(3) : I(4);
                const GLsizei height = image ? I(4) : I(5);
                const GLint border = image ? I(5) : 0;
                const size_t dataSize = static_cast<size_t>(signedSize);
                const bool nativeSupported = pvrtcSrgb
                    ? ContextSupportsPVRTCSrgb()
                    : ContextSupportsPVRTC();
                if(!nativeSupported) {
                    UploadPvrtcFallback(image, target, level, xoffset, yoffset,
                        width, height, border, pvrtc2bpp, pvrtcAlpha,
                        pvrtcSrgb, dataSize, data);
                    return 0;
                }
                PreservePendingGLErrors();
                if(image) {
                    glCompressedTexImage2D(target, level, format, width,
                        height, border, signedSize, data);
                } else {
                    glCompressedTexSubImage2D(target, level, xoffset, yoffset,
                        width, height, format, signedSize, data);
                }
                const GLenum error = glGetError();
                if(error == GL_INVALID_ENUM) {
                    UploadPvrtcFallback(image, target, level, xoffset, yoffset,
                        width, height, border, pvrtc2bpp, pvrtcAlpha,
                        pvrtcSrgb, dataSize, data);
                } else if(error != GL_NO_ERROR) {
                    SetBridgeError(error);
                }
                return 0;
            }
            if(!unpackBuffer && format == kEtc1Rgb8Oes) {
                const GLenum target = U(0);
                const GLint level = I(1);
                const GLint xoffset = image ? 0 : I(2);
                const GLint yoffset = image ? 0 : I(3);
                const GLsizei width = image ? I(3) : I(4);
                const GLsizei height = image ? I(4) : I(5);
                const GLint border = image ? I(5) : 0;
                const size_t dataSize = static_cast<size_t>(signedSize);
                if(CurrentContextIsES3()) {
                    // ETC2 is strictly backwards-compatible with ETC1.
                    PreservePendingGLErrors();
                    if(image) {
                        glCompressedTexImage2D(target, level,
                            kCompressedRgb8Etc2, width, height, border,
                            signedSize, data);
                    } else {
                        glCompressedTexSubImage2D(target, level, xoffset,
                            yoffset, width, height, kCompressedRgb8Etc2,
                            signedSize, data);
                    }
                    const GLenum error = glGetError();
                    if(error == GL_INVALID_ENUM) {
                        UploadEtc1Fallback(image, target, level, xoffset,
                            yoffset, width, height, border, dataSize, data);
                    } else if(error != GL_NO_ERROR) {
                        SetBridgeError(error);
                    }
                    return 0;
                }
                if(!ContextSupportsETC1()) {
                    UploadEtc1Fallback(image, target, level, xoffset, yoffset,
                        width, height, border, dataSize, data);
                    return 0;
                }
                PreservePendingGLErrors();
                if(image) {
                    glCompressedTexImage2D(target, level, format, width,
                        height, border, signedSize, data);
                } else {
                    glCompressedTexSubImage2D(target, level, xoffset, yoffset,
                        width, height, format, signedSize, data);
                }
                const GLenum error = glGetError();
                if(error == GL_INVALID_ENUM) {
                    UploadEtc1Fallback(image, target, level, xoffset, yoffset,
                        width, height, border, dataSize, data);
                } else if(error != GL_NO_ERROR) {
                    SetBridgeError(error);
                }
                return 0;
            }
            PalettedFormatInfo palettedInfo = {};
            if(!unpackBuffer && GetPalettedFormatInfo(format, palettedInfo)) {
                const GLenum target = U(0);
                const GLint level = I(1);
                const GLsizei width = image ? I(3) : I(4);
                const GLsizei height = image ? I(4) : I(5);
                const GLint border = image ? I(5) : 0;
                const size_t dataSize = static_cast<size_t>(signedSize);
                if(!image) {
                    if(!ContextSupportsPaletted()) {
                        SetBridgeError(GL_INVALID_OPERATION);
                        return 0;
                    }
                    PreservePendingGLErrors();
                    glCompressedTexSubImage2D(target, level, I(2), I(3),
                        width, height, format, signedSize, data);
                    const GLenum error = glGetError();
                    if(error == GL_INVALID_ENUM) {
                        SetBridgeError(GL_INVALID_OPERATION);
                    } else if(error != GL_NO_ERROR) {
                        SetBridgeError(error);
                    }
                    return 0;
                }
                if(!ContextSupportsPaletted()) {
                    UploadPalettedFallback(target, level, format, width,
                        height, border, palettedInfo, dataSize, data);
                    return 0;
                }
                PreservePendingGLErrors();
                glCompressedTexImage2D(target, level, format, width, height,
                    border, signedSize, data);
                const GLenum error = glGetError();
                if(error == GL_INVALID_ENUM) {
                    UploadPalettedFallback(target, level, format, width,
                        height, border, palettedInfo, dataSize, data);
                } else if(error != GL_NO_ERROR) {
                    SetBridgeError(error);
                }
                return 0;
            }
            if(image) {
                glCompressedTexImage2D(U(0), I(1), U(2), I(3), I(4), I(5),
                    signedSize, data);
            } else {
                glCompressedTexSubImage2D(U(0), I(1), I(2), I(3), I(4),
                    I(5), U(6), signedSize, data);
            }
            return 0;
        }
        case LC32OpenGLESOpBindAttribLocation:
        case LC32OpenGLESOpGetAttribLocation:
        case LC32OpenGLESOpGetUniformLocation: {
            const uint32_t count = opcode == LC32OpenGLESOpBindAttribLocation ? 3 : 2;
            if(!RequireSlots(call, count)) return 0;
            std::string name;
            uint32_t nameSlot = count - 1;
            if(!ReadGuestCString(U(nameSlot), name)) return 0;
            if(opcode == LC32OpenGLESOpBindAttribLocation) {
                glBindAttribLocation(U(0), U(1), name.c_str());
                return 0;
            }
            return opcode == LC32OpenGLESOpGetAttribLocation
                ? static_cast<uint32_t>(glGetAttribLocation(U(0), name.c_str()))
                : static_cast<uint32_t>(glGetUniformLocation(U(0), name.c_str()));
        }
        case LC32OpenGLESOpBufferData: {
            REQUIRE(4);
            const int32_t signedSize = I(1);
            if(signedSize < 0) {
                SetBridgeError(GL_INVALID_VALUE);
                return 0;
            }
            std::vector<uint8_t> bytes;
            const void *data = nullptr;
            if(U(2) && signedSize) {
                if(!ReadGuestBytes(U(2), signedSize, bytes)) return 0;
                data = bytes.data();
            }
            GLuint buffer = 0;
            if(!BoundBuffer(U(0), buffer)) {
                glBufferData(U(0), signedSize, data, U(3));
                return 0;
            }
            const uintptr_t sharegroupKey = CurrentGLSharegroupKey();
            uint32_t guestPointer = 0;
            {
                std::lock_guard<std::mutex> lock(mappedBufferMutex);
                auto mapped = FindMappedBufferLocked(sharegroupKey, U(0),
                    buffer);
                glBufferData(U(0), signedSize, data, U(3));
                if(mapped != mappedBuffers.end()) {
                    GLint stillMapped = GL_TRUE;
                    glGetBufferParameteriv(U(0), GL_BUFFER_MAPPED_OES,
                        &stillMapped);
                    if(stillMapped == GL_FALSE)
                        guestPointer = RetireMappedBufferLocked(
                            sharegroupKey, buffer);
                }
            }
            ReleaseGuestMappingPointer(guestPointer);
            return 0;
        }
        case LC32OpenGLESOpBufferSubData: {
            REQUIRE(4);
            const int32_t signedOffset = I(1);
            const int32_t signedSize = I(2);
            if(signedOffset < 0 || signedSize < 0) {
                SetBridgeError(GL_INVALID_VALUE);
                return 0;
            }
            std::vector<uint8_t> bytes;
            if(!ReadGuestBytes(U(3), signedSize, bytes)) return 0;
            std::lock_guard<std::mutex> lock(mappedBufferMutex);
            LC32_GL_TIME_NATIVE(glBufferSubData(U(0), signedOffset, signedSize,
                signedSize ? bytes.data() : nullptr));
            return 0;
        }
        case LC32OpenGLESOpGetBufferParameteriv:
        case LC32OpenGLESOpGetRenderbufferParameteriv: {
            REQUIRE(3);
            GLint value = 0;
            if(opcode == LC32OpenGLESOpGetBufferParameteriv)
                glGetBufferParameteriv(U(0), U(1), &value);
            else if(CurrentContextIsES1())
                glGetRenderbufferParameterivOES(U(0), U(1), &value);
            else
                glGetRenderbufferParameteriv(U(0), U(1), &value);
            WriteGuestArray(U(2), &value, 1);
            return 0;
        }
        case LC32OpenGLESOpGetBufferPointervOES: {
            REQUIRE(3);
            uint32_t guestPointer = 0;
            GLuint buffer = 0;
            if(U(1) == GL_BUFFER_MAP_POINTER_OES &&
               BoundBuffer(U(0), buffer)) {
                const uintptr_t sharegroupKey = CurrentGLSharegroupKey();
                std::lock_guard<std::mutex> lock(mappedBufferMutex);
                auto mapped = FindMappedBufferLocked(
                    sharegroupKey, U(0), buffer);
                if(mapped != mappedBuffers.end())
                    guestPointer = mapped->guestPointer;
            } else {
                GLvoid *ignored = nullptr;
                glGetBufferPointervOES(U(0), U(1), &ignored);
            }
            WriteGuestArray(U(2), &guestPointer, 1);
            return 0;
        }
        case LC32OpenGLESOpGetFramebufferAttachmentParameteriv: {
            REQUIRE(4);
            GLint value = 0;
            PreservePendingGLErrors();
            if(CurrentContextIsES1()) {
                glGetFramebufferAttachmentParameterivOES(
                    U(0), U(1), U(2), &value);
            } else {
                glGetFramebufferAttachmentParameteriv(
                    U(0), U(1), U(2), &value);
            }
            const GLenum queryErr = glGetError();
            if((queryErr != GL_NO_ERROR ||
                (U(2) == GL_FRAMEBUFFER_ATTACHMENT_OBJECT_TYPE &&
                 value == GL_NONE)) &&
               QueryMirroredFboAttachmentParam(U(0), U(1), U(2), value)) {
                WriteGuestArray(U(3), &value, 1);
                return 0;
            }
            if(queryErr != GL_NO_ERROR) SetBridgeError(queryErr);
            WriteGuestArray(U(3), &value, 1);
            return 0;
        }
        case LC32OpenGLESOpGetInteger64vAPPLE: {
            REQUIRE(2);
            const GLenum pname = U(0);
            if(pname == GL_NUM_SHADER_BINARY_FORMATS
#ifdef GL_NUM_PROGRAM_BINARY_FORMATS
               || pname == GL_NUM_PROGRAM_BINARY_FORMATS
#else
               || pname == 0x87FEu
#endif
               ) {
                const GLint64 zero = 0;
                WriteGuestArray(U(1), &zero, 1);
                return 0;
            }
            if(pname == GL_SHADER_BINARY_FORMATS
#ifdef GL_PROGRAM_BINARY_FORMATS
               || pname == GL_PROGRAM_BINARY_FORMATS
#else
               || pname == 0x87FFu
#endif
               ) {
                return 0;
            }
            const size_t count = StateElementCount(pname);
            if(count == std::numeric_limits<size_t>::max()) {
                SetBridgeError(GL_INVALID_ENUM);
                return 0;
            }
            std::vector<GLint64> values(std::max<size_t>(count, 1));
            if(CurrentContextIsES3())
                glGetInteger64v(pname, values.data());
            else
                glGetInteger64vAPPLE(pname, values.data());
            WriteGuestArray(U(1), values.data(), count);
            return 0;
        }
        case LC32OpenGLESOpGetSyncivAPPLE: {
            REQUIRE(5);
            const int32_t signedSize = I(2);
            if(signedSize < 0 ||
               static_cast<size_t>(signedSize) >
                   kMaximumTransfer / sizeof(GLint) ||
               (signedSize && !U(4))) {
                SetBridgeError(GL_INVALID_VALUE);
                return 0;
            }
            GLsync sync = LookupSync(U(0));
            if(!sync) {
                SetBridgeError(GL_INVALID_VALUE);
                return 0;
            }
            std::vector<GLint> values(static_cast<size_t>(signedSize));
            GLsizei length = 0;
            glGetSyncivAPPLE(sync, U(1), signedSize, &length,
                signedSize ? values.data() : nullptr);
            if(U(3) && !WriteGuestArray(U(3), &length, 1)) return 0;
            if(length > 0 && length <= signedSize)
                WriteGuestArray(U(4), values.data(),
                    static_cast<size_t>(length));
            return 0;
        }
        case LC32OpenGLESOpGetProgramPipelineivEXT: {
            REQUIRE(3);
            GLint value = 0;
            glGetProgramPipelineivEXT(U(0), U(1), &value);
            WriteGuestArray(U(2), &value, 1);
            return 0;
        }
        case LC32OpenGLESOpGetQueryivEXT: {
            REQUIRE(3);
            GLint value = 0;
            glGetQueryivEXT(U(0), U(1), &value);
            WriteGuestArray(U(2), &value, 1);
            return 0;
        }
        case LC32OpenGLESOpGetQueryObjectuivEXT: {
            REQUIRE(3);
            GLuint value = 0;
            glGetQueryObjectuivEXT(U(0), U(1), &value);
            WriteGuestArray(U(2), &value, 1);
            return 0;
        }
        case LC32OpenGLESOpGetProgramiv:
        case LC32OpenGLESOpGetShaderiv: {
            REQUIRE(3);
            GLint value = 0;
            if(opcode == LC32OpenGLESOpGetProgramiv)
                glGetProgramiv(U(0), U(1), &value);
            else
                glGetShaderiv(U(0), U(1), &value);
            WriteGuestArray(U(2), &value, 1);
            return 0;
        }
        case LC32OpenGLESOpGetProgramInfoLog:
            return DispatchInfoLog(call, false);
        case LC32OpenGLESOpGetShaderInfoLog:
            return DispatchInfoLog(call, true);
        case LC32OpenGLESOpGetObjectLabelEXT: {
            REQUIRE(5);
            GLuint object = U(1);
            if(U(0) == GL_SYNC_OBJECT_APPLE &&
               !NativeSyncObjectName(U(1), object)) {
                SetBridgeError(GL_INVALID_OPERATION);
                return 0;
            }
            return DispatchOutputString(call, 2, 3, 4,
                [&](GLsizei size, GLsizei *length, GLchar *output) {
                    glGetObjectLabelEXT(U(0), object, size, length, output);
                });
        }
        case LC32OpenGLESOpGetProgramPipelineInfoLogEXT:
            REQUIRE(4);
            return DispatchOutputString(call, 1, 2, 3,
                [&](GLsizei size, GLsizei *length, GLchar *output) {
                    glGetProgramPipelineInfoLogEXT(U(0), size, length,
                        output);
                });
        case LC32OpenGLESOpGetActiveAttrib:
            return DispatchActiveInfo(call, false);
        case LC32OpenGLESOpGetActiveUniform:
            return DispatchActiveInfo(call, true);
        case LC32OpenGLESOpGetAttachedShaders: {
            REQUIRE(4);
            const int32_t signedMaximum = I(1);
            if(signedMaximum < 0 ||
               static_cast<size_t>(signedMaximum) >
                   kMaximumTransfer / sizeof(GLuint) ||
               (signedMaximum && !U(3))) {
                SetBridgeError(GL_INVALID_VALUE);
                return 0;
            }
            std::vector<GLuint> shaders(static_cast<size_t>(signedMaximum));
            GLsizei count = 0;
            glGetAttachedShaders(U(0), signedMaximum, &count,
                signedMaximum ? shaders.data() : nullptr);
            if(U(2) && !WriteGuestArray(U(2), &count, 1)) return 0;
            if(count > 0 && count <= signedMaximum)
                WriteGuestArray(U(3), shaders.data(), static_cast<size_t>(count));
            return 0;
        }
        case LC32OpenGLESOpGetShaderPrecisionFormat: {
            REQUIRE(4);
            GLint range[2] = {};
            GLint precision = 0;
            glGetShaderPrecisionFormat(U(0), U(1), range, &precision);
            if(!WriteGuestArray(U(2), range, 2)) return 0;
            WriteGuestArray(U(3), &precision, 1);
            return 0;
        }
        case LC32OpenGLESOpGetShaderSource: {
            REQUIRE(4);
            const int32_t signedSize = I(1);
            if(signedSize < 0 ||
               static_cast<size_t>(signedSize) > kMaximumString ||
               (signedSize && !U(3))) {
                SetBridgeError(GL_INVALID_VALUE);
                return 0;
            }
            std::vector<GLchar> source(static_cast<size_t>(signedSize), 0);
            GLsizei length = 0;
            glGetShaderSource(U(0), signedSize, &length,
                signedSize ? source.data() : nullptr);
            if(U(2) && !WriteGuestArray(U(2), &length, 1)) return 0;
            if(signedSize) {
                const size_t written = std::min(
                    static_cast<size_t>(signedSize),
                    length >= 0 ? static_cast<size_t>(length) + 1 : size_t{0});
                WriteGuestArray(U(3), source.data(), written);
            }
            return 0;
        }
        case LC32OpenGLESOpGetTexParameterfv:
        case LC32OpenGLESOpGetTexParameteriv: {
            REQUIRE(3);
            const GLenum target = U(0);
            const GLenum pname = U(1);
            const size_t count = TextureParameterElementCount(pname);
            if(!count) {
                SetBridgeError(GL_INVALID_ENUM);
                return 0;
            }
            GLint overrideValue = 0;
            bool haveOverride =
                MaybeQueryShadowCompareTexParameter(
                    target, pname, overrideValue);
            if(!haveOverride && pname == kGlGenerateMipmap &&
               !CurrentContextIsES1()) {
                overrideValue =
                    QueryGenerateMipmapFlag(target) ? GL_TRUE : GL_FALSE;
                haveOverride = true;
            }
            if(!haveOverride) {
                haveOverride =
                    QueryRecordedTex2DFilterOrWrap(
                        target, pname, overrideValue);
            }
            if(haveOverride) {
                if(opcode == LC32OpenGLESOpGetTexParameterfv) {
                    const GLfloat fv = static_cast<GLfloat>(overrideValue);
                    WriteGuestArray(U(2), &fv, 1);
                } else {
                    WriteGuestArray(U(2), &overrideValue, 1);
                }
                return 0;
            }
            if(opcode == LC32OpenGLESOpGetTexParameterfv) {
                std::vector<GLfloat> values(count);
                glGetTexParameterfv(target, pname, values.data());
                WriteGuestArray(U(2), values.data(), count);
            } else {
                std::vector<GLint> values(count);
                glGetTexParameteriv(target, pname, values.data());
                WriteGuestArray(U(2), values.data(), count);
            }
            return 0;
        }
        case LC32OpenGLESOpGetClipPlanef:
        case LC32OpenGLESOpGetClipPlanex: {
            REQUIRE(2);
            if(opcode == LC32OpenGLESOpGetClipPlanef) {
                GLfloat values[4] = {};
                glGetClipPlanef(U(0), values);
                WriteGuestArray(U(1), values, 4);
            } else {
                GLfixed values[4] = {};
                glGetClipPlanex(U(0), values);
                WriteGuestArray(U(1), values, 4);
            }
            return 0;
        }
        case LC32OpenGLESOpGetLightfv:
        case LC32OpenGLESOpGetLightxv: {
            REQUIRE(3);
            const size_t count = LightElementCount(U(1));
            if(!count) {
                SetBridgeError(GL_INVALID_ENUM);
                return 0;
            }
            if(opcode == LC32OpenGLESOpGetLightfv) {
                std::vector<GLfloat> values(count);
                glGetLightfv(U(0), U(1), values.data());
                WriteGuestArray(U(2), values.data(), count);
            } else {
                std::vector<GLfixed> values(count);
                glGetLightxv(U(0), U(1), values.data());
                WriteGuestArray(U(2), values.data(), count);
            }
            return 0;
        }
        case LC32OpenGLESOpGetMaterialfv:
        case LC32OpenGLESOpGetMaterialxv: {
            REQUIRE(3);
            const size_t count = MaterialElementCount(U(1));
            if(!count) {
                SetBridgeError(GL_INVALID_ENUM);
                return 0;
            }
            if(opcode == LC32OpenGLESOpGetMaterialfv) {
                std::vector<GLfloat> values(count);
                glGetMaterialfv(U(0), U(1), values.data());
                WriteGuestArray(U(2), values.data(), count);
            } else {
                std::vector<GLfixed> values(count);
                glGetMaterialxv(U(0), U(1), values.data());
                WriteGuestArray(U(2), values.data(), count);
            }
            return 0;
        }
        case LC32OpenGLESOpGetTexEnvfv:
        case LC32OpenGLESOpGetTexEnviv:
        case LC32OpenGLESOpGetTexEnvxv: {
            REQUIRE(3);
            const size_t count = TextureEnvironmentElementCount(U(1));
            if(!count) {
                SetBridgeError(GL_INVALID_ENUM);
                return 0;
            }
            if(opcode == LC32OpenGLESOpGetTexEnvfv) {
                std::vector<GLfloat> values(count);
                glGetTexEnvfv(U(0), U(1), values.data());
                WriteGuestArray(U(2), values.data(), count);
            } else if(opcode == LC32OpenGLESOpGetTexEnviv) {
                std::vector<GLint> values(count);
                glGetTexEnviv(U(0), U(1), values.data());
                WriteGuestArray(U(2), values.data(), count);
            } else {
                std::vector<GLfixed> values(count);
                glGetTexEnvxv(U(0), U(1), values.data());
                WriteGuestArray(U(2), values.data(), count);
            }
            return 0;
        }
        case LC32OpenGLESOpGetTexParameterxv: {
            REQUIRE(3);
            const GLenum target = U(0);
            const GLenum pname = U(1);
            const size_t count = TextureParameterElementCount(pname);
            if(!count) {
                SetBridgeError(GL_INVALID_ENUM);
                return 0;
            }
            GLint overrideValue = 0;
            bool haveOverride = false;
            if(pname == kGlGenerateMipmap && !CurrentContextIsES1()) {
                overrideValue =
                    QueryGenerateMipmapFlag(target) ? GL_TRUE : GL_FALSE;
                haveOverride = true;
            } else {
                haveOverride = QueryRecordedTex2DFilterOrWrap(
                    target, pname, overrideValue);
            }
            if(haveOverride) {
                const GLfixed xv = static_cast<GLfixed>(overrideValue);
                WriteGuestArray(U(2), &xv, 1);
                return 0;
            }
            std::vector<GLfixed> values(count);
            glGetTexParameterxv(target, pname, values.data());
            WriteGuestArray(U(2), values.data(), count);
            return 0;
        }
        case LC32OpenGLESOpGetPointerv: {
            REQUIRE(2);
            const GLenum bindingPname = ClientPointerBufferBinding(U(0));
            if(!bindingPname) {
                SetBridgeError(GL_INVALID_ENUM);
                return 0;
            }
            uint32_t guestPointer = 0;
            if(GuestClientPointer(U(0), guestPointer)) {
                WriteGuestArray(U(1), &guestPointer, 1);
                return 0;
            }
            GLvoid *nativePointer = nullptr;
            glGetPointerv(U(0), &nativePointer);
            GLint binding = 0;
            glGetIntegerv(bindingPname, &binding);
            const uintptr_t value = reinterpret_cast<uintptr_t>(nativePointer);
            if((!binding && value) || value > UINT32_MAX) {
                SetBridgeError(GL_INVALID_OPERATION);
                return 0;
            }
            guestPointer = static_cast<uint32_t>(value);
            WriteGuestArray(U(1), &guestPointer, 1);
            return 0;
        }
        case LC32OpenGLESOpGetUniformfv:
        case LC32OpenGLESOpGetUniformiv: {
            REQUIRE(3);
            const size_t count = UniformElementCount(U(0), I(1));
            if(!count) {
                SetBridgeError(GL_INVALID_OPERATION);
                return 0;
            }
            if(opcode == LC32OpenGLESOpGetUniformfv) {
                std::vector<GLfloat> values(count);
                glGetUniformfv(U(0), I(1), values.data());
                WriteGuestArray(U(2), values.data(), count);
            } else {
                std::vector<GLint> values(count);
                glGetUniformiv(U(0), I(1), values.data());
                WriteGuestArray(U(2), values.data(), count);
            }
            return 0;
        }
        case LC32OpenGLESOpGetVertexAttribfv:
        case LC32OpenGLESOpGetVertexAttribiv: {
            REQUIRE(3);
            const size_t count = VertexAttribElementCount(U(1));
            if(!count) {
                SetBridgeError(GL_INVALID_ENUM);
                return 0;
            }
            if(opcode == LC32OpenGLESOpGetVertexAttribfv) {
                std::vector<GLfloat> values(count);
                glGetVertexAttribfv(U(0), U(1), values.data());
                WriteGuestArray(U(2), values.data(), count);
            } else {
                std::vector<GLint> values(count);
                glGetVertexAttribiv(U(0), U(1), values.data());
                WriteGuestArray(U(2), values.data(), count);
            }
            return 0;
        }
        case LC32OpenGLESOpGetVertexAttribPointerv: {
            REQUIRE(3);
            if(U(1) == GL_VERTEX_ATTRIB_ARRAY_POINTER) {
                uint32_t guestPointer;
                if(GuestVertexAttribPointer(U(0), guestPointer)) {
                    WriteGuestArray(U(2), &guestPointer, 1);
                    return 0;
                }
            }
            GLvoid *pointer = nullptr;
            glGetVertexAttribPointerv(U(0), U(1), &pointer);
            GLint binding = 0;
            glGetVertexAttribiv(U(0), GL_VERTEX_ATTRIB_ARRAY_BUFFER_BINDING,
                &binding);
            const uintptr_t value = reinterpret_cast<uintptr_t>(pointer);
            if((!binding && value) || value > UINT32_MAX) {
                SetBridgeError(GL_INVALID_OPERATION);
                return 0;
            }
            const uint32_t guestPointer = static_cast<uint32_t>(value);
            WriteGuestArray(U(2), &guestPointer, 1);
            return 0;
        }
        case LC32OpenGLESOpShaderSource: {
            REQUIRE(4);
            const int32_t signedCount = I(1);
            size_t count;
            if(!ReadCount(signedCount, 1, count)) return 0;
            std::vector<uint32_t> guestStrings;
            if(!ReadGuestArray(U(2), count, guestStrings)) return 0;
            std::vector<GLint> lengths;
            if(U(3) && !ReadGuestArray(U(3), count, lengths)) return 0;
            std::vector<std::string> storage(count);
            std::vector<const GLchar *> strings(count);
            size_t total = 0;
            for(size_t i = 0; i < count; ++i) {
                if(U(3) && lengths[i] >= 0) {
                    size_t length = static_cast<size_t>(lengths[i]);
                    if(length > kMaximumString || total > kMaximumString - length) {
                        SetBridgeError(GL_INVALID_VALUE);
                        return 0;
                    }
                    std::vector<char> bytes;
                    if(!ReadGuestArray(guestStrings[i], length, bytes)) return 0;
                    storage[i].assign(bytes.begin(), bytes.end());
                } else if(!ReadGuestCString(guestStrings[i], storage[i])) {
                    return 0;
                }
                total += storage[i].size();
                if(total > kMaximumString) { SetBridgeError(GL_INVALID_VALUE); return 0; }
                strings[i] = storage[i].c_str();
            }
            const GLuint shader = U(0);
            if(!CurrentContextIsES1() && glIsShader(shader)) {
                GLint shaderType = 0;
                glGetShaderiv(shader, GL_SHADER_TYPE, &shaderType);
                if(shaderType == GL_VERTEX_SHADER ||
                   shaderType == GL_FRAGMENT_SHADER) {
                    const bool isFragment = (shaderType == GL_FRAGMENT_SHADER);
                    std::string combined;
                    combined.reserve(total);
                    for(const std::string &part : storage) {
                        combined.append(part);
                    }
                    const bool modified =
                        PatchGlslShaderSource(combined, isFragment);
                    RecordTrackedShaderSource(shader,
                        static_cast<GLenum>(shaderType), combined);
                    if(modified) {
                        const GLchar *patchedPtr = combined.c_str();
                        const GLint patchedLen =
                            static_cast<GLint>(combined.size());
                        glShaderSource(shader, 1, &patchedPtr, &patchedLen);
                        return 0;
                    }
                }
            }
            glShaderSource(shader, signedCount, strings.data(),
                U(3) ? lengths.data() : nullptr);
            return 0;
        }
        case LC32OpenGLESOpCreateShaderProgramvEXT: {
            REQUIRE(3);
            size_t count;
            if(!ReadCount(I(1), 1, count)) return 0;
            std::vector<uint32_t> guestStrings;
            if(!ReadGuestArray(U(2), count, guestStrings)) return 0;
            std::vector<std::string> storage(count);
            std::vector<const GLchar *> strings(count);
            size_t total = 0;
            for(size_t i = 0; i < count; ++i) {
                if(!ReadGuestCString(guestStrings[i], storage[i])) return 0;
                if(storage[i].size() > kMaximumString - total) {
                    SetBridgeError(GL_INVALID_VALUE);
                    return 0;
                }
                total += storage[i].size();
                strings[i] = storage[i].c_str();
            }
            const GLenum shaderType = U(0);
            if(!CurrentContextIsES1() &&
               (shaderType == GL_VERTEX_SHADER ||
                shaderType == GL_FRAGMENT_SHADER)) {
                const bool isFragment = (shaderType == GL_FRAGMENT_SHADER);
                std::string combined;
                combined.reserve(total);
                for(const std::string &part : storage) {
                    combined.append(part);
                }
                if(PatchGlslShaderSource(combined, isFragment)) {
                    const GLchar *patchedPtr = combined.c_str();
                    return glCreateShaderProgramvEXT(shaderType, 1,
                        &patchedPtr);
                }
            }
            return glCreateShaderProgramvEXT(shaderType, I(1), strings.data());
        }
        case LC32OpenGLESOpLabelObjectEXT: {
            REQUIRE(4);
            GLuint object = U(1);
            if(U(0) == GL_SYNC_OBJECT_APPLE &&
               !NativeSyncObjectName(U(1), object)) {
                SetBridgeError(GL_INVALID_OPERATION);
                return 0;
            }
            std::vector<GLchar> storage;
            const GLchar *label = nullptr;
            if(!ReadGuestGLString(I(2), U(3), storage, label)) return 0;
            glLabelObjectEXT(U(0), object, I(2), label);
            return 0;
        }
        case LC32OpenGLESOpInsertEventMarkerEXT:
        case LC32OpenGLESOpPushGroupMarkerEXT: {
            REQUIRE(2);
            std::vector<GLchar> storage;
            const GLchar *marker = nullptr;
            if(!ReadGuestGLString(I(0), U(1), storage, marker)) return 0;
            if(opcode == LC32OpenGLESOpInsertEventMarkerEXT)
                glInsertEventMarkerEXT(I(0), marker);
            else
                glPushGroupMarkerEXT(I(0), marker);
            return 0;
        }
        case LC32OpenGLESOpReadPixels: {
            REQUIRE(7);
            GLint packBuffer = 0;
            if(CurrentContextIsES3())
                glGetIntegerv(GL_PIXEL_PACK_BUFFER_BINDING, &packBuffer);
            if(packBuffer) {
                std::lock_guard<std::mutex> lock(mappedBufferMutex);
                LC32_GL_TIME_NATIVE(glReadPixels(I(0), I(1), I(2), I(3), U(4), U(5),
                    reinterpret_cast<void *>(
                        static_cast<uintptr_t>(U(6)))));
                return 0;
            }
            GLint alignment = 4;
            glGetIntegerv(GL_PACK_ALIGNMENT, &alignment);
            GLint rowLength = 0, skipPixels = 0, skipRows = 0;
            if(CurrentContextIsES3()) {
                glGetIntegerv(GL_PACK_ROW_LENGTH, &rowLength);
                glGetIntegerv(GL_PACK_SKIP_PIXELS, &skipPixels);
                glGetIntegerv(GL_PACK_SKIP_ROWS, &skipRows);
            }
            size_t byteCount;
            size_t rowBytes;
            size_t rowStride;
            size_t dataOffset;
            GLenum sizeError;
            if(!PixelVolumeSize(I(2), I(3), 1, U(4), U(5), alignment,
                    rowLength, 0, skipPixels, skipRows, 0, byteCount,
                    sizeError, &rowBytes, &rowStride, &dataOffset)) {
                SetBridgeError(sizeError);
                return 0;
            }
            std::vector<uint8_t> pixels(byteCount);
            const GLenum readFormat = U(4);
            const GLenum readType = U(5);
            const bool isImgFallbackFormat =
                (readFormat == kGlBgraExtValue ||
                 readType == kUnsignedShort4444RevImg);
            if(isImgFallbackFormat && I(2) > 0 && I(3) > 0) {
                PreservePendingGLErrors();
                glReadPixels(I(0), I(1), I(2), I(3), readFormat, readType,
                    byteCount ? pixels.data() : nullptr);
                const GLenum readErr = glGetError();
                if(readErr == GL_INVALID_ENUM ||
                   readErr == GL_INVALID_OPERATION) {
                    const size_t w = static_cast<size_t>(I(2));
                    const size_t h = static_cast<size_t>(I(3));
                    std::vector<uint8_t> rgba(w * h * 4u);
                    GLint prevPackAlign = 4;
                    glGetIntegerv(GL_PACK_ALIGNMENT, &prevPackAlign);
                    if(prevPackAlign != 1) glPixelStorei(GL_PACK_ALIGNMENT, 1);
                    glReadPixels(I(0), I(1), I(2), I(3), GL_RGBA,
                        GL_UNSIGNED_BYTE, rgba.data());
                    if(prevPackAlign != 1)
                        glPixelStorei(GL_PACK_ALIGNMENT, prevPackAlign);
                    for(size_t row = 0; row < h; ++row) {
                        uint8_t *dstRow = pixels.data() + dataOffset +
                                          row * rowStride;
                        const uint8_t *srcRow = rgba.data() + row * w * 4u;
                        for(size_t col = 0; col < w; ++col) {
                            const uint8_t r = srcRow[col * 4u + 0u];
                            const uint8_t g = srcRow[col * 4u + 1u];
                            const uint8_t b = srcRow[col * 4u + 2u];
                            const uint8_t a = srcRow[col * 4u + 3u];
                            if(readType == kUnsignedShort4444RevImg) {
                                // GL_IMG_read_format: 4_4_4_4_REV places A in
                                // [15:12] and reverses RGB order for BGRA vs RGBA.
                                const uint16_t packed =
                                    (readFormat == kGlBgraExtValue)
                                    ? static_cast<uint16_t>(
                                          ((a >> 4) << 12) | ((r >> 4) << 8) |
                                          ((g >> 4) << 4) | (b >> 4))
                                    : static_cast<uint16_t>(
                                          ((a >> 4) << 12) | ((b >> 4) << 8) |
                                          ((g >> 4) << 4) | (r >> 4));
                                dstRow[col * 2u + 0u] =
                                    static_cast<uint8_t>(packed & 0xFFu);
                                dstRow[col * 2u + 1u] =
                                    static_cast<uint8_t>(packed >> 8);
                            } else if(readType == GL_UNSIGNED_BYTE &&
                                      readFormat == kGlBgraExtValue) {
                                dstRow[col * 4u + 0u] = b;
                                dstRow[col * 4u + 1u] = g;
                                dstRow[col * 4u + 2u] = r;
                                dstRow[col * 4u + 3u] = a;
                            }
                        }
                    }
                } else if(readErr != GL_NO_ERROR) {
                    SetBridgeError(readErr);
                }
            } else {
                glReadPixels(I(0), I(1), I(2), I(3), readFormat, readType,
                    byteCount ? pixels.data() : nullptr);
            }
            if(rowBytes) {
                for(GLsizei row = 0; row < I(3); ++row) {
                    const size_t rowOffset = dataOffset +
                        static_cast<size_t>(row) * rowStride;
                    const uint64_t guestRow =
                        static_cast<uint64_t>(U(6)) + rowOffset;
                    if(guestRow > UINT32_MAX ||
                       !WriteGuestBytes(static_cast<uint32_t>(guestRow),
                           pixels.data() + rowOffset,
                           rowBytes)) return 0;
                }
            }
            return 0;
        }
        case LC32OpenGLESOpTexImage2D:
        case LC32OpenGLESOpTexSubImage2D: {
            const bool image = opcode == LC32OpenGLESOpTexImage2D;
            if(!RequireSlots(call, image ? 9 : 9)) return 0;
            const size_t widthSlot = image ? 3 : 4;
            const size_t heightSlot = image ? 4 : 5;
            const size_t formatSlot = image ? 6 : 6;
            const size_t typeSlot = image ? 7 : 7;
            const size_t pointerSlot = 8;
            GLint unpackBuffer = 0;
            if(CurrentContextIsES3())
                glGetIntegerv(GL_PIXEL_UNPACK_BUFFER_BINDING, &unpackBuffer);
            std::vector<uint8_t> pixels;
            const void *data = nullptr;
            if(unpackBuffer) {
                data = reinterpret_cast<const void *>(
                    static_cast<uintptr_t>(U(pointerSlot)));
            } else if(U(pointerSlot)) {
                GLint alignment = 4, rowLength = 0;
                GLint skipPixels = 0, skipRows = 0;
                glGetIntegerv(GL_UNPACK_ALIGNMENT, &alignment);
                if(CurrentContextIsES3()) {
                    glGetIntegerv(GL_UNPACK_ROW_LENGTH, &rowLength);
                    glGetIntegerv(GL_UNPACK_SKIP_PIXELS, &skipPixels);
                    glGetIntegerv(GL_UNPACK_SKIP_ROWS, &skipRows);
                }
                size_t byteCount = 0;
                GLenum sizeError = GL_NO_ERROR;
                if(!PixelVolumeSize(I(widthSlot), I(heightSlot), 1,
                        U(formatSlot), U(typeSlot), alignment, rowLength, 0,
                        skipPixels, skipRows, 0, byteCount, sizeError)) {
                    SetBridgeError(sizeError);
                    return 0;
                }
                if(byteCount) {
                    if(!ReadGuestBytes(U(pointerSlot), byteCount, pixels))
                        return 0;
                    data = pixels.data();
                }
            } else if(!image) {
                return 0;
            }
            if(image) {
                const GLenum target = U(0);
                const GLint level = I(1);
                GLint internalformat = I(2);
                GLenum format = U(6);
                const GLenum type =
                    TranslateHalfFloatTypeForCurrentContext(U(7));
                if(static_cast<GLenum>(internalformat) == 0x80E1u &&
                   format == 0x80E1u) {
                    internalformat = GL_RGBA;
                }
                NormalizeTexImageInternalFormatForES3(
                    internalformat, format, type);
                ClearPvrtcTexStorageForBoundTexture(target);
                glTexImage2D(target, level, internalformat, I(3), I(4), I(5),
                    format, type, data);
                RecordTex2DUploadState(target, level, I(3), I(4));
                MaybeAutoGenerateMipmapAfterUpload(target, level);
                if(FixTextureMinFilterEnabled() && target == GL_TEXTURE_2D) {
                    ApplyNpotTextureClampIfNeeded(GL_TEXTURE_2D);
                }
            } else {
                const GLenum target = U(0);
                const GLint level = I(1);
                const GLenum type =
                    TranslateHalfFloatTypeForCurrentContext(U(7));
                glTexSubImage2D(target, level, I(2), I(3), I(4), I(5),
                    U(6), type, data);
                MaybeAutoGenerateMipmapAfterUpload(target, level);
            }
            return 0;
        }
        case LC32OpenGLESOpTexParameterfv:
        case LC32OpenGLESOpTexParameteriv: {
            REQUIRE(3);
            const GLenum target = U(0);
            const GLenum pname = U(1);
            size_t count = TextureParameterElementCount(pname);
            if(!count) {
                SetBridgeError(GL_INVALID_ENUM);
                return 0;
            }
            if(opcode == LC32OpenGLESOpTexParameterfv) {
                std::vector<GLfloat> values;
                if(!ReadGuestArray(U(2), count, values)) return 0;
                if(!values.empty() &&
                   MaybeInterceptShadowCompareTexParameter(
                       target, pname, static_cast<GLint>(values[0]))) {
                    return 0;
                }
                if(!values.empty() && pname == kGlGenerateMipmap &&
                   !CurrentContextIsES1()) {
                    RecordGenerateMipmapFlag(target, values[0] != 0.0f);
                    return 0;
                }
                if(!values.empty() && target == GL_TEXTURE_2D &&
                   (pname == GL_TEXTURE_MIN_FILTER ||
                    pname == GL_TEXTURE_WRAP_S ||
                    pname == GL_TEXTURE_WRAP_T)) {
                    RecordTex2DFilterOrWrap(
                        target, pname, static_cast<GLenum>(values[0]));
                    if(FixTextureMinFilterEnabled()) {
                        glTexParameterfv(target, pname, values.data());
                        ApplyNpotTextureClampIfNeeded(target);
                        return 0;
                    }
                }
                glTexParameterfv(target, pname, values.data());
            } else {
                std::vector<GLint> values;
                if(!ReadGuestArray(U(2), count, values)) return 0;
                if(!values.empty() &&
                   MaybeInterceptShadowCompareTexParameter(
                       target, pname, values[0])) {
                    return 0;
                }
                if(!values.empty() && pname == kGlGenerateMipmap &&
                   !CurrentContextIsES1()) {
                    RecordGenerateMipmapFlag(target, values[0] != 0);
                    return 0;
                }
                if(!values.empty() && target == GL_TEXTURE_2D &&
                   (pname == GL_TEXTURE_MIN_FILTER ||
                    pname == GL_TEXTURE_WRAP_S ||
                    pname == GL_TEXTURE_WRAP_T)) {
                    RecordTex2DFilterOrWrap(
                        target, pname, static_cast<GLenum>(values[0]));
                    if(FixTextureMinFilterEnabled()) {
                        glTexParameteriv(target, pname, values.data());
                        ApplyNpotTextureClampIfNeeded(target);
                        return 0;
                    }
                }
                glTexParameteriv(target, pname, values.data());
            }
            return 0;
        }
        case LC32OpenGLESOpShaderBinary: {
            REQUIRE(5);
            const int32_t signedCount = I(0);
            const int32_t signedLength = I(4);
            size_t shaderCount;
            if(!ReadCount(signedCount, 1, shaderCount) || signedLength < 0) {
                SetBridgeError(GL_INVALID_VALUE);
                return 0;
            }
            std::vector<GLuint> shaders;
            std::vector<uint8_t> binary;
            if(!ReadGuestArray(U(1), shaderCount, shaders) ||
               !ReadGuestBytes(U(3), static_cast<size_t>(signedLength), binary))
                return 0;
            glShaderBinary(signedCount, shaders.data(), U(2),
                signedLength ? binary.data() : nullptr, signedLength);
            return 0;
        }
        case LC32OpenGLESOpMapBufferOES:
            return DispatchMapBuffer(call, false);
        case LC32OpenGLESOpMapBufferRangeEXT:
            return DispatchMapBuffer(call, true);
        case LC32OpenGLESOpFlushMappedBufferRangeEXT: {
            REQUIRE(3);
            const int32_t signedOffset = I(1);
            const int32_t signedLength = I(2);
            if(signedOffset < 0 || signedLength < 0) {
                SetBridgeError(GL_INVALID_VALUE);
                return 0;
            }
            GLuint buffer = 0;
            if(!BoundBuffer(U(0), buffer)) {
                SetBridgeError(BufferBindingPname(U(0))
                    ? GL_INVALID_OPERATION : GL_INVALID_ENUM);
                return 0;
            }
            const uintptr_t sharegroupKey = CurrentGLSharegroupKey();
            std::lock_guard<std::mutex> lock(mappedBufferMutex);
            auto mapped = FindMappedBufferLocked(sharegroupKey,
                U(0), buffer);
            if(mapped == mappedBuffers.end()) {
                glFlushMappedBufferRangeEXT(U(0), signedOffset,
                    signedLength);
                return 0;
            }
            const size_t offset = static_cast<size_t>(signedOffset);
            const size_t length = static_cast<size_t>(signedLength);
            if(offset > mapped->length || length > mapped->length - offset) {
                SetBridgeError(GL_INVALID_VALUE);
                return 0;
            }
            if(mapped->writable && mapped->flushExplicit && length) {
                std::vector<uint8_t> bytes;
                if(!ReadGuestBytes(mapped->guestPointer +
                        static_cast<uint32_t>(offset), length, bytes)) return 0;
                memcpy(static_cast<uint8_t *>(mapped->nativePointer) + offset,
                    bytes.data(), length);
            }
            glFlushMappedBufferRangeEXT(U(0), signedOffset, signedLength);
            return 0;
        }
        case LC32OpenGLESOpUnmapBufferOES: {
            REQUIRE(2);
            uint32_t guestPointer = 0;
            GLuint buffer = 0;
            if(!BoundBuffer(U(0), buffer)) {
                SetBridgeError(BufferBindingPname(U(0))
                    ? GL_INVALID_OPERATION : GL_INVALID_ENUM);
                WriteGuestArray(U(1), &guestPointer, 1);
                return GL_FALSE;
            }
            bool copySucceeded = true;
            GLboolean result = GL_FALSE;
            const uintptr_t sharegroupKey = CurrentGLSharegroupKey();
            {
                std::lock_guard<std::mutex> lock(mappedBufferMutex);
                auto mapped = FindMappedBufferLocked(sharegroupKey, U(0),
                    buffer);
                if(mapped != mappedBuffers.end()) {
                    guestPointer = mapped->guestPointer;
                    const bool uploadWithSubData = mapped->uploadWithSubDataOnUnmap;
                    const bool writable = mapped->writable;
                    const bool flushExplicit = mapped->flushExplicit;
                    const size_t length = mapped->length;
                    GLvoid *nativePointer = mapped->nativePointer;
                    mappedBuffers.erase(mapped);
                    if(uploadWithSubData) {
                        if(writable && length) {
                            std::vector<uint8_t> bytes;
                            copySucceeded = ReadGuestBytes(guestPointer,
                                length, bytes);
                            if(copySucceeded) {
                                glBufferSubData(U(0), 0,
                                    static_cast<GLsizeiptr>(length),
                                    bytes.data());
                                result = GL_TRUE;
                            }
                        } else {
                            result = GL_TRUE;
                        }
                    } else {
                        if(writable && !flushExplicit && length) {
                            std::vector<uint8_t> bytes;
                            copySucceeded = ReadGuestBytes(guestPointer,
                                length, bytes);
                            if(copySucceeded && nativePointer)
                                memcpy(nativePointer, bytes.data(), length);
                        }
                        result = glUnmapBufferOES(U(0));
                    }
                } else {
                    result = glUnmapBufferOES(U(0));
                }
            }
            WriteGuestArray(U(1), &guestPointer, 1);
            return copySucceeded ? result : GL_FALSE;
        }
        case LC32OpenGLESOpSamplerParameterfv:
        case LC32OpenGLESOpSamplerParameteriv: {
            REQUIRE(3);
            const size_t count = SamplerParameterElementCount(U(1));
            if(!count) {
                SetBridgeError(GL_INVALID_ENUM);
                return 0;
            }
            if(opcode == LC32OpenGLESOpSamplerParameterfv) {
                std::vector<GLfloat> values;
                if(!ReadGuestArray(U(2), count, values)) return 0;
                glSamplerParameterfv(U(0), U(1), values.data());
            } else {
                std::vector<GLint> values;
                if(!ReadGuestArray(U(2), count, values)) return 0;
                glSamplerParameteriv(U(0), U(1), values.data());
            }
            return 0;
        }
        case LC32OpenGLESOpTexImage3D:
        case LC32OpenGLESOpTexSubImage3D: {
            const bool image = opcode == LC32OpenGLESOpTexImage3D;
            if(!RequireSlots(call, image ? 10 : 11)) return 0;
            const size_t widthSlot = image ? 3 : 5;
            const size_t heightSlot = image ? 4 : 6;
            const size_t depthSlot = image ? 5 : 7;
            const size_t formatSlot = image ? 7 : 8;
            const size_t typeSlot = image ? 8 : 9;
            const size_t pointerSlot = image ? 9 : 10;
            GLint unpackBuffer = 0;
            glGetIntegerv(GL_PIXEL_UNPACK_BUFFER_BINDING, &unpackBuffer);
            std::vector<uint8_t> pixels;
            const void *data = nullptr;
            if(unpackBuffer) {
                data = reinterpret_cast<const void *>(
                    static_cast<uintptr_t>(U(pointerSlot)));
            } else if(U(pointerSlot)) {
                GLint alignment = 4, rowLength = 0, imageHeight = 0;
                GLint skipPixels = 0, skipRows = 0, skipImages = 0;
                glGetIntegerv(GL_UNPACK_ALIGNMENT, &alignment);
                glGetIntegerv(GL_UNPACK_ROW_LENGTH, &rowLength);
                glGetIntegerv(GL_UNPACK_IMAGE_HEIGHT, &imageHeight);
                glGetIntegerv(GL_UNPACK_SKIP_PIXELS, &skipPixels);
                glGetIntegerv(GL_UNPACK_SKIP_ROWS, &skipRows);
                glGetIntegerv(GL_UNPACK_SKIP_IMAGES, &skipImages);
                size_t byteCount = 0;
                GLenum sizeError = GL_NO_ERROR;
                if(!PixelVolumeSize(I(widthSlot), I(heightSlot), I(depthSlot),
                        U(formatSlot), U(typeSlot), alignment, rowLength,
                        imageHeight, skipPixels, skipRows, skipImages,
                        byteCount, sizeError)) {
                    SetBridgeError(sizeError);
                    return 0;
                }
                if(!ReadGuestBytes(U(pointerSlot), byteCount, pixels)) return 0;
                data = pixels.data();
            } else if(!image && I(widthSlot) > 0 && I(heightSlot) > 0 &&
                      I(depthSlot) > 0) {
                SetBridgeError(GL_INVALID_VALUE);
                return 0;
            }
            if(image) {
                GLint internalformat = I(2);
                GLenum format = U(7);
                const GLenum type =
                    TranslateHalfFloatTypeForCurrentContext(U(8));
                if(static_cast<GLenum>(internalformat) == kGlBgraExt &&
                   format == kGlBgraExt) {
                    internalformat = GL_RGBA;
                }
                NormalizeTexImageInternalFormatForES3(
                    internalformat, format, type);
                glTexImage3D(U(0), I(1), internalformat, I(3), I(4), I(5), I(6),
                    format, type, data);
            } else {
                const GLenum type =
                    TranslateHalfFloatTypeForCurrentContext(U(9));
                glTexSubImage3D(U(0), I(1), I(2), I(3), I(4), I(5), I(6),
                    I(7), U(8), type, data);
            }
            return 0;
        }
        case LC32OpenGLESOpTransformFeedbackVaryings: {
            REQUIRE(4);
            size_t count;
            if(!ReadCount(I(1), 1, count)) return 0;
            std::vector<uint32_t> guestNames;
            if(!ReadGuestArray(U(2), count, guestNames)) return 0;
            std::vector<std::string> storage(count);
            std::vector<const GLchar *> names(count);
            size_t total = 0;
            for(size_t i = 0; i < count; ++i) {
                if(!ReadGuestCString(guestNames[i], storage[i])) return 0;
                if(storage[i].size() > kMaximumString - total) {
                    SetBridgeError(GL_INVALID_VALUE);
                    return 0;
                }
                total += storage[i].size();
                names[i] = storage[i].c_str();
            }
            glTransformFeedbackVaryings(U(0), I(1), names.data(), U(3));
            return 0;
        }
        case LC32OpenGLESOpVertexAttribI4iv:
        case LC32OpenGLESOpVertexAttribI4uiv: {
            REQUIRE(2);
            if(opcode == LC32OpenGLESOpVertexAttribI4iv) {
                std::vector<GLint> values;
                if(!ReadGuestArray(U(1), 4, values)) return 0;
                glVertexAttribI4iv(U(0), values.data());
            } else {
                std::vector<GLuint> values;
                if(!ReadGuestArray(U(1), 4, values)) return 0;
                glVertexAttribI4uiv(U(0), values.data());
            }
            return 0;
        }
        case LC32OpenGLESOpVertexAttribIPointer: {
            REQUIRE(5);
            GLint binding = 0;
            glGetIntegerv(GL_ARRAY_BUFFER_BINDING, &binding);
            if(!ClientMemoryPointerAllowed(binding, U(4))) {
                SetBridgeError(GL_INVALID_OPERATION);
                return 0;
            }
            const bool valid = VertexAttribDescriptorValid(U(0), I(1), U(2),
                I(3), true);
            if(!valid) {
                glVertexAttribIPointer(U(0), I(1), U(2), I(3), binding
                    ? reinterpret_cast<const void *>(
                        static_cast<uintptr_t>(U(4)))
                    : nullptr);
                return 0;
            }
            if(!binding) {
                ClientArrayDescriptor descriptor;
                descriptor.kind = ClientArrayKind::VertexAttrib;
                descriptor.index = U(0);
                descriptor.size = I(1);
                descriptor.type = U(2);
                descriptor.stride = I(3);
                descriptor.guestPointer = U(4);
                descriptor.integer = true;
                descriptor.valid = true;
                RememberVertexAttribPointer(&descriptor, descriptor.index);
                glVertexAttribIPointer(descriptor.index, descriptor.size,
                    descriptor.type, descriptor.stride, nullptr);
                return 0;
            }
            RememberVertexAttribPointer(nullptr, U(0));
            glVertexAttribIPointer(U(0), I(1), U(2), I(3),
                reinterpret_cast<const void *>(
                    static_cast<uintptr_t>(U(4))));
            return 0;
        }
        case LC32OpenGLESOpUniform1fv:
            return DispatchInputArray<GLfloat>(call, 1,
                [](GLint l, GLsizei c, const GLfloat *v) { glUniform1fv(l, c, v); });
        case LC32OpenGLESOpUniform2fv:
            return DispatchInputArray<GLfloat>(call, 2,
                [](GLint l, GLsizei c, const GLfloat *v) { glUniform2fv(l, c, v); });
        case LC32OpenGLESOpUniform3fv:
            return DispatchInputArray<GLfloat>(call, 3,
                [](GLint l, GLsizei c, const GLfloat *v) { glUniform3fv(l, c, v); });
        case LC32OpenGLESOpUniform4fv:
            return DispatchInputArray<GLfloat>(call, 4,
                [](GLint l, GLsizei c, const GLfloat *v) { glUniform4fv(l, c, v); });
        case LC32OpenGLESOpUniform1iv:
            return DispatchInputArray<GLint>(call, 1,
                [](GLint l, GLsizei c, const GLint *v) { glUniform1iv(l, c, v); });
        case LC32OpenGLESOpUniform2iv:
            return DispatchInputArray<GLint>(call, 2,
                [](GLint l, GLsizei c, const GLint *v) { glUniform2iv(l, c, v); });
        case LC32OpenGLESOpUniform3iv:
            return DispatchInputArray<GLint>(call, 3,
                [](GLint l, GLsizei c, const GLint *v) { glUniform3iv(l, c, v); });
        case LC32OpenGLESOpUniform4iv:
            return DispatchInputArray<GLint>(call, 4,
                [](GLint l, GLsizei c, const GLint *v) { glUniform4iv(l, c, v); });
        case LC32OpenGLESOpUniform1uiv:
            return DispatchInputArray<GLuint>(call, 1,
                [](GLint l, GLsizei c, const GLuint *v) { glUniform1uiv(l, c, v); });
        case LC32OpenGLESOpUniform2uiv:
            return DispatchInputArray<GLuint>(call, 2,
                [](GLint l, GLsizei c, const GLuint *v) { glUniform2uiv(l, c, v); });
        case LC32OpenGLESOpUniform3uiv:
            return DispatchInputArray<GLuint>(call, 3,
                [](GLint l, GLsizei c, const GLuint *v) { glUniform3uiv(l, c, v); });
        case LC32OpenGLESOpUniform4uiv:
            return DispatchInputArray<GLuint>(call, 4,
                [](GLint l, GLsizei c, const GLuint *v) { glUniform4uiv(l, c, v); });
        case LC32OpenGLESOpProgramUniform1fvEXT:
            return DispatchProgramUniformArray<GLfloat>(call, 1,
                [](GLuint p, GLint l, GLsizei c, const GLfloat *v) {
                    glProgramUniform1fvEXT(p, l, c, v);
                });
        case LC32OpenGLESOpProgramUniform2fvEXT:
            return DispatchProgramUniformArray<GLfloat>(call, 2,
                [](GLuint p, GLint l, GLsizei c, const GLfloat *v) {
                    glProgramUniform2fvEXT(p, l, c, v);
                });
        case LC32OpenGLESOpProgramUniform3fvEXT:
            return DispatchProgramUniformArray<GLfloat>(call, 3,
                [](GLuint p, GLint l, GLsizei c, const GLfloat *v) {
                    glProgramUniform3fvEXT(p, l, c, v);
                });
        case LC32OpenGLESOpProgramUniform4fvEXT:
            return DispatchProgramUniformArray<GLfloat>(call, 4,
                [](GLuint p, GLint l, GLsizei c, const GLfloat *v) {
                    glProgramUniform4fvEXT(p, l, c, v);
                });
        case LC32OpenGLESOpProgramUniform1ivEXT:
            return DispatchProgramUniformArray<GLint>(call, 1,
                [](GLuint p, GLint l, GLsizei c, const GLint *v) {
                    glProgramUniform1ivEXT(p, l, c, v);
                });
        case LC32OpenGLESOpProgramUniform2ivEXT:
            return DispatchProgramUniformArray<GLint>(call, 2,
                [](GLuint p, GLint l, GLsizei c, const GLint *v) {
                    glProgramUniform2ivEXT(p, l, c, v);
                });
        case LC32OpenGLESOpProgramUniform3ivEXT:
            return DispatchProgramUniformArray<GLint>(call, 3,
                [](GLuint p, GLint l, GLsizei c, const GLint *v) {
                    glProgramUniform3ivEXT(p, l, c, v);
                });
        case LC32OpenGLESOpProgramUniform4ivEXT:
            return DispatchProgramUniformArray<GLint>(call, 4,
                [](GLuint p, GLint l, GLsizei c, const GLint *v) {
                    glProgramUniform4ivEXT(p, l, c, v);
                });
        case LC32OpenGLESOpProgramUniform1uivEXT:
            return DispatchProgramUniformArray<GLuint>(call, 1,
                [](GLuint p, GLint l, GLsizei c, const GLuint *v) {
                    glProgramUniform1uivEXT(p, l, c, v);
                });
        case LC32OpenGLESOpProgramUniform2uivEXT:
            return DispatchProgramUniformArray<GLuint>(call, 2,
                [](GLuint p, GLint l, GLsizei c, const GLuint *v) {
                    glProgramUniform2uivEXT(p, l, c, v);
                });
        case LC32OpenGLESOpProgramUniform3uivEXT:
            return DispatchProgramUniformArray<GLuint>(call, 3,
                [](GLuint p, GLint l, GLsizei c, const GLuint *v) {
                    glProgramUniform3uivEXT(p, l, c, v);
                });
        case LC32OpenGLESOpProgramUniform4uivEXT:
            return DispatchProgramUniformArray<GLuint>(call, 4,
                [](GLuint p, GLint l, GLsizei c, const GLuint *v) {
                    glProgramUniform4uivEXT(p, l, c, v);
                });
        case LC32OpenGLESOpUniformMatrix2fv:
        case LC32OpenGLESOpUniformMatrix3fv:
        case LC32OpenGLESOpUniformMatrix4fv: {
            REQUIRE(4);
            size_t side = opcode == LC32OpenGLESOpUniformMatrix2fv ? 2 :
                          opcode == LC32OpenGLESOpUniformMatrix3fv ? 3 : 4;
            size_t count;
            if(!ReadCount(I(1), side * side, count)) return 0;
            std::vector<GLfloat> values;
            if(!ReadGuestArray(U(3), count, values)) return 0;
            if(side == 2) glUniformMatrix2fv(I(0), I(1), U(2), values.data());
            else if(side == 3) glUniformMatrix3fv(I(0), I(1), U(2), values.data());
            else glUniformMatrix4fv(I(0), I(1), U(2), values.data());
            return 0;
        }
        case LC32OpenGLESOpProgramUniformMatrix2fvEXT:
        case LC32OpenGLESOpProgramUniformMatrix3fvEXT:
        case LC32OpenGLESOpProgramUniformMatrix4fvEXT: {
            REQUIRE(5);
            const size_t side =
                opcode == LC32OpenGLESOpProgramUniformMatrix2fvEXT ? 2 :
                opcode == LC32OpenGLESOpProgramUniformMatrix3fvEXT ? 3 : 4;
            size_t elementCount;
            if(!ReadCount(I(2), side * side, elementCount)) return 0;
            std::vector<GLfloat> values;
            if(!ReadGuestArray(U(4), elementCount, values)) return 0;
            if(side == 2)
                glProgramUniformMatrix2fvEXT(U(0), I(1), I(2), U(3),
                    values.data());
            else if(side == 3)
                glProgramUniformMatrix3fvEXT(U(0), I(1), I(2), U(3),
                    values.data());
            else
                glProgramUniformMatrix4fvEXT(U(0), I(1), I(2), U(3),
                    values.data());
            return 0;
        }
        case LC32OpenGLESOpUniformMatrix2x3fv:
        case LC32OpenGLESOpUniformMatrix2x4fv:
        case LC32OpenGLESOpUniformMatrix3x2fv:
        case LC32OpenGLESOpUniformMatrix3x4fv:
        case LC32OpenGLESOpUniformMatrix4x2fv:
        case LC32OpenGLESOpUniformMatrix4x3fv: {
            REQUIRE(4);
            size_t width = 0, height = 0;
            if(opcode == LC32OpenGLESOpUniformMatrix2x3fv) {
                width = 2; height = 3;
            } else if(opcode == LC32OpenGLESOpUniformMatrix2x4fv) {
                width = 2; height = 4;
            } else if(opcode == LC32OpenGLESOpUniformMatrix3x2fv) {
                width = 3; height = 2;
            } else if(opcode == LC32OpenGLESOpUniformMatrix3x4fv) {
                width = 3; height = 4;
            } else if(opcode == LC32OpenGLESOpUniformMatrix4x2fv) {
                width = 4; height = 2;
            } else {
                width = 4; height = 3;
            }
            size_t elementCount;
            if(!ReadCount(I(1), width * height, elementCount)) return 0;
            std::vector<GLfloat> values;
            if(!ReadGuestArray(U(3), elementCount, values)) return 0;
            if(width == 2 && height == 3)
                glUniformMatrix2x3fv(I(0), I(1), U(2), values.data());
            else if(width == 2 && height == 4)
                glUniformMatrix2x4fv(I(0), I(1), U(2), values.data());
            else if(width == 3 && height == 2)
                glUniformMatrix3x2fv(I(0), I(1), U(2), values.data());
            else if(width == 3 && height == 4)
                glUniformMatrix3x4fv(I(0), I(1), U(2), values.data());
            else if(width == 4 && height == 2)
                glUniformMatrix4x2fv(I(0), I(1), U(2), values.data());
            else
                glUniformMatrix4x3fv(I(0), I(1), U(2), values.data());
            return 0;
        }
        case LC32OpenGLESOpProgramUniformMatrix2x3fvEXT:
        case LC32OpenGLESOpProgramUniformMatrix2x4fvEXT:
        case LC32OpenGLESOpProgramUniformMatrix3x2fvEXT:
        case LC32OpenGLESOpProgramUniformMatrix3x4fvEXT:
        case LC32OpenGLESOpProgramUniformMatrix4x2fvEXT:
        case LC32OpenGLESOpProgramUniformMatrix4x3fvEXT: {
            REQUIRE(5);
            size_t width = 0, height = 0;
            if(opcode == LC32OpenGLESOpProgramUniformMatrix2x3fvEXT) {
                width = 2; height = 3;
            } else if(opcode ==
                    LC32OpenGLESOpProgramUniformMatrix2x4fvEXT) {
                width = 2; height = 4;
            } else if(opcode ==
                    LC32OpenGLESOpProgramUniformMatrix3x2fvEXT) {
                width = 3; height = 2;
            } else if(opcode ==
                    LC32OpenGLESOpProgramUniformMatrix3x4fvEXT) {
                width = 3; height = 4;
            } else if(opcode ==
                    LC32OpenGLESOpProgramUniformMatrix4x2fvEXT) {
                width = 4; height = 2;
            } else {
                width = 4; height = 3;
            }
            size_t elementCount;
            if(!ReadCount(I(2), width * height, elementCount)) return 0;
            std::vector<GLfloat> values;
            if(!ReadGuestArray(U(4), elementCount, values)) return 0;
            if(width == 2 && height == 3)
                glProgramUniformMatrix2x3fvEXT(U(0), I(1), I(2), U(3), values.data());
            else if(width == 2 && height == 4)
                glProgramUniformMatrix2x4fvEXT(U(0), I(1), I(2), U(3), values.data());
            else if(width == 3 && height == 2)
                glProgramUniformMatrix3x2fvEXT(U(0), I(1), I(2), U(3), values.data());
            else if(width == 3 && height == 4)
                glProgramUniformMatrix3x4fvEXT(U(0), I(1), I(2), U(3), values.data());
            else if(width == 4 && height == 2)
                glProgramUniformMatrix4x2fvEXT(U(0), I(1), I(2), U(3), values.data());
            else
                glProgramUniformMatrix4x3fvEXT(U(0), I(1), I(2), U(3), values.data());
            return 0;
        }
        case LC32OpenGLESOpDrawRangeElements: {
            REQUIRE(6);
            const int32_t count = I(3);
            if(count < 0 || U(2) < U(1)) {
                SetBridgeError(GL_INVALID_VALUE);
                return 0;
            }
            GLint binding = 0;
            glGetIntegerv(GL_ELEMENT_ARRAY_BUFFER_BINDING, &binding);
            if(binding) {
                if(!EnabledClientArrays().empty()) {
                    SetBridgeError(GL_INVALID_OPERATION);
                    return 0;
                }
                glDrawRangeElements(U(0), U(1), U(2), count, U(4),
                    reinterpret_cast<const void *>(
                        static_cast<uintptr_t>(U(5))));
                return 0;
            }
            const size_t elementSize = IndexElementSize(U(4));
            size_t byteCount;
            if(!elementSize || !ReadCount(count, elementSize, byteCount)) {
                SetBridgeError(!elementSize ? GL_INVALID_ENUM : GL_INVALID_VALUE);
                return 0;
            }
            if(!count) {
                LC32_GL_TIME_NATIVE(glDrawRangeElements(U(0), U(1), U(2), count, U(4), nullptr));
                return 0;
            }
            const bool allowZeroCopy = GLZeroCopyClientArraysEnabled();
            const uint8_t *directIndices = allowZeroCopy
                ? reinterpret_cast<const uint8_t *>(
                      ContiguousGuestReadSpan(U(5), byteCount))
                : nullptr;
            std::vector<uint8_t> indices;
            const uint8_t *indexData = directIndices;
            const uint64_t idxCopyStart =
                profileSample ? mach_absolute_time() : 0;
            if(!indexData) {
                if(!ReadGuestBytes(U(5), byteCount, indices)) return 0;
                indexData = indices.data();
                if(profileSample && byteCount) {
                    profileSample->stagingCopyTicks +=
                        mach_absolute_time() - idxCopyStart;
                    profileSample->stagingCopiedBytes += byteCount;
                    profileSample->stagingBytes += byteCount;
                    profileSample->stagingRecorded = true;
                }
            } else if(profileSample && byteCount) {
                profileSample->stagingBytes += byteCount;
                profileSample->stagingRecorded = true;
            }
            size_t maximumIndex;
            bool hasIndex;
            const uint64_t maxIdxStart =
                profileSample ? mach_absolute_time() : 0;
            if(!MaximumIndexFromBytes(U(4), indexData, byteCount,
                    maximumIndex, hasIndex)) {
                SetBridgeError(GL_INVALID_ENUM);
                return 0;
            }
            if(profileSample) {
                profileSample->stagingSetupTicks +=
                    mach_absolute_time() - maxIdxStart;
            }
            std::vector<StagedClientArray> staged;
            if(hasIndex && !StageClientArrays(maximumIndex, staged, profileSample))
                return 0;
            LC32_GL_TIME_NATIVE(glDrawRangeElements(U(0), U(1), U(2), count, U(4),
                indexData));
            return 0;
        }
        case LC32OpenGLESOpDrawElements: {
            REQUIRE(4);
            GLint binding = 0;
            glGetIntegerv(GL_ELEMENT_ARRAY_BUFFER_BINDING, &binding);
            if(binding) {
                if(!EnabledClientArrays().empty()) {
                    /*
                     * An element-buffer offset does not expose its indices to
                     * the bridge, so there is no safe upper bound for copying
                     * guest client arrays. Buffer-backed attributes still use
                     * this path normally.
                     */
                    SetBridgeError(GL_INVALID_OPERATION);
                    return 0;
                }
                ApplyNpotTextureClampIfNeeded(GL_TEXTURE_2D, true);
                LC32_GL_TIME_NATIVE(glDrawElements(U(0), I(1), U(2),
                    reinterpret_cast<const void *>(static_cast<uintptr_t>(U(3)))));
                return 0;
            }
            size_t elementSize = IndexElementSize(U(2));
            size_t count;
            if(!elementSize || !ReadCount(I(1), elementSize, count)) {
                SetBridgeError(GL_INVALID_ENUM);
                return 0;
            }
            if(I(1) == 0) {
                LC32_GL_TIME_NATIVE(glDrawElements(U(0), I(1), U(2), nullptr));
                return 0;
            }
            const bool allowZeroCopy = GLZeroCopyClientArraysEnabled();
            const uint8_t *directIndices = allowZeroCopy
                ? reinterpret_cast<const uint8_t *>(
                      ContiguousGuestReadSpan(U(3), count))
                : nullptr;
            std::vector<uint8_t> indices;
            const uint8_t *indexData = directIndices;
            const uint64_t idxCopyStart =
                profileSample ? mach_absolute_time() : 0;
            if(!indexData) {
                if(!ReadGuestBytes(U(3), count, indices)) return 0;
                indexData = indices.data();
                if(profileSample && count) {
                    profileSample->stagingCopyTicks +=
                        mach_absolute_time() - idxCopyStart;
                    profileSample->stagingCopiedBytes += count;
                    profileSample->stagingBytes += count;
                    profileSample->stagingRecorded = true;
                }
            } else if(profileSample && count) {
                profileSample->stagingBytes += count;
                profileSample->stagingRecorded = true;
            }
            size_t maximumIndex;
            bool hasIndex;
            const uint64_t maxIdxStart =
                profileSample ? mach_absolute_time() : 0;
            if(!MaximumIndexFromBytes(U(2), indexData, count,
                    maximumIndex, hasIndex)) {
                SetBridgeError(GL_INVALID_ENUM);
                return 0;
            }
            if(profileSample) {
                profileSample->stagingSetupTicks +=
                    mach_absolute_time() - maxIdxStart;
            }
            std::vector<StagedClientArray> staged;
            if(hasIndex && !StageClientArrays(maximumIndex, staged, profileSample))
                return 0;
            ApplyNpotTextureClampIfNeeded(GL_TEXTURE_2D, true);
            LC32_GL_TIME_NATIVE(glDrawElements(U(0), I(1), U(2), indexData));
            return 0;
        }
        case LC32OpenGLESOpDrawElementsInstancedEXT: {
            REQUIRE(5);
            const int32_t count = I(1);
            const int32_t instanceCount = I(4);
            if(count < 0 || instanceCount < 0) {
                SetBridgeError(GL_INVALID_VALUE);
                return 0;
            }
            GLint binding = 0;
            glGetIntegerv(GL_ELEMENT_ARRAY_BUFFER_BINDING, &binding);
            if(!count || !instanceCount) {
                const void *indices = binding
                    ? reinterpret_cast<const void *>(
                        static_cast<uintptr_t>(U(3)))
                    : nullptr;
                LC32_GL_TIME_NATIVE(glDrawElementsInstancedEXT(U(0), count, U(2), indices,
                    instanceCount));
                return 0;
            }
            if(binding) {
                if(!EnabledClientArrays().empty()) {
                    SetBridgeError(GL_INVALID_OPERATION);
                    return 0;
                }
                ApplyNpotTextureClampIfNeeded(GL_TEXTURE_2D, true);
                LC32_GL_TIME_NATIVE(glDrawElementsInstancedEXT(U(0), count, U(2),
                    reinterpret_cast<const void *>(
                        static_cast<uintptr_t>(U(3))), instanceCount));
                return 0;
            }
            const size_t elementSize = IndexElementSize(U(2));
            size_t byteCount;
            if(!elementSize || !ReadCount(count, elementSize, byteCount)) {
                SetBridgeError(!elementSize ? GL_INVALID_ENUM : GL_INVALID_VALUE);
                return 0;
            }
            const bool allowZeroCopy = GLZeroCopyClientArraysEnabled();
            const uint8_t *directIndices = allowZeroCopy
                ? reinterpret_cast<const uint8_t *>(
                      ContiguousGuestReadSpan(U(3), byteCount))
                : nullptr;
            std::vector<uint8_t> indices;
            const uint8_t *indexData = directIndices;
            const uint64_t idxCopyStart =
                profileSample ? mach_absolute_time() : 0;
            if(!indexData) {
                if(!ReadGuestBytes(U(3), byteCount, indices)) return 0;
                indexData = indices.data();
                if(profileSample && byteCount) {
                    profileSample->stagingCopyTicks +=
                        mach_absolute_time() - idxCopyStart;
                    profileSample->stagingCopiedBytes += byteCount;
                    profileSample->stagingBytes += byteCount;
                    profileSample->stagingRecorded = true;
                }
            } else if(profileSample && byteCount) {
                profileSample->stagingBytes += byteCount;
                profileSample->stagingRecorded = true;
            }
            size_t maximumIndex;
            bool hasIndex;
            const uint64_t maxIdxStart =
                profileSample ? mach_absolute_time() : 0;
            if(!MaximumIndexFromBytes(U(2), indexData, byteCount,
                    maximumIndex, hasIndex)) {
                SetBridgeError(GL_INVALID_ENUM);
                return 0;
            }
            if(profileSample) {
                profileSample->stagingSetupTicks +=
                    mach_absolute_time() - maxIdxStart;
            }
            std::vector<StagedClientArray> staged;
            if(hasIndex && !StageClientArrays(maximumIndex,
                    static_cast<size_t>(instanceCount), staged, profileSample))
                return 0;
            ApplyNpotTextureClampIfNeeded(GL_TEXTURE_2D, true);
            LC32_GL_TIME_NATIVE(glDrawElementsInstancedEXT(U(0), count, U(2), indexData,
                instanceCount));
            return 0;
        }
        case LC32OpenGLESOpVertexAttribPointer: {
            REQUIRE(6);
            GLint binding = 0;
            glGetIntegerv(GL_ARRAY_BUFFER_BINDING, &binding);
            if(!ClientMemoryPointerAllowed(binding, U(5))) {
                SetBridgeError(GL_INVALID_OPERATION);
                return 0;
            }
            const bool valid = VertexAttribDescriptorValid(U(0), I(1), U(2),
                I(4), false);
            const GLenum hostType =
                TranslateHalfFloatTypeForCurrentContext(U(2));
            if(!valid) {
                glVertexAttribPointer(U(0), I(1), hostType, U(3), I(4), binding
                    ? reinterpret_cast<const void *>(
                        static_cast<uintptr_t>(U(5)))
                    : nullptr);
                return 0;
            }
            if(!binding) {
                ClientArrayDescriptor descriptor;
                descriptor.kind = ClientArrayKind::VertexAttrib;
                descriptor.index = U(0);
                descriptor.size = I(1);
                descriptor.type = hostType;
                descriptor.normalized = static_cast<GLboolean>(U(3));
                descriptor.stride = I(4);
                descriptor.guestPointer = U(5);
                descriptor.valid = true;
                RememberVertexAttribPointer(&descriptor, descriptor.index);
                /* Preserve the host-side metadata without retaining a guest
                 * address that is meaningless in the host address space. */
                glVertexAttribPointer(descriptor.index, descriptor.size,
                    descriptor.type, descriptor.normalized,
                    descriptor.stride, nullptr);
                return 0;
            }
            RememberVertexAttribPointer(nullptr, U(0));
            glVertexAttribPointer(U(0), I(1), hostType, U(3), I(4),
                reinterpret_cast<const void *>(static_cast<uintptr_t>(U(5))));
            return 0;
        }
        case LC32OpenGLESOpVertexAttrib1fv:
        case LC32OpenGLESOpVertexAttrib2fv:
        case LC32OpenGLESOpVertexAttrib3fv:
        case LC32OpenGLESOpVertexAttrib4fv: {
            REQUIRE(2);
            const size_t count =
                static_cast<size_t>(opcode - LC32OpenGLESOpVertexAttrib1fv) + 1;
            std::vector<GLfloat> values;
            if(!ReadGuestArray(U(1), count, values)) return 0;
            switch(count) {
                case 1: glVertexAttrib1fv(U(0), values.data()); break;
                case 2: glVertexAttrib2fv(U(0), values.data()); break;
                case 3: glVertexAttrib3fv(U(0), values.data()); break;
                case 4: glVertexAttrib4fv(U(0), values.data()); break;
            }
            return 0;
        }
        case LC32OpenGLESOpFogfv: {
            REQUIRE(2);
            const size_t count = FogElementCount(U(0));
            if(!count) {
                const GLfloat dummy[4] = {};
                glFogfv(U(0), dummy);
                return 0;
            }
            std::vector<GLfloat> values;
            if(!ReadGuestArray(U(1), count, values)) return 0;
            glFogfv(U(0), values.data());
            return 0;
        }
        case LC32OpenGLESOpFogxv: {
            REQUIRE(2);
            const size_t count = FogElementCount(U(0));
            if(!count) {
                const GLfixed dummy[4] = {};
                glFogxv(U(0), dummy);
                return 0;
            }
            std::vector<GLfixed> values;
            if(!ReadGuestArray(U(1), count, values)) return 0;
            glFogxv(U(0), values.data());
            return 0;
        }
        case LC32OpenGLESOpClipPlanef:
        case LC32OpenGLESOpClipPlanex: {
            REQUIRE(2);
            if(opcode == LC32OpenGLESOpClipPlanef) {
                std::vector<GLfloat> values;
                if(!ReadGuestArray(U(1), 4, values)) return 0;
                glClipPlanef(U(0), values.data());
            } else {
                std::vector<GLfixed> values;
                if(!ReadGuestArray(U(1), 4, values)) return 0;
                glClipPlanex(U(0), values.data());
            }
            return 0;
        }
        case LC32OpenGLESOpLightfv: {
            REQUIRE(3);
            const size_t count = LightElementCount(U(1));
            if(!count) {
                const GLfloat dummy[4] = {};
                glLightfv(U(0), U(1), dummy);
                return 0;
            }
            std::vector<GLfloat> values;
            if(!ReadGuestArray(U(2), count, values)) return 0;
            glLightfv(U(0), U(1), values.data());
            return 0;
        }
        case LC32OpenGLESOpLightxv: {
            REQUIRE(3);
            const size_t count = LightElementCount(U(1));
            if(!count) {
                const GLfixed dummy[4] = {};
                glLightxv(U(0), U(1), dummy);
                return 0;
            }
            std::vector<GLfixed> values;
            if(!ReadGuestArray(U(2), count, values)) return 0;
            glLightxv(U(0), U(1), values.data());
            return 0;
        }
        case LC32OpenGLESOpMaterialfv: {
            REQUIRE(3);
            const size_t count = MaterialElementCount(U(1));
            if(!count) {
                const GLfloat dummy[4] = {};
                glMaterialfv(U(0), U(1), dummy);
                return 0;
            }
            std::vector<GLfloat> values;
            if(!ReadGuestArray(U(2), count, values)) return 0;
            glMaterialfv(U(0), U(1), values.data());
            return 0;
        }
        case LC32OpenGLESOpMaterialxv: {
            REQUIRE(3);
            const size_t count = MaterialElementCount(U(1));
            if(!count) {
                const GLfixed dummy[4] = {};
                glMaterialxv(U(0), U(1), dummy);
                return 0;
            }
            std::vector<GLfixed> values;
            if(!ReadGuestArray(U(2), count, values)) return 0;
            glMaterialxv(U(0), U(1), values.data());
            return 0;
        }
        case LC32OpenGLESOpLightModelfv:
        case LC32OpenGLESOpLightModelxv: {
            REQUIRE(2);
            const size_t count = LightModelElementCount(U(0));
            if(!count) {
                if(opcode == LC32OpenGLESOpLightModelfv) {
                    const GLfloat dummy[4] = {};
                    glLightModelfv(U(0), dummy);
                } else {
                    const GLfixed dummy[4] = {};
                    glLightModelxv(U(0), dummy);
                }
                return 0;
            }
            if(opcode == LC32OpenGLESOpLightModelfv) {
                std::vector<GLfloat> values;
                if(!ReadGuestArray(U(1), count, values)) return 0;
                glLightModelfv(U(0), values.data());
            } else {
                std::vector<GLfixed> values;
                if(!ReadGuestArray(U(1), count, values)) return 0;
                glLightModelxv(U(0), values.data());
            }
            return 0;
        }
        case LC32OpenGLESOpPointParameterfv:
        case LC32OpenGLESOpPointParameterxv: {
            REQUIRE(2);
            const size_t count = PointParameterElementCount(U(0));
            if(!count) {
                if(opcode == LC32OpenGLESOpPointParameterfv) {
                    const GLfloat dummy[3] = {};
                    glPointParameterfv(U(0), dummy);
                } else {
                    const GLfixed dummy[3] = {};
                    glPointParameterxv(U(0), dummy);
                }
                return 0;
            }
            if(opcode == LC32OpenGLESOpPointParameterfv) {
                std::vector<GLfloat> values;
                if(!ReadGuestArray(U(1), count, values)) return 0;
                glPointParameterfv(U(0), values.data());
            } else {
                std::vector<GLfixed> values;
                if(!ReadGuestArray(U(1), count, values)) return 0;
                glPointParameterxv(U(0), values.data());
            }
            return 0;
        }
        case LC32OpenGLESOpClientActiveTexture: {
            REQUIRE(1);
            glClientActiveTexture(U(0));
            GLint activeTexture = GL_TEXTURE0;
            glGetIntegerv(GL_CLIENT_ACTIVE_TEXTURE, &activeTexture);
            SetClientActiveTexture((GLenum)activeTexture);
            return 0;
        }
        case LC32OpenGLESOpNormalPointer: {
            REQUIRE(3);
            GLint binding = 0;
            glGetIntegerv(GL_ARRAY_BUFFER_BINDING, &binding);
            if(!ClientMemoryPointerAllowed(binding, U(2))) {
                SetBridgeError(GL_INVALID_OPERATION);
                return 0;
            }
            if(!FixedClientDescriptorValid(ClientArrayKind::Normal, 3, U(0),
                    I(1))) {
                glNormalPointer(U(0), I(1), binding
                    ? reinterpret_cast<const GLvoid *>(
                        static_cast<uintptr_t>(U(2)))
                    : nullptr);
                return 0;
            }
            if(!binding) {
                ClientArrayDescriptor descriptor;
                descriptor.kind = ClientArrayKind::Normal;
                descriptor.size = 3;
                descriptor.type = U(0);
                descriptor.stride = I(1);
                descriptor.guestPointer = U(2);
                descriptor.valid = true;
                RememberClientPointer(&descriptor, ClientArrayKind::Normal);
                glNormalPointer(U(0), I(1), nullptr);
                return 0;
            }
            RememberClientPointer(nullptr, ClientArrayKind::Normal);
            const GLvoid *pointer = reinterpret_cast<const GLvoid *>(
                static_cast<uintptr_t>(U(2)));
            glNormalPointer(U(0), I(1), pointer);
            return 0;
        }
        case LC32OpenGLESOpTexEnvi: {
            REQUIRE(3);
            glTexEnvi(U(0), U(1), I(2));
            return 0;
        }
        case LC32OpenGLESOpTexEnvf: {
            REQUIRE(3);
            glTexEnvf(U(0), U(1), F(2));
            return 0;
        }
        case LC32OpenGLESOpTexEnvfv: {
            REQUIRE(3);
            const size_t count = TextureEnvironmentElementCount(U(1));
            if(!count) {
                const GLfloat dummy[4] = {};
                glTexEnvfv(U(0), U(1), dummy);
                return 0;
            }
            std::vector<GLfloat> values;
            if(!ReadGuestArray(U(2), count, values)) return 0;
            glTexEnvfv(U(0), U(1), values.data());
            return 0;
        }
        case LC32OpenGLESOpTexEnviv:
        case LC32OpenGLESOpTexEnvxv: {
            REQUIRE(3);
            const size_t count = TextureEnvironmentElementCount(U(1));
            if(!count) {
                if(opcode == LC32OpenGLESOpTexEnviv) {
                    const GLint dummy[4] = {};
                    glTexEnviv(U(0), U(1), dummy);
                } else {
                    const GLfixed dummy[4] = {};
                    glTexEnvxv(U(0), U(1), dummy);
                }
                return 0;
            }
            if(opcode == LC32OpenGLESOpTexEnviv) {
                std::vector<GLint> values;
                if(!ReadGuestArray(U(2), count, values)) return 0;
                glTexEnviv(U(0), U(1), values.data());
            } else {
                std::vector<GLfixed> values;
                if(!ReadGuestArray(U(2), count, values)) return 0;
                glTexEnvxv(U(0), U(1), values.data());
            }
            return 0;
        }
        case LC32OpenGLESOpTexParameterxv: {
            REQUIRE(3);
            const GLenum target = U(0);
            const GLenum pname = U(1);
            const size_t count = TextureParameterElementCount(pname);
            if(!count) {
                const GLfixed dummy[4] = {};
                glTexParameterxv(target, pname, dummy);
                return 0;
            }
            std::vector<GLfixed> values;
            if(!ReadGuestArray(U(2), count, values)) return 0;
            if(!values.empty() && pname == kGlGenerateMipmap &&
               !CurrentContextIsES1()) {
                RecordGenerateMipmapFlag(target, values[0] != 0);
                return 0;
            }
            if(!values.empty() && target == GL_TEXTURE_2D &&
               (pname == GL_TEXTURE_MIN_FILTER ||
                pname == GL_TEXTURE_WRAP_S ||
                pname == GL_TEXTURE_WRAP_T)) {
                RecordTex2DFilterOrWrap(
                    target, pname, static_cast<GLenum>(values[0]));
                if(FixTextureMinFilterEnabled()) {
                    glTexParameterxv(target, pname, values.data());
                    ApplyNpotTextureClampIfNeeded(target);
                    return 0;
                }
            }
            glTexParameterxv(target, pname, values.data());
            return 0;
        }
        case LC32OpenGLESOpMultMatrixf: {
            REQUIRE(1);
            std::vector<GLfloat> matrix;
            if(!ReadGuestArray(U(0), 16, matrix)) return 0;
            glMultMatrixf(matrix.data());
            return 0;
        }
        case LC32OpenGLESOpLoadMatrixf: {
            REQUIRE(1);
            std::vector<GLfloat> matrix;
            if(!ReadGuestArray(U(0), 16, matrix)) return 0;
            glLoadMatrixf(matrix.data());
            return 0;
        }
        case LC32OpenGLESOpMultMatrixx:
        case LC32OpenGLESOpLoadMatrixx: {
            REQUIRE(1);
            std::vector<GLfixed> matrix;
            if(!ReadGuestArray(U(0), 16, matrix)) return 0;
            if(opcode == LC32OpenGLESOpMultMatrixx)
                glMultMatrixx(matrix.data());
            else
                glLoadMatrixx(matrix.data());
            return 0;
        }
        case LC32OpenGLESOpDrawTexfvOES:
        case LC32OpenGLESOpDrawTexivOES:
        case LC32OpenGLESOpDrawTexsvOES:
        case LC32OpenGLESOpDrawTexxvOES: {
            REQUIRE(1);
            if(opcode == LC32OpenGLESOpDrawTexfvOES) {
                std::vector<GLfloat> values;
                if(!ReadGuestArray(U(0), 5, values)) return 0;
                glDrawTexfvOES(values.data());
            } else if(opcode == LC32OpenGLESOpDrawTexivOES) {
                std::vector<GLint> values;
                if(!ReadGuestArray(U(0), 5, values)) return 0;
                glDrawTexivOES(values.data());
            } else if(opcode == LC32OpenGLESOpDrawTexsvOES) {
                std::vector<GLshort> values;
                if(!ReadGuestArray(U(0), 5, values)) return 0;
                glDrawTexsvOES(values.data());
            } else {
                std::vector<GLfixed> values;
                if(!ReadGuestArray(U(0), 5, values)) return 0;
                glDrawTexxvOES(values.data());
            }
            return 0;
        }
        case LC32OpenGLESOpMatrixIndexPointerOES:
        case LC32OpenGLESOpWeightPointerOES: {
            REQUIRE(4);
            const ClientArrayKind kind =
                opcode == LC32OpenGLESOpMatrixIndexPointerOES
                    ? ClientArrayKind::MatrixIndex
                    : ClientArrayKind::Weight;
            GLint binding = 0;
            glGetIntegerv(GL_ARRAY_BUFFER_BINDING, &binding);
            if(!ClientMemoryPointerAllowed(binding, U(3))) {
                SetBridgeError(GL_INVALID_OPERATION);
                return 0;
            }
            if(!FixedClientDescriptorValid(kind, I(0), U(1), I(2))) {
                const GLvoid *pointer = binding
                    ? reinterpret_cast<const GLvoid *>(
                        static_cast<uintptr_t>(U(3)))
                    : nullptr;
                if(kind == ClientArrayKind::MatrixIndex)
                    glMatrixIndexPointerOES(I(0), U(1), I(2), pointer);
                else
                    glWeightPointerOES(I(0), U(1), I(2), pointer);
                return 0;
            }
            if(!binding) {
                ClientArrayDescriptor descriptor;
                descriptor.kind = kind;
                descriptor.size = I(0);
                descriptor.type = U(1);
                descriptor.stride = I(2);
                descriptor.guestPointer = U(3);
                descriptor.valid = true;
                RememberClientPointer(&descriptor, kind);
                if(kind == ClientArrayKind::MatrixIndex)
                    glMatrixIndexPointerOES(I(0), U(1), I(2), nullptr);
                else
                    glWeightPointerOES(I(0), U(1), I(2), nullptr);
                return 0;
            }
            RememberClientPointer(nullptr, kind);
            const GLvoid *pointer = reinterpret_cast<const GLvoid *>(
                static_cast<uintptr_t>(U(3)));
            if(kind == ClientArrayKind::MatrixIndex)
                glMatrixIndexPointerOES(I(0), U(1), I(2), pointer);
            else
                glWeightPointerOES(I(0), U(1), I(2), pointer);
            return 0;
        }
        case LC32OpenGLESOpPointSizePointerOES: {
            REQUIRE(3);
            GLint binding = 0;
            glGetIntegerv(GL_ARRAY_BUFFER_BINDING, &binding);
            if(!ClientMemoryPointerAllowed(binding, U(2))) {
                SetBridgeError(GL_INVALID_OPERATION);
                return 0;
            }
            if(!FixedClientDescriptorValid(ClientArrayKind::PointSize, 1,
                    U(0), I(1))) {
                glPointSizePointerOES(U(0), I(1), binding
                    ? reinterpret_cast<const GLvoid *>(
                        static_cast<uintptr_t>(U(2)))
                    : nullptr);
                return 0;
            }
            if(!binding) {
                ClientArrayDescriptor descriptor;
                descriptor.kind = ClientArrayKind::PointSize;
                descriptor.size = 1;
                descriptor.type = U(0);
                descriptor.stride = I(1);
                descriptor.guestPointer = U(2);
                descriptor.valid = true;
                RememberClientPointer(&descriptor,
                    ClientArrayKind::PointSize);
                glPointSizePointerOES(U(0), I(1), nullptr);
                return 0;
            }
            RememberClientPointer(nullptr, ClientArrayKind::PointSize);
            glPointSizePointerOES(U(0), I(1),
                reinterpret_cast<const GLvoid *>(
                    static_cast<uintptr_t>(U(2))));
            return 0;
        }
        case LC32OpenGLESOpDiscardFramebufferEXT: {
            REQUIRE(3);
            if(!DiscardFramebufferEnabled()) return 0;
            size_t count;
            if(!ReadCount(I(1), 1, count)) return 0;
            std::vector<GLenum> attachments;
            if(!ReadGuestArray(U(2), count, attachments)) return 0;
            glDiscardFramebufferEXT(U(0), I(1), attachments.data());
            return 0;
        }
        case LC32OpenGLESOpColorPointer:
        case LC32OpenGLESOpTexCoordPointer:
        case LC32OpenGLESOpVertexPointer: {
            REQUIRE(4);
            GLint binding = 0;
            glGetIntegerv(GL_ARRAY_BUFFER_BINDING, &binding);
            ClientArrayKind kind = opcode == LC32OpenGLESOpColorPointer
                ? ClientArrayKind::Color
                : opcode == LC32OpenGLESOpTexCoordPointer
                    ? ClientArrayKind::TexCoord : ClientArrayKind::Vertex;
            if(!ClientMemoryPointerAllowed(binding, U(3))) {
                SetBridgeError(GL_INVALID_OPERATION);
                return 0;
            }
            if(!FixedClientDescriptorValid(kind, I(0), U(1), I(2))) {
                const GLvoid *pointer = binding
                    ? reinterpret_cast<const GLvoid *>(
                        static_cast<uintptr_t>(U(3)))
                    : nullptr;
                if(kind == ClientArrayKind::Color)
                    glColorPointer(I(0), U(1), I(2), pointer);
                else if(kind == ClientArrayKind::TexCoord)
                    glTexCoordPointer(I(0), U(1), I(2), pointer);
                else
                    glVertexPointer(I(0), U(1), I(2), pointer);
                return 0;
            }
            if(!binding) {
                ClientArrayDescriptor descriptor;
                descriptor.kind = kind;
                descriptor.size = I(0);
                descriptor.type = U(1);
                descriptor.stride = I(2);
                descriptor.guestPointer = U(3);
                descriptor.valid = true;
                RememberClientPointer(&descriptor, kind);
                if(kind == ClientArrayKind::Color)
                    glColorPointer(I(0), U(1), I(2), nullptr);
                else if(kind == ClientArrayKind::TexCoord)
                    glTexCoordPointer(I(0), U(1), I(2), nullptr);
                else
                    glVertexPointer(I(0), U(1), I(2), nullptr);
                return 0;
            }
            RememberClientPointer(nullptr, kind);
            const GLvoid *pointer = reinterpret_cast<const GLvoid *>(
                static_cast<uintptr_t>(U(3)));
            if(kind == ClientArrayKind::Color)
                glColorPointer(I(0), U(1), I(2), pointer);
            else if(kind == ClientArrayKind::TexCoord)
                glTexCoordPointer(I(0), U(1), I(2), pointer);
            else
                glVertexPointer(I(0), U(1), I(2), pointer);
            return 0;
        }
        default:
            SetBridgeError(GL_INVALID_OPERATION);
            return 0;
    }

#undef REQUIRE
#undef U
#undef Q
#undef I
#undef F
}

namespace {

NSString *GLKLookupCaseInsensitiveEntry(NSString *directoryPath,
                                        NSString *targetName) {
    if(!directoryPath.length || !targetName.length) return nil;
    DIR *dir = opendir(directoryPath.fileSystemRepresentation);
    if(!dir) return nil;
    const char *targetUTF8 = targetName.UTF8String;
    NSString *matched = nil;
    while(struct dirent *entry = readdir(dir)) {
        if(entry->d_name[0] == '\0') continue;
        if(strcasecmp(entry->d_name, targetUTF8) == 0) {
            matched = [NSString stringWithUTF8String:entry->d_name];
            break;
        }
    }
    closedir(dir);
    return matched;
}

NSString *GLKResolveCaseInsensitivePath(NSString *path) {
    if(!path.length) return nil;
    if(access(path.fileSystemRepresentation, F_OK) == 0) return path;
    NSString *parent = [path stringByDeletingLastPathComponent];
    NSString *last = [path lastPathComponent];
    if(!parent.length || !last.length || [parent isEqualToString:path]) {
        return nil;
    }
    NSString *resolvedParent = parent;
    if(access(parent.fileSystemRepresentation, F_OK) != 0) {
        resolvedParent = GLKResolveCaseInsensitivePath(parent);
        if(!resolvedParent) return nil;
    }
    NSString *matched = GLKLookupCaseInsensitiveEntry(resolvedParent, last);
    return matched
        ? [resolvedParent stringByAppendingPathComponent:matched]
        : nil;
}

NSString *GLKTranslateGuestPath(NSString *path) {
    if(!path.length) return path;
    NSString *translated = path;
    if(sharedHandle.fs) {
        const char *raw = path.fileSystemRepresentation;
        if(raw && raw[0] == '/') {
            char buffer[PATH_MAX] = {};
            if(sharedHandle.fs->pathGuestToHost(raw, buffer) &&
               buffer[0] == '/' && strcmp(raw, buffer) != 0) {
                translated = [NSString stringWithUTF8String:buffer];
            } else {
                std::string candidate;
                const char *alt = nullptr;
                if(strncmp(raw, "/var/", 5) == 0) {
                    candidate = std::string("/private") + raw;
                    alt = candidate.c_str();
                } else if(strncmp(raw, "/private/var/", 13) == 0) {
                    candidate = raw + 8;
                    alt = candidate.c_str();
                }
                if(alt && sharedHandle.fs->pathGuestToHost(alt, buffer) &&
                   buffer[0] == '/' && strcmp(alt, buffer) != 0) {
                    translated = [NSString stringWithUTF8String:buffer];
                } else if(alt && access(raw, F_OK) != 0 &&
                          access(alt, F_OK) == 0) {
                    translated = [NSString stringWithUTF8String:alt];
                }
            }
        }
    }
    NSString *resolved = GLKResolveCaseInsensitivePath(translated);
    return resolved ?: translated;
}

void ReleaseDecodedPvrtcVector(void *info, const void *, size_t) {
    delete static_cast<std::vector<uint8_t> *>(info);
}

bool TryParsePvrtc1Header(const uint8_t *bytes, size_t size,
                          GLsizei &widthOut, GLsizei &heightOut,
                          bool &is2bppOut, bool &hasAlphaOut,
                          const uint8_t *&pixelDataOut,
                          size_t &pixelBytesOut) {
    if(!bytes || size < 52) return false;
    // PVRv3 magic at offset 0: 0x03525650 ("PVR\x03" LE)
    const uint32_t v3Magic = ReadLE32(bytes);
    if(v3Magic == 0x03525650u) {
        const uint32_t fmtLo = ReadLE32(bytes + 8);
        const uint32_t fmtHi = ReadLE32(bytes + 12);
        if(fmtHi != 0) return false;
        switch(fmtLo) {
            case 0: is2bppOut = true; hasAlphaOut = false; break;
            case 1: is2bppOut = true; hasAlphaOut = true; break;
            case 2: is2bppOut = false; hasAlphaOut = false; break;
            case 3: is2bppOut = false; hasAlphaOut = true; break;
            default: return false;
        }
        const uint32_t height = ReadLE32(bytes + 24);
        const uint32_t width = ReadLE32(bytes + 28);
        const uint32_t metaSize = ReadLE32(bytes + 48);
        if(!width || !height || width > 16384u || height > 16384u) {
            return false;
        }
        if(metaSize > size - 52u) return false;
        const size_t offset = 52u + metaSize;
        widthOut = static_cast<GLsizei>(width);
        heightOut = static_cast<GLsizei>(height);
        pixelDataOut = bytes + offset;
        pixelBytesOut = size - offset;
        return true;
    }
    // PVRv2 magic at offset 44: "PVR!" (0x21525650 LE)
    const uint32_t v2HeaderLen = ReadLE32(bytes);
    const uint32_t v2Magic = ReadLE32(bytes + 44);
    if(v2Magic == 0x21525650u && v2HeaderLen >= 52u && v2HeaderLen <= size) {
        const uint32_t height = ReadLE32(bytes + 4);
        const uint32_t width = ReadLE32(bytes + 8);
        const uint32_t flags = ReadLE32(bytes + 16);
        const uint32_t bitmaskAlpha = ReadLE32(bytes + 36);
        const uint32_t pixelFormat = flags & 0xFFu;
        if(pixelFormat == 24u) {
            is2bppOut = true;
        } else if(pixelFormat == 25u) {
            is2bppOut = false;
        } else {
            return false;
        }
        if(!width || !height || width > 16384u || height > 16384u) {
            return false;
        }
        widthOut = static_cast<GLsizei>(width);
        heightOut = static_cast<GLsizei>(height);
        hasAlphaOut = (bitmaskAlpha != 0);
        pixelDataOut = bytes + v2HeaderLen;
        pixelBytesOut = size - v2HeaderLen;
        return true;
    }
    return false;
}

CGImageRef CreateCGImageFromPvrtcData(NSData *data) {
    if(!data || data.length < 52) return nullptr;
    GLsizei width = 0;
    GLsizei height = 0;
    bool is2bpp = false;
    bool hasAlpha = false;
    const uint8_t *pixels = nullptr;
    size_t pixelBytes = 0;
    if(!TryParsePvrtc1Header(static_cast<const uint8_t *>(data.bytes),
            data.length, width, height, is2bpp, hasAlpha,
            pixels, pixelBytes)) {
        return nullptr;
    }
    auto *rgba = new (std::nothrow) std::vector<uint8_t>();
    if(!rgba) return nullptr;
    if(!DecodePvrtc1ToRGBA8(pixels, pixelBytes, width, height,
            is2bpp, hasAlpha, *rgba) || rgba->empty()) {
        delete rgba;
        return nullptr;
    }
    const size_t byteCount = rgba->size();
    const size_t bytesPerRow = static_cast<size_t>(width) * 4u;
    CGDataProviderRef provider = CGDataProviderCreateWithData(
        rgba, rgba->data(), byteCount, ReleaseDecodedPvrtcVector);
    if(!provider) {
        delete rgba;
        return nullptr;
    }
    CGColorSpaceRef colorSpace = CGColorSpaceCreateDeviceRGB();
    const CGBitmapInfo bitmapInfo = static_cast<CGBitmapInfo>(
        (hasAlpha ? kCGImageAlphaLast : kCGImageAlphaNoneSkipLast) |
        kCGBitmapByteOrderDefault);
    CGImageRef image = colorSpace
        ? CGImageCreate(static_cast<size_t>(width),
                        static_cast<size_t>(height),
                        8, 32, bytesPerRow, colorSpace, bitmapInfo,
                        provider, nullptr, false, kCGRenderingIntentDefault)
        : nullptr;
    if(colorSpace) CGColorSpaceRelease(colorSpace);
    CGDataProviderRelease(provider);
    return image;
}

id InvokeGLKTextureWithCGImage(id target, CGImageRef image,
                               NSDictionary *options, NSError **outError) {
    SEL cgSel = sel_registerName("textureWithCGImage:options:error:");
    using CGImageIMP = id (*)(id, SEL, CGImageRef, NSDictionary *, NSError **);
    if([target respondsToSelector:cgSel]) {
        return ((CGImageIMP)LC32NativeHostMethod(target, cgSel))(
            target, cgSel, image, options, outError);
    }
    Class cls = object_isClass(target) ? (Class)target : object_getClass(target);
    if(cls && !object_isClass(target)) cls = [target class];
    if(cls && [cls respondsToSelector:cgSel]) {
        return ((CGImageIMP)LC32NativeHostMethod(cls, cgSel))(
            cls, cgSel, image, options, outError);
    }
    return nil;
}

id GLKTextureWithContentsOfDataHook(id self, SEL _cmd, NSData *data,
                                    NSDictionary *options, NSError **outError) {
    if(data && !ContextSupportsPVRTC()) {
        CGImageRef decoded = CreateCGImageFromPvrtcData(data);
        if(decoded) {
            id result = InvokeGLKTextureWithCGImage(
                self, decoded, options, outError);
            CGImageRelease(decoded);
            return result;
        }
    }
    using DataIMP = id (*)(id, SEL, NSData *, NSDictionary *, NSError **);
    return ((DataIMP)LC32NativeHostMethod(self, _cmd))(
        self, _cmd, data, options, outError);
}

id GLKTextureWithContentsOfFileHook(id self, SEL _cmd, NSString *path,
                                    NSDictionary *options, NSError **outError) {
    NSString *resolved = GLKTranslateGuestPath(path);
    if(resolved.length && !ContextSupportsPVRTC()) {
        NSData *fileData = [NSData dataWithContentsOfFile:resolved];
        if(fileData) {
            CGImageRef decoded = CreateCGImageFromPvrtcData(fileData);
            if(decoded) {
                id result = InvokeGLKTextureWithCGImage(
                    self, decoded, options, outError);
                CGImageRelease(decoded);
                return result;
            }
        }
    }
    using FileIMP = id (*)(id, SEL, NSString *, NSDictionary *, NSError **);
    return ((FileIMP)LC32NativeHostMethod(self, _cmd))(
        self, _cmd, resolved, options, outError);
}

id GLKCubeMapWithContentsOfFileHook(id self, SEL _cmd, NSString *path,
                                    NSDictionary *options, NSError **outError) {
    NSString *resolved = GLKTranslateGuestPath(path);
    using FileIMP = id (*)(id, SEL, NSString *, NSDictionary *, NSError **);
    return ((FileIMP)LC32NativeHostMethod(self, _cmd))(
        self, _cmd, resolved, options, outError);
}

} // namespace

@interface LC32GLKTextureLoaderHooks : NSObject
@end

@implementation LC32GLKTextureLoaderHooks
+ (void)load {
    (void)dlopen("/System/Library/Frameworks/GLKit.framework/GLKit", RTLD_LAZY);
    Class glkClass = NSClassFromString(@"GLKTextureLoader");
    if(!glkClass) return;
    struct HookSpec {
        const char *origName;
        const char *replName;
        IMP imp;
        const char *types;
    };
    const HookSpec specs[] = {
        {"textureWithContentsOfFile:options:error:",
         "lc32_textureWithContentsOfFile:options:error:",
         reinterpret_cast<IMP>(GLKTextureWithContentsOfFileHook), "@@:@@^@"},
        {"textureWithContentsOfData:options:error:",
         "lc32_textureWithContentsOfData:options:error:",
         reinterpret_cast<IMP>(GLKTextureWithContentsOfDataHook), "@@:@@^@"},
        {"cubeMapWithContentsOfFile:options:error:",
         "lc32_cubeMapWithContentsOfFile:options:error:",
         reinterpret_cast<IMP>(GLKCubeMapWithContentsOfFileHook), "@@:@@^@"},
    };
    Class metaClass = object_getClass(glkClass);
    for(const HookSpec &spec : specs) {
        SEL orig = sel_registerName(spec.origName);
        SEL repl = sel_registerName(spec.replName);
        if(metaClass && class_getInstanceMethod(metaClass, orig)) {
            class_addMethod(metaClass, repl, spec.imp, spec.types);
            LC32RegisterHostSelectorHook(metaClass, orig, {repl, nullptr});
        }
        if(class_getInstanceMethod(glkClass, orig)) {
            class_addMethod(glkClass, repl, spec.imp, spec.types);
            LC32RegisterHostSelectorHook(glkClass, orig, {repl, nullptr});
        }
    }
}
@end

#pragma clang diagnostic pop

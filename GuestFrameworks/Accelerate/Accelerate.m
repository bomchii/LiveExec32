#import <Accelerate/Accelerate.h>
#import <LC32/LC32.h>
#include "LC32AccelerateBridge.h"
#include <limits.h>
#include <math.h>
#include <pthread.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#ifndef M_PI
#define M_PI 3.14159265358979323846
#endif

static pthread_once_t dispatcherOnce = PTHREAD_ONCE_INIT;
static uint64_t dispatcher;
static uint64_t fft2dZriptDispatcher;
static uint64_t fft2dZiptDispatcher;

static void ResolveDispatcher(void) {
    dispatcher = LC32Dlsym("LC32_Accelerate_Dispatch", YES);
    fft2dZriptDispatcher = LC32Dlsym("LC32_Accelerate_FFT2D_ZRIPT", YES);
    fft2dZiptDispatcher = LC32Dlsym("LC32_Accelerate_FFT2D_ZIPT", YES);
}

static void Dispatch(LC32AccelerateOpcode operation,
        const float *a, vDSP_Stride strideA,
        const float *b, vDSP_Stride strideB,
        float *output, vDSP_Stride strideOutput,
        const float *scalar, vDSP_Length count) {
    pthread_once(&dispatcherOnce, ResolveDispatcher);
    const LC32AccelerateCall call = {
        .version = LC32AccelerateABIVersion,
        .a = (uint32_t)(uintptr_t)a,
        .b = (uint32_t)(uintptr_t)b,
        .output = (uint32_t)(uintptr_t)output,
        .scalar = (uint32_t)(uintptr_t)scalar,
        .strideA = strideA, .strideB = strideB,
        .strideOutput = strideOutput, .count = count,
    };
    if(!dispatcher || !LC32InvokeHostCRet32(dispatcher,
            (uint32_t)operation, (uint32_t)(uintptr_t)&call)) {
        CRSetCrashLogMessage("Accelerate vDSP bridge: invalid request or inaccessible guest vector");
    }
}

// Keep the public positional order: vsub and vdiv take B before A.
#define VECTOR_PAIR(name, operation) \
    void name(const float *a, vDSP_Stride strideA, \
              const float *b, vDSP_Stride strideB, \
              float *output, vDSP_Stride strideOutput, vDSP_Length count) { \
        Dispatch(operation, a, strideA, b, strideB, output, strideOutput, NULL, count); \
    }
VECTOR_PAIR(vDSP_vmul, LC32AccelerateVMul)
VECTOR_PAIR(vDSP_vadd, LC32AccelerateVAdd)
VECTOR_PAIR(vDSP_vsub, LC32AccelerateVSub)
VECTOR_PAIR(vDSP_vdiv, LC32AccelerateVDiv)
VECTOR_PAIR(vDSP_vdist, LC32AccelerateVDist)

#define VECTOR_SCALAR(name, operation) \
    void name(const float *a, vDSP_Stride strideA, const float *scalar, \
              float *output, vDSP_Stride strideOutput, vDSP_Length count) { \
        Dispatch(operation, a, strideA, NULL, 0, output, strideOutput, scalar, count); \
    }
VECTOR_SCALAR(vDSP_vsmul, LC32AccelerateVSMul)
VECTOR_SCALAR(vDSP_vsdiv, LC32AccelerateVSDiv)

void vDSP_vintb(const float *a, vDSP_Stride strideA,
        const float *b, vDSP_Stride strideB, const float *scalar,
        float *output, vDSP_Stride strideOutput, vDSP_Length count) {
    Dispatch(LC32AccelerateVIntB, a, strideA, b, strideB,
        output, strideOutput, scalar, count);
}

void vDSP_dotpr(const float *a, vDSP_Stride strideA,
        const float *b, vDSP_Stride strideB, float *output, vDSP_Length count) {
    Dispatch(LC32AccelerateDotPr, a, strideA, b, strideB, output, 0, NULL, count);
}

void vDSP_svesq(const float *a, vDSP_Stride strideA, float *output, vDSP_Length count) {
    Dispatch(LC32AccelerateSVESq, a, strideA, NULL, 0, output, 0, NULL, count);
}

/* ==========================================================================
 * Pure guest C implementations: vDSP vector & matrix (single + double)
 * ========================================================================== */

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

void vDSP_vclr(float *__C, vDSP_Stride __IC, vDSP_Length __N) {
    if(!__C) return;
    for(vDSP_Length i = 0; i < __N; ++i) {
        __C[(vDSP_Stride)i * __IC] = 0.0f;
    }
}

void vDSP_vfill(const float *__A, float *__C, vDSP_Stride __IC, vDSP_Length __N) {
    if(!__A || !__C) return;
    const float value = *__A;
    for(vDSP_Length i = 0; i < __N; ++i) {
        __C[(vDSP_Stride)i * __IC] = value;
    }
}

void vDSP_vsadd(const float *__A, vDSP_Stride __IA, const float *__B,
        float *__C, vDSP_Stride __IC, vDSP_Length __N) {
    if(!__A || !__B || !__C) return;
    const float b = *__B;
    for(vDSP_Length i = 0; i < __N; ++i) {
        __C[(vDSP_Stride)i * __IC] = __A[(vDSP_Stride)i * __IA] + b;
    }
}

void vDSP_vma(const float *__A, vDSP_Stride __IA,
        const float *__B, vDSP_Stride __IB,
        const float *__C, vDSP_Stride __IC,
        float *__D, vDSP_Stride __ID, vDSP_Length __N) {
    if(!__A || !__B || !__C || !__D) return;
    for(vDSP_Length i = 0; i < __N; ++i) {
        __D[(vDSP_Stride)i * __ID] =
            __A[(vDSP_Stride)i * __IA] * __B[(vDSP_Stride)i * __IB] +
            __C[(vDSP_Stride)i * __IC];
    }
}

void vDSP_vsma(const float *__A, vDSP_Stride __IA, const float *__B,
        const float *__C, vDSP_Stride __IC,
        float *__D, vDSP_Stride __ID, vDSP_Length __N) {
    if(!__A || !__B || !__C || !__D) return;
    const float b = *__B;
    for(vDSP_Length i = 0; i < __N; ++i) {
        __D[(vDSP_Stride)i * __ID] =
            __A[(vDSP_Stride)i * __IA] * b + __C[(vDSP_Stride)i * __IC];
    }
}

void vDSP_vclip(const float *__A, vDSP_Stride __IA,
        const float *__B, const float *__C,
        float *__D, vDSP_Stride __ID, vDSP_Length __N) {
    if(!__A || !__B || !__C || !__D) return;
    const float lo = *__B;
    const float hi = *__C;
    for(vDSP_Length i = 0; i < __N; ++i) {
        float v = __A[(vDSP_Stride)i * __IA];
        if(v < lo) v = lo;
        else if(v > hi) v = hi;
        __D[(vDSP_Stride)i * __ID] = v;
    }
}

void vDSP_vabs(const float *__A, vDSP_Stride __IA,
        float *__C, vDSP_Stride __IC, vDSP_Length __N) {
    if(!__A || !__C) return;
    for(vDSP_Length i = 0; i < __N; ++i) {
        __C[(vDSP_Stride)i * __IC] = fabsf(__A[(vDSP_Stride)i * __IA]);
    }
}

void vDSP_maxv(const float *__A, vDSP_Stride __IA,
        float *__C, vDSP_Length __N) {
    if(!__C) return;
    if(!__A || __N == 0) {
        *__C = -INFINITY;
        return;
    }
    float best = __A[0];
    for(vDSP_Length i = 1; i < __N; ++i) {
        const float v = __A[(vDSP_Stride)i * __IA];
        if(v > best) best = v;
    }
    *__C = best;
}

void vDSP_minv(const float *__A, vDSP_Stride __IA,
        float *__C, vDSP_Length __N) {
    if(!__C) return;
    if(!__A || __N == 0) {
        *__C = INFINITY;
        return;
    }
    float best = __A[0];
    for(vDSP_Length i = 1; i < __N; ++i) {
        const float v = __A[(vDSP_Stride)i * __IA];
        if(v < best) best = v;
    }
    *__C = best;
}

void vDSP_sve(const float *__A, vDSP_Stride __IA,
        float *__C, vDSP_Length __N) {
    if(!__C) return;
    double sum = 0.0;
    if(__A) {
        for(vDSP_Length i = 0; i < __N; ++i) {
            sum += (double)__A[(vDSP_Stride)i * __IA];
        }
    }
    *__C = (float)sum;
}

void vDSP_meanv(const float *__A, vDSP_Stride __IA,
        float *__C, vDSP_Length __N) {
    if(!__C) return;
    if(!__A || __N == 0) {
        *__C = 0.0f;
        return;
    }
    double sum = 0.0;
    for(vDSP_Length i = 0; i < __N; ++i) {
        sum += (double)__A[(vDSP_Stride)i * __IA];
    }
    *__C = (float)(sum / (double)__N);
}

void vDSP_rmsqv(const float *__A, vDSP_Stride __IA,
        float *__C, vDSP_Length __N) {
    if(!__C) return;
    if(!__A || __N == 0) {
        *__C = 0.0f;
        return;
    }
    double sum = 0.0;
    for(vDSP_Length i = 0; i < __N; ++i) {
        const double v = (double)__A[(vDSP_Stride)i * __IA];
        sum += v * v;
    }
    *__C = (float)sqrt(sum / (double)__N);
}

static short LC32ClampFloatToInt16(double value) {
    if(isnan(value)) return 0;
    if(value >= (double)INT16_MAX) return INT16_MAX;
    if(value <= (double)INT16_MIN) return INT16_MIN;
    return (short)value;
}

static int LC32ClampFloatToInt32(double value) {
    if(isnan(value)) return 0;
    if(value >= (double)INT32_MAX) return INT32_MAX;
    if(value <= (double)INT32_MIN) return INT32_MIN;
    return (int)value;
}

void vDSP_vflt16(const short *__A, vDSP_Stride __IA,
        float *__C, vDSP_Stride __IC, vDSP_Length __N) {
    if(!__A || !__C) return;
    for(vDSP_Length i = 0; i < __N; ++i) {
        __C[(vDSP_Stride)i * __IC] = (float)__A[(vDSP_Stride)i * __IA];
    }
}

void vDSP_vfix16(const float *__A, vDSP_Stride __IA,
        short *__C, vDSP_Stride __IC, vDSP_Length __N) {
    if(!__A || !__C) return;
    for(vDSP_Length i = 0; i < __N; ++i) {
        __C[(vDSP_Stride)i * __IC] =
            LC32ClampFloatToInt16(trunc((double)__A[(vDSP_Stride)i * __IA]));
    }
}

void vDSP_vfixr16(const float *__A, vDSP_Stride __IA,
        short *__C, vDSP_Stride __IC, vDSP_Length __N) {
    if(!__A || !__C) return;
    for(vDSP_Length i = 0; i < __N; ++i) {
        __C[(vDSP_Stride)i * __IC] =
            LC32ClampFloatToInt16(rint((double)__A[(vDSP_Stride)i * __IA]));
    }
}

void vDSP_vflt32(const int *__A, vDSP_Stride __IA,
        float *__C, vDSP_Stride __IC, vDSP_Length __N) {
    if(!__A || !__C) return;
    for(vDSP_Length i = 0; i < __N; ++i) {
        __C[(vDSP_Stride)i * __IC] = (float)__A[(vDSP_Stride)i * __IA];
    }
}

void vDSP_vfix32(const float *__A, vDSP_Stride __IA,
        int *__C, vDSP_Stride __IC, vDSP_Length __N) {
    if(!__A || !__C) return;
    for(vDSP_Length i = 0; i < __N; ++i) {
        __C[(vDSP_Stride)i * __IC] =
            LC32ClampFloatToInt32(trunc((double)__A[(vDSP_Stride)i * __IA]));
    }
}

void vDSP_hann_window(float *__C, vDSP_Length __N, int __Flag) {
    if(!__C || __N == 0) return;
    const vDSP_Length count = (__Flag & vDSP_HALF_WINDOW)
        ? ((__N + 1) / 2) : __N;
    const double weight = (__Flag & vDSP_HANN_NORM)
        ? sqrt(2.0 / 3.0) : 0.5;
    const double scale = (2.0 * M_PI) / (double)__N;
    for(vDSP_Length i = 0; i < count; ++i) {
        __C[i] = (float)(weight * (1.0 - cos(scale * (double)i)));
    }
}

void vDSP_hamm_window(float *__C, vDSP_Length __N, int __Flag) {
    if(!__C || __N == 0) return;
    const vDSP_Length count = (__Flag & vDSP_HALF_WINDOW)
        ? ((__N + 1) / 2) : __N;
    const double scale = (2.0 * M_PI) / (double)__N;
    for(vDSP_Length i = 0; i < count; ++i) {
        __C[i] = (float)(0.54 - 0.46 * cos(scale * (double)i));
    }
}

void vDSP_blkman_window(float *__C, vDSP_Length __N, int __Flag) {
    if(!__C || __N == 0) return;
    const vDSP_Length count = (__Flag & vDSP_HALF_WINDOW)
        ? ((__N + 1) / 2) : __N;
    const double scale = (2.0 * M_PI) / (double)__N;
    for(vDSP_Length i = 0; i < count; ++i) {
        const double angle = scale * (double)i;
        __C[i] = (float)(0.42 - 0.5 * cos(angle) + 0.08 * cos(2.0 * angle));
    }
}

void vDSP_zvmags(const DSPSplitComplex *__A, vDSP_Stride __IA,
        float *__C, vDSP_Stride __IC, vDSP_Length __N) {
    if(!__A || !__A->realp || !__A->imagp || !__C) return;
    for(vDSP_Length i = 0; i < __N; ++i) {
        const float re = __A->realp[(vDSP_Stride)i * __IA];
        const float im = __A->imagp[(vDSP_Stride)i * __IA];
        __C[(vDSP_Stride)i * __IC] = re * re + im * im;
    }
}

void vDSP_vdbcon(const float *__A, vDSP_Stride __IA, const float *__B,
        float *__C, vDSP_Stride __IC, vDSP_Length __N, unsigned int __F) {
    if(!__A || !__B || !__C) return;
    const double alpha = (__F == 0) ? 10.0 : 20.0;
    const double ref = (double)*__B;
    for(vDSP_Length i = 0; i < __N; ++i) {
        const double ratio = (double)__A[(vDSP_Stride)i * __IA] / ref;
        __C[(vDSP_Stride)i * __IC] = (float)(alpha * log10(ratio));
    }
}

void vDSP_vneg(const float *__A, vDSP_Stride __IA,
        float *__C, vDSP_Stride __IC, vDSP_Length __N) {
    if(!__A || !__C) return;
    for(vDSP_Length i = 0; i < __N; ++i) {
        __C[(vDSP_Stride)i * __IC] = -__A[(vDSP_Stride)i * __IA];
    }
}

void vDSP_vsq(const float *__A, vDSP_Stride __IA,
        float *__C, vDSP_Stride __IC, vDSP_Length __N) {
    if(!__A || !__C) return;
    for(vDSP_Length i = 0; i < __N; ++i) {
        const float v = __A[(vDSP_Stride)i * __IA];
        __C[(vDSP_Stride)i * __IC] = v * v;
    }
}

void vDSP_vssq(const float *__A, vDSP_Stride __IA,
        float *__C, vDSP_Stride __IC, vDSP_Length __N) {
    if(!__A || !__C) return;
    for(vDSP_Length i = 0; i < __N; ++i) {
        const float v = __A[(vDSP_Stride)i * __IA];
        __C[(vDSP_Stride)i * __IC] = v * fabsf(v);
    }
}

void vDSP_zvabs(const DSPSplitComplex *__A, vDSP_Stride __IA,
        float *__C, vDSP_Stride __IC, vDSP_Length __N) {
    if(!__A || !__A->realp || !__A->imagp || !__C) return;
    for(vDSP_Length i = 0; i < __N; ++i) {
        const float re = __A->realp[(vDSP_Stride)i * __IA];
        const float im = __A->imagp[(vDSP_Stride)i * __IA];
        __C[(vDSP_Stride)i * __IC] = hypotf(re, im);
    }
}

void vDSP_vrampmul(const float *__I, vDSP_Stride __IS,
        float *__Start, const float *__Step,
        float *__O, vDSP_Stride __OS, vDSP_Length __N) {
    if(!__I || !__Start || !__Step || !__O) return;
    double cur = (double)*__Start;
    const double step = (double)*__Step;
    for(vDSP_Length i = 0; i < __N; ++i) {
        __O[(vDSP_Stride)i * __OS] =
            __I[(vDSP_Stride)i * __IS] * (float)cur;
        cur += step;
    }
    *__Start = (float)cur;
}

void vDSP_vrampmulD(const double *__I, vDSP_Stride __IS,
        double *__Start, const double *__Step,
        double *__O, vDSP_Stride __OS, vDSP_Length __N) {
    if(!__I || !__Start || !__Step || !__O) return;
    double cur = *__Start;
    const double step = *__Step;
    for(vDSP_Length i = 0; i < __N; ++i) {
        __O[(vDSP_Stride)i * __OS] =
            __I[(vDSP_Stride)i * __IS] * cur;
        cur += step;
    }
    *__Start = cur;
}

void vDSP_vrvrs(float *__C, vDSP_Stride __IC, vDSP_Length __N) {
    if(!__C || __N < 2) return;
    const vDSP_Length half = __N / 2;
    for(vDSP_Length i = 0; i < half; ++i) {
        const vDSP_Stride left = (vDSP_Stride)i * __IC;
        const vDSP_Stride right = (vDSP_Stride)(__N - 1 - i) * __IC;
        const float tmp = __C[left];
        __C[left] = __C[right];
        __C[right] = tmp;
    }
}

void vDSP_vgen(const float *__A, const float *__B,
        float *__C, vDSP_Stride __IC, vDSP_Length __N) {
    if(!__A || !__B || !__C || __N == 0) return;
    const double start = (double)*__A;
    if(__N == 1) {
        __C[0] = (float)start;
        return;
    }
    const double step = ((double)*__B - start) / (double)(__N - 1);
    for(vDSP_Length i = 0; i < __N; ++i) {
        __C[(vDSP_Stride)i * __IC] = (float)(start + (double)i * step);
    }
}

void vDSP_vramp(const float *__A, const float *__B,
        float *__C, vDSP_Stride __IC, vDSP_Length __N) {
    if(!__A || !__B || !__C) return;
    const double start = (double)*__A;
    const double step = (double)*__B;
    for(vDSP_Length i = 0; i < __N; ++i) {
        __C[(vDSP_Stride)i * __IC] = (float)(start + (double)i * step);
    }
}

void vDSP_mmul(const float *__A, vDSP_Stride __IA,
        const float *__B, vDSP_Stride __IB,
        float *__C, vDSP_Stride __IC,
        vDSP_Length __M, vDSP_Length __N, vDSP_Length __P) {
    if(!__A || !__B || !__C || __M == 0 || __N == 0) return;
    for(vDSP_Length r = 0; r < __M; ++r) {
        for(vDSP_Length c = 0; c < __N; ++c) {
            double sum = 0.0;
            for(vDSP_Length k = 0; k < __P; ++k) {
                sum += (double)__A[(vDSP_Stride)(r * __P + k) * __IA] *
                       (double)__B[(vDSP_Stride)(k * __N + c) * __IB];
            }
            __C[(vDSP_Stride)(r * __N + c) * __IC] = (float)sum;
        }
    }
}

void vDSP_mtrans(const float *__A, vDSP_Stride __IA,
        float *__C, vDSP_Stride __IC,
        vDSP_Length __M, vDSP_Length __N) {
    if(!__A || !__C || __M == 0 || __N == 0) return;
    const vDSP_Length total = __M * __N;
    float *temp = NULL;
    const float *src = __A;
    vDSP_Stride srcStride = __IA;
    if(__A == __C) {
        temp = (float *)malloc(total * sizeof(float));
        if(!temp) return;
        for(vDSP_Length i = 0; i < total; ++i) {
            temp[i] = __A[(vDSP_Stride)i * __IA];
        }
        src = temp;
        srcStride = 1;
    }
    /* M = rows of C (cols of A), N = cols of C (rows of A). */
    for(vDSP_Length r = 0; r < __M; ++r) {
        for(vDSP_Length c = 0; c < __N; ++c) {
            __C[(vDSP_Stride)(r * __N + c) * __IC] =
                src[(vDSP_Stride)(c * __M + r) * srcStride];
        }
    }
    free(temp);
}

void vDSP_vaddD(const double *__A, vDSP_Stride __IA,
        const double *__B, vDSP_Stride __IB,
        double *__C, vDSP_Stride __IC, vDSP_Length __N) {
    if(!__A || !__B || !__C) return;
    for(vDSP_Length i = 0; i < __N; ++i) {
        __C[(vDSP_Stride)i * __IC] =
            __A[(vDSP_Stride)i * __IA] + __B[(vDSP_Stride)i * __IB];
    }
}

/* Public positional order: vDSP_vsubD(B, IB, A, IA, C, IC, N) => C = A - B. */
void vDSP_vsubD(const double *__B, vDSP_Stride __IB,
        const double *__A, vDSP_Stride __IA,
        double *__C, vDSP_Stride __IC, vDSP_Length __N) {
    if(!__A || !__B || !__C) return;
    for(vDSP_Length i = 0; i < __N; ++i) {
        __C[(vDSP_Stride)i * __IC] =
            __A[(vDSP_Stride)i * __IA] - __B[(vDSP_Stride)i * __IB];
    }
}

void vDSP_vmulD(const double *__A, vDSP_Stride __IA,
        const double *__B, vDSP_Stride __IB,
        double *__C, vDSP_Stride __IC, vDSP_Length __N) {
    if(!__A || !__B || !__C) return;
    for(vDSP_Length i = 0; i < __N; ++i) {
        __C[(vDSP_Stride)i * __IC] =
            __A[(vDSP_Stride)i * __IA] * __B[(vDSP_Stride)i * __IB];
    }
}

/* Public positional order: vDSP_vdivD(B, IB, A, IA, C, IC, N) => C = A / B. */
void vDSP_vdivD(const double *__B, vDSP_Stride __IB,
        const double *__A, vDSP_Stride __IA,
        double *__C, vDSP_Stride __IC, vDSP_Length __N) {
    if(!__A || !__B || !__C) return;
    for(vDSP_Length i = 0; i < __N; ++i) {
        __C[(vDSP_Stride)i * __IC] =
            __A[(vDSP_Stride)i * __IA] / __B[(vDSP_Stride)i * __IB];
    }
}

void vDSP_vsmulD(const double *__A, vDSP_Stride __IA, const double *__B,
        double *__C, vDSP_Stride __IC, vDSP_Length __N) {
    if(!__A || !__B || !__C) return;
    const double b = *__B;
    for(vDSP_Length i = 0; i < __N; ++i) {
        __C[(vDSP_Stride)i * __IC] = __A[(vDSP_Stride)i * __IA] * b;
    }
}

void vDSP_dotprD(const double *__A, vDSP_Stride __IA,
        const double *__B, vDSP_Stride __IB,
        double *__C, vDSP_Length __N) {
    if(!__C) return;
    double sum = 0.0;
    if(__A && __B) {
        for(vDSP_Length i = 0; i < __N; ++i) {
            sum += __A[(vDSP_Stride)i * __IA] * __B[(vDSP_Stride)i * __IB];
        }
    }
    *__C = sum;
}

void vDSP_vclrD(double *__C, vDSP_Stride __IC, vDSP_Length __N) {
    if(!__C) return;
    for(vDSP_Length i = 0; i < __N; ++i) {
        __C[(vDSP_Stride)i * __IC] = 0.0;
    }
}

void vDSP_vfillD(const double *__A, double *__C,
        vDSP_Stride __IC, vDSP_Length __N) {
    if(!__A || !__C) return;
    const double value = *__A;
    for(vDSP_Length i = 0; i < __N; ++i) {
        __C[(vDSP_Stride)i * __IC] = value;
    }
}

void vDSP_mmulD(const double *__A, vDSP_Stride __IA,
        const double *__B, vDSP_Stride __IB,
        double *__C, vDSP_Stride __IC,
        vDSP_Length __M, vDSP_Length __N, vDSP_Length __P) {
    if(!__A || !__B || !__C || __M == 0 || __N == 0) return;
    for(vDSP_Length r = 0; r < __M; ++r) {
        for(vDSP_Length c = 0; c < __N; ++c) {
            double sum = 0.0;
            for(vDSP_Length k = 0; k < __P; ++k) {
                sum += __A[(vDSP_Stride)(r * __P + k) * __IA] *
                       __B[(vDSP_Stride)(k * __N + c) * __IB];
            }
            __C[(vDSP_Stride)(r * __N + c) * __IC] = sum;
        }
    }
}

/* ==========================================================================
 * Pure guest C implementations: vDSP radix-2 FFT (Cooley-Tukey iterative)
 * ========================================================================== */

typedef struct {
    vDSP_Length log2n;
    FFTRadix radix;
    size_t halfCount;
    double *cosTable;
    double *sinTable;
} LC32FFTSetup;

FFTSetup vDSP_create_fftsetup(vDSP_Length __Log2n, FFTRadix __Radix) {
    if(__Log2n > 24) return NULL;
    LC32FFTSetup *setup = (LC32FFTSetup *)calloc(1, sizeof(LC32FFTSetup));
    if(!setup) return NULL;
    setup->log2n = __Log2n;
    setup->radix = __Radix;
    if(__Log2n >= 1) {
        const size_t n = (size_t)1 << __Log2n;
        const size_t half = n / 2;
        setup->cosTable = (double *)malloc(half * sizeof(double));
        setup->sinTable = (double *)malloc(half * sizeof(double));
        if(!setup->cosTable || !setup->sinTable) {
            free(setup->cosTable);
            free(setup->sinTable);
            free(setup);
            return NULL;
        }
        setup->halfCount = half;
        const double angleStep = (2.0 * M_PI) / (double)n;
        for(size_t k = 0; k < half; ++k) {
            const double angle = angleStep * (double)k;
            setup->cosTable[k] = cos(angle);
            setup->sinTable[k] = sin(angle);
        }
    }
    return (FFTSetup)setup;
}

void vDSP_destroy_fftsetup(FFTSetup __setup) {
    LC32FFTSetup *setup = (LC32FFTSetup *)__setup;
    if(!setup) return;
    free(setup->cosTable);
    free(setup->sinTable);
    free(setup);
}

static void LC32DispatchFFT2D(FFTSetup setup, const DSPSplitComplex *c,
        vDSP_Stride ic0, vDSP_Stride ic1,
        vDSP_Length log2n0, vDSP_Length log2n1,
        FFTDirection direction, int realPacked) {
    const LC32FFTSetup *guestSetup = (const LC32FFTSetup *)setup;
    if(!guestSetup || !c || !c->realp || !c->imagp) return;
    pthread_once(&dispatcherOnce, ResolveDispatcher);
    uint64_t target = realPacked ? fft2dZriptDispatcher : fft2dZiptDispatcher;
    const LC32AccelerateFFT2DCall call = {
        .version = LC32AccelerateABIVersion,
        .setupLog2n = (uint32_t)guestSetup->log2n,
        .setupRadix = (uint32_t)guestSetup->radix,
        .realp = (uint32_t)(uintptr_t)c->realp,
        .imagp = (uint32_t)(uintptr_t)c->imagp,
        .ic0 = (int32_t)ic0,
        .ic1 = (int32_t)ic1,
        .log2n0 = (uint32_t)log2n0,
        .log2n1 = (uint32_t)log2n1,
        .direction = (int32_t)direction,
    };
    if(!target || !LC32InvokeHostCRet32(target,
            (uint32_t)(uintptr_t)&call, 0)) {
        CRSetCrashLogMessage("Accelerate vDSP_fft2d bridge failed");
    }
}

static void LC32CopySplit2D(const DSPSplitComplex *src,
        vDSP_Stride srcIC0, vDSP_Stride srcIC1,
        const DSPSplitComplex *dst,
        vDSP_Stride dstIC0, vDSP_Stride dstIC1,
        size_t n0, size_t n1) {
    const vDSP_Stride sRowStride = srcIC1 ? srcIC1 : (srcIC0 * (vDSP_Stride)n0);
    const vDSP_Stride dRowStride = dstIC1 ? dstIC1 : (dstIC0 * (vDSP_Stride)n0);
    for(size_t row = 0; row < n1; ++row) {
        const vDSP_Stride sBase = (vDSP_Stride)row * sRowStride;
        const vDSP_Stride dBase = (vDSP_Stride)row * dRowStride;
        for(size_t col = 0; col < n0; ++col) {
            const vDSP_Stride si = sBase + (vDSP_Stride)col * srcIC0;
            const vDSP_Stride di = dBase + (vDSP_Stride)col * dstIC0;
            dst->realp[di] = src->realp[si];
            dst->imagp[di] = src->imagp[si];
        }
    }
}

void vDSP_fft2d_zript(FFTSetup setup, const DSPSplitComplex *c,
        vDSP_Stride ic0, vDSP_Stride ic1,
        const DSPSplitComplex *buffer __attribute__((unused)),
        vDSP_Length log2n0, vDSP_Length log2n1, FFTDirection direction) {
    LC32DispatchFFT2D(setup, c, ic0, ic1, log2n0, log2n1, direction, 1);
}

void vDSP_fft2d_zrip(FFTSetup setup, const DSPSplitComplex *c,
        vDSP_Stride ic0, vDSP_Stride ic1,
        vDSP_Length log2n0, vDSP_Length log2n1, FFTDirection direction) {
    LC32DispatchFFT2D(setup, c, ic0, ic1, log2n0, log2n1, direction, 1);
}

void vDSP_fft2d_zropt(FFTSetup setup, const DSPSplitComplex *a,
        vDSP_Stride ia0, vDSP_Stride ia1,
        const DSPSplitComplex *c, vDSP_Stride ic0, vDSP_Stride ic1,
        const DSPSplitComplex *buffer __attribute__((unused)),
        vDSP_Length log2n0, vDSP_Length log2n1, FFTDirection direction) {
    if(!a || !a->realp || !a->imagp || !c || !c->realp || !c->imagp ||
       log2n0 == 0 || log2n0 > 20 || log2n1 > 20) return;
    LC32CopySplit2D(a, ia0, ia1, c, ic0, ic1,
        (size_t)1 << (log2n0 - 1), (size_t)1 << log2n1);
    LC32DispatchFFT2D(setup, c, ic0, ic1, log2n0, log2n1, direction, 1);
}

void vDSP_fft2d_zrop(FFTSetup setup, const DSPSplitComplex *a,
        vDSP_Stride ia0, vDSP_Stride ia1,
        const DSPSplitComplex *c, vDSP_Stride ic0, vDSP_Stride ic1,
        vDSP_Length log2n0, vDSP_Length log2n1, FFTDirection direction) {
    vDSP_fft2d_zropt(setup, a, ia0, ia1, c, ic0, ic1, NULL,
        log2n0, log2n1, direction);
}

void vDSP_fft2d_zipt(FFTSetup setup, const DSPSplitComplex *c,
        vDSP_Stride ic0, vDSP_Stride ic1,
        const DSPSplitComplex *buffer __attribute__((unused)),
        vDSP_Length log2n0, vDSP_Length log2n1, FFTDirection direction) {
    LC32DispatchFFT2D(setup, c, ic0, ic1, log2n0, log2n1, direction, 0);
}

void vDSP_fft2d_zip(FFTSetup setup, const DSPSplitComplex *c,
        vDSP_Stride ic0, vDSP_Stride ic1,
        vDSP_Length log2n0, vDSP_Length log2n1, FFTDirection direction) {
    LC32DispatchFFT2D(setup, c, ic0, ic1, log2n0, log2n1, direction, 0);
}

void vDSP_fft2d_zopt(FFTSetup setup, const DSPSplitComplex *a,
        vDSP_Stride ia0, vDSP_Stride ia1,
        const DSPSplitComplex *c, vDSP_Stride ic0, vDSP_Stride ic1,
        const DSPSplitComplex *buffer __attribute__((unused)),
        vDSP_Length log2n0, vDSP_Length log2n1, FFTDirection direction) {
    if(!a || !a->realp || !a->imagp || !c || !c->realp || !c->imagp ||
       log2n0 > 20 || log2n1 > 20) return;
    LC32CopySplit2D(a, ia0, ia1, c, ic0, ic1,
        (size_t)1 << log2n0, (size_t)1 << log2n1);
    LC32DispatchFFT2D(setup, c, ic0, ic1, log2n0, log2n1, direction, 0);
}

void vDSP_fft2d_zop(FFTSetup setup, const DSPSplitComplex *a,
        vDSP_Stride ia0, vDSP_Stride ia1,
        const DSPSplitComplex *c, vDSP_Stride ic0, vDSP_Stride ic1,
        vDSP_Length log2n0, vDSP_Length log2n1, FFTDirection direction) {
    vDSP_fft2d_zopt(setup, a, ia0, ia1, c, ic0, ic1, NULL,
        log2n0, log2n1, direction);
}

void vDSP_ctoz(const DSPComplex *__C, vDSP_Stride __IC,
        const DSPSplitComplex *__Z, vDSP_Stride __IZ, vDSP_Length __N) {
    if(!__C || !__Z || !__Z->realp || !__Z->imagp) return;
    const float *raw = (const float *)__C;
    for(vDSP_Length i = 0; i < __N; ++i) {
        const vDSP_Stride idx = (vDSP_Stride)i * __IC;
        __Z->realp[(vDSP_Stride)i * __IZ] = raw[idx];
        __Z->imagp[(vDSP_Stride)i * __IZ] = raw[idx + 1];
    }
}

void vDSP_ztoc(const DSPSplitComplex *__Z, vDSP_Stride __IZ,
        DSPComplex *__C, vDSP_Stride __IC, vDSP_Length __N) {
    if(!__Z || !__Z->realp || !__Z->imagp || !__C) return;
    float *raw = (float *)__C;
    for(vDSP_Length i = 0; i < __N; ++i) {
        const vDSP_Stride idx = (vDSP_Stride)i * __IC;
        raw[idx] = __Z->realp[(vDSP_Stride)i * __IZ];
        raw[idx + 1] = __Z->imagp[(vDSP_Stride)i * __IZ];
    }
}

static void LC32FFTBitReverse(float *realp, float *imagp,
        vDSP_Stride stride, size_t n) {
    size_t j = 0;
    for(size_t i = 0; i < n; ++i) {
        if(i < j) {
            const vDSP_Stride si = (vDSP_Stride)i * stride;
            const vDSP_Stride sj = (vDSP_Stride)j * stride;
            const float tr = realp[si];
            const float ti = imagp[si];
            realp[si] = realp[sj];
            imagp[si] = imagp[sj];
            realp[sj] = tr;
            imagp[sj] = ti;
        }
        size_t bit = n >> 1;
        while(bit && (j & bit)) {
            j ^= bit;
            bit >>= 1;
        }
        j ^= bit;
    }
}

static void LC32ComplexFFT(const LC32FFTSetup *setup,
        float *realp, float *imagp, vDSP_Stride stride,
        vDSP_Length log2n, FFTDirection direction) {
    if(log2n == 0) return;
    const size_t n = (size_t)1 << log2n;
    const double dirSign = (direction == kFFTDirection_Forward) ? -1.0 : 1.0;
    const int useTable = setup && log2n <= setup->log2n && setup->cosTable && setup->sinTable;
    const size_t tableShift = useTable ? (size_t)(setup->log2n - log2n) : 0;

    LC32FFTBitReverse(realp, imagp, stride, n);

    for(size_t size = 2; size <= n; size <<= 1) {
        const size_t half = size >> 1;
        const size_t step = useTable ? ((n / size) << tableShift) : 0;
        const double angleStep = dirSign * (2.0 * M_PI) / (double)size;
        for(size_t start = 0; start < n; start += size) {
            for(size_t k = 0; k < half; ++k) {
                double wr, wi;
                if(useTable) {
                    const size_t idx = k * step;
                    wr = setup->cosTable[idx];
                    wi = dirSign * setup->sinTable[idx];
                } else {
                    const double angle = angleStep * (double)k;
                    wr = cos(angle);
                    wi = sin(angle);
                }
                const vDSP_Stride evenIdx = (vDSP_Stride)(start + k) * stride;
                const vDSP_Stride oddIdx = (vDSP_Stride)(start + k + half) * stride;
                const double er = (double)realp[evenIdx];
                const double ei = (double)imagp[evenIdx];
                const double or_ = (double)realp[oddIdx];
                const double oi = (double)imagp[oddIdx];
                const double tr = wr * or_ - wi * oi;
                const double ti = wr * oi + wi * or_;
                realp[evenIdx] = (float)(er + tr);
                imagp[evenIdx] = (float)(ei + ti);
                realp[oddIdx] = (float)(er - tr);
                imagp[oddIdx] = (float)(ei - ti);
            }
        }
    }
}

void vDSP_fft_zip(FFTSetup __Setup, const DSPSplitComplex *__C,
        vDSP_Stride __IC, vDSP_Length __Log2N, FFTDirection __Direction) {
    if(!__C || !__C->realp || !__C->imagp || __Log2N == 0 || __Log2N > 24) {
        return;
    }
    LC32ComplexFFT((const LC32FFTSetup *)__Setup,
        __C->realp, __C->imagp, __IC, __Log2N, __Direction);
}

void vDSP_fft_zrip(FFTSetup __Setup, const DSPSplitComplex *__C,
        vDSP_Stride __IC, vDSP_Length __Log2N, FFTDirection __Direction) {
    if(!__C || !__C->realp || !__C->imagp || __Log2N == 0 || __Log2N > 24) {
        return;
    }
    const LC32FFTSetup *setup = (const LC32FFTSetup *)__Setup;
    float *re = __C->realp;
    float *im = __C->imagp;
    if(__Log2N == 1) {
        const double r0 = (double)re[0];
        const double i0 = (double)im[0];
        if(__Direction == kFFTDirection_Forward) {
            re[0] = (float)(2.0 * (r0 + i0));
            im[0] = (float)(2.0 * (r0 - i0));
        } else {
            re[0] = (float)(r0 + i0);
            im[0] = (float)(r0 - i0);
        }
        return;
    }

    const size_t n = (size_t)1 << __Log2N;
    const size_t m = n >> 1;
    const double baseAngle = (2.0 * M_PI) / (double)n;
    const int useTable = setup && __Log2N <= setup->log2n && setup->cosTable && setup->sinTable;
    const size_t tableShift = useTable ? (size_t)(setup->log2n - __Log2N) : 0;

    if(__Direction == kFFTDirection_Forward) {
        LC32ComplexFFT(setup, re, im, __IC, __Log2N - 1, kFFTDirection_Forward);

        const double z0r = (double)re[0];
        const double z0i = (double)im[0];
        re[0] = (float)(2.0 * (z0r + z0i));
        im[0] = (float)(2.0 * (z0r - z0i));

        for(size_t k = 1; k <= m / 2; ++k) {
            const size_t mk = m - k;
            const vDSP_Stride ik = (vDSP_Stride)k * __IC;
            const vDSP_Stride imk = (vDSP_Stride)mk * __IC;
            const double zkr = (double)re[ik];
            const double zki = (double)im[ik];
            const double zmkr = (double)re[imk];
            const double zmki = (double)im[imk];

            const double gr = zkr + zmkr;
            const double gi = zki - zmki;
            const double hr = zki + zmki;
            const double hi = zmkr - zkr;

            double c, s;
            if(useTable) {
                const size_t idx = k << tableShift;
                c = setup->cosTable[idx];
                s = setup->sinTable[idx];
            } else {
                const double angle = baseAngle * (double)k;
                c = cos(angle);
                s = sin(angle);
            }

            const double wr = c * hr + s * hi;
            const double wi = c * hi - s * hr;
            re[ik] = (float)(gr + wr);
            im[ik] = (float)(gi + wi);
            if(mk != k) {
                re[imk] = (float)(gr - wr);
                im[imk] = (float)(-gi + wi);
            }
        }
    } else {
        const double x0 = (double)re[0];
        const double xm = (double)im[0];
        re[0] = (float)(x0 + xm);
        im[0] = (float)(x0 - xm);

        for(size_t k = 1; k <= m / 2; ++k) {
            const size_t mk = m - k;
            const vDSP_Stride ik = (vDSP_Stride)k * __IC;
            const vDSP_Stride imk = (vDSP_Stride)mk * __IC;
            const double xkr = (double)re[ik];
            const double xki = (double)im[ik];
            const double xmkr = (double)re[imk];
            const double xmki = (double)im[imk];

            const double gr = xkr + xmkr;
            const double gi = xki - xmki;
            const double tr = xkr - xmkr;
            const double ti = xki + xmki;

            double c, s;
            if(useTable) {
                const size_t idx = k << tableShift;
                c = setup->cosTable[idx];
                s = setup->sinTable[idx];
            } else {
                const double angle = baseAngle * (double)k;
                c = cos(angle);
                s = sin(angle);
            }

            const double hr = c * tr - s * ti;
            const double hi = c * ti + s * tr;
            re[ik] = (float)(gr - hi);
            im[ik] = (float)(gi + hr);
            if(mk != k) {
                re[imk] = (float)(gr + hi);
                im[imk] = (float)(-gi + hr);
            }
        }

        LC32ComplexFFT(setup, re, im, __IC, __Log2N - 1, kFFTDirection_Inverse);
    }
}

/* ==========================================================================
 * Pure guest C implementations: vForce
 * ========================================================================== */

#define LC32_VFORCE_UNARY_F(name, expr) \
    void name(float *y, const float *x, const int *n) { \
        if(!y || !x || !n || *n <= 0) return; \
        const int count = *n; \
        for(int i = 0; i < count; ++i) { \
            const float v = x[i]; \
            y[i] = (expr); \
        } \
    }

LC32_VFORCE_UNARY_F(vvsqrtf, sqrtf(v))
LC32_VFORCE_UNARY_F(vvrsqrtf, 1.0f / sqrtf(v))
LC32_VFORCE_UNARY_F(vvsinf, sinf(v))
LC32_VFORCE_UNARY_F(vvcosf, cosf(v))
LC32_VFORCE_UNARY_F(vvtanf, tanf(v))
LC32_VFORCE_UNARY_F(vvexpf, expf(v))
LC32_VFORCE_UNARY_F(vvlogf, logf(v))
LC32_VFORCE_UNARY_F(vvlog10f, log10f(v))
LC32_VFORCE_UNARY_F(vvfabsf, fabsf(v))
LC32_VFORCE_UNARY_F(vvceilf, ceilf(v))
LC32_VFORCE_UNARY_F(vvfloorf, floorf(v))
LC32_VFORCE_UNARY_F(vvrecf, 1.0f / v)

void vvsincosf(float *z, float *y, const float *x, const int *n) {
    if(!z || !y || !x || !n || *n <= 0) return;
    const int count = *n;
    for(int i = 0; i < count; ++i) {
        const float v = x[i];
        z[i] = sinf(v);
        y[i] = cosf(v);
    }
}

/* Public vForce order: z[i] = x[i] ^ y[i] (exponent y before base x). */
void vvpowf(float *z, const float *y, const float *x, const int *n) {
    if(!z || !y || !x || !n || *n <= 0) return;
    const int count = *n;
    for(int i = 0; i < count; ++i) {
        z[i] = powf(x[i], y[i]);
    }
}

#define LC32_VFORCE_UNARY_D(name, expr) \
    void name(double *y, const double *x, const int *n) { \
        if(!y || !x || !n || *n <= 0) return; \
        const int count = *n; \
        for(int i = 0; i < count; ++i) { \
            const double v = x[i]; \
            y[i] = (expr); \
        } \
    }

LC32_VFORCE_UNARY_D(vvsqrt, sqrt(v))
LC32_VFORCE_UNARY_D(vvsin, sin(v))
LC32_VFORCE_UNARY_D(vvcos, cos(v))
LC32_VFORCE_UNARY_D(vvexp, exp(v))
LC32_VFORCE_UNARY_D(vvlog, log(v))

/* ==========================================================================
 * Pure guest C implementations: cblas
 * ========================================================================== */

static inline int LC32CblasIndex(int n, int inc) {
    return (inc < 0) ? (1 - n) * inc : 0;
}

float cblas_sdot(const int N, const float *X, const int incX,
        const float *Y, const int incY) {
    if(N <= 0 || !X || !Y) return 0.0f;
    int ix = LC32CblasIndex(N, incX);
    int iy = LC32CblasIndex(N, incY);
    double sum = 0.0;
    for(int i = 0; i < N; ++i) {
        sum += (double)X[ix] * (double)Y[iy];
        ix += incX;
        iy += incY;
    }
    return (float)sum;
}

double cblas_ddot(const int N, const double *X, const int incX,
        const double *Y, const int incY) {
    if(N <= 0 || !X || !Y) return 0.0;
    int ix = LC32CblasIndex(N, incX);
    int iy = LC32CblasIndex(N, incY);
    double sum = 0.0;
    for(int i = 0; i < N; ++i) {
        sum += X[ix] * Y[iy];
        ix += incX;
        iy += incY;
    }
    return sum;
}

void cblas_saxpy(const int N, const float alpha, const float *X,
        const int incX, float *Y, const int incY) {
    if(N <= 0 || alpha == 0.0f || !X || !Y) return;
    int ix = LC32CblasIndex(N, incX);
    int iy = LC32CblasIndex(N, incY);
    for(int i = 0; i < N; ++i) {
        Y[iy] += alpha * X[ix];
        ix += incX;
        iy += incY;
    }
}

void cblas_daxpy(const int N, const double alpha, const double *X,
        const int incX, double *Y, const int incY) {
    if(N <= 0 || alpha == 0.0 || !X || !Y) return;
    int ix = LC32CblasIndex(N, incX);
    int iy = LC32CblasIndex(N, incY);
    for(int i = 0; i < N; ++i) {
        Y[iy] += alpha * X[ix];
        ix += incX;
        iy += incY;
    }
}

void cblas_sscal(const int N, const float alpha, float *X, const int incX) {
    if(N <= 0 || incX <= 0 || !X) return;
    for(int i = 0; i < N; ++i) {
        X[i * incX] *= alpha;
    }
}

void cblas_scopy(const int N, const float *X, const int incX,
        float *Y, const int incY) {
    if(N <= 0 || !X || !Y) return;
    int ix = LC32CblasIndex(N, incX);
    int iy = LC32CblasIndex(N, incY);
    for(int i = 0; i < N; ++i) {
        Y[iy] = X[ix];
        ix += incX;
        iy += incY;
    }
}

float cblas_snrm2(const int N, const float *X, const int incX) {
    if(N <= 0 || incX <= 0 || !X) return 0.0f;
    double scale = 0.0;
    double ssq = 1.0;
    for(int i = 0; i < N; ++i) {
        const double v = fabs((double)X[i * incX]);
        if(v != 0.0) {
            if(scale < v) {
                const double r = scale / v;
                ssq = 1.0 + ssq * r * r;
                scale = v;
            } else {
                const double r = v / scale;
                ssq += r * r;
            }
        }
    }
    return (float)(scale * sqrt(ssq));
}

void cblas_sgemv(const enum CBLAS_ORDER Order, const enum CBLAS_TRANSPOSE TransA,
        const int M, const int N, const float alpha,
        const float *A, const int lda,
        const float *X, const int incX,
        const float beta, float *Y, const int incY) {
    if(M <= 0 || N <= 0 || !A || !X || !Y || incX == 0 || incY == 0) return;
    const int noTrans = (TransA == CblasNoTrans);
    const int lenX = noTrans ? N : M;
    const int lenY = noTrans ? M : N;
    const int startX = LC32CblasIndex(lenX, incX);
    const int startY = LC32CblasIndex(lenY, incY);

    if(beta != 1.0f) {
        int iy = startY;
        for(int i = 0; i < lenY; ++i) {
            Y[iy] = (beta == 0.0f) ? 0.0f : (beta * Y[iy]);
            iy += incY;
        }
    }
    if(alpha == 0.0f) return;

    const int rowMajor = (Order == CblasRowMajor);
    int iy = startY;
    for(int i = 0; i < lenY; ++i) {
        double sum = 0.0;
        int ix = startX;
        for(int j = 0; j < lenX; ++j) {
            const int row = noTrans ? i : j;
            const int col = noTrans ? j : i;
            const int idx = rowMajor ? (row * lda + col) : (col * lda + row);
            sum += (double)A[idx] * (double)X[ix];
            ix += incX;
        }
        Y[iy] = (float)((double)Y[iy] + (double)alpha * sum);
        iy += incY;
    }
}

void cblas_sgemm(const enum CBLAS_ORDER Order,
        const enum CBLAS_TRANSPOSE TransA, const enum CBLAS_TRANSPOSE TransB,
        const int M, const int N, const int K,
        const float alpha, const float *A, const int lda,
        const float *B, const int ldb,
        const float beta, float *C, const int ldc) {
    if(M <= 0 || N <= 0 || !C) return;
    const int rowMajor = (Order == CblasRowMajor);
    const int transA = (TransA != CblasNoTrans);
    const int transB = (TransB != CblasNoTrans);

    for(int i = 0; i < M; ++i) {
        for(int j = 0; j < N; ++j) {
            const int cIdx = rowMajor ? (i * ldc + j) : (j * ldc + i);
            const double base = (beta == 0.0f) ? 0.0 : ((double)beta * (double)C[cIdx]);
            if(alpha == 0.0f || K <= 0 || !A || !B) {
                C[cIdx] = (float)base;
                continue;
            }
            double sum = 0.0;
            for(int k = 0; k < K; ++k) {
                const int aRow = transA ? k : i;
                const int aCol = transA ? i : k;
                const int bRow = transB ? j : k;
                const int bCol = transB ? k : j;
                const int aIdx = rowMajor ? (aRow * lda + aCol) : (aCol * lda + aRow);
                const int bIdx = rowMajor ? (bRow * ldb + bCol) : (bCol * ldb + bRow);
                sum += (double)A[aIdx] * (double)B[bIdx];
            }
            C[cIdx] = (float)(base + (double)alpha * sum);
        }
    }
}

void cblas_dgemm(const enum CBLAS_ORDER Order,
        const enum CBLAS_TRANSPOSE TransA, const enum CBLAS_TRANSPOSE TransB,
        const int M, const int N, const int K,
        const double alpha, const double *A, const int lda,
        const double *B, const int ldb,
        const double beta, double *C, const int ldc) {
    if(M <= 0 || N <= 0 || !C) return;
    const int rowMajor = (Order == CblasRowMajor);
    const int transA = (TransA != CblasNoTrans);
    const int transB = (TransB != CblasNoTrans);

    for(int i = 0; i < M; ++i) {
        for(int j = 0; j < N; ++j) {
            const int cIdx = rowMajor ? (i * ldc + j) : (j * ldc + i);
            const double base = (beta == 0.0) ? 0.0 : (beta * C[cIdx]);
            if(alpha == 0.0 || K <= 0 || !A || !B) {
                C[cIdx] = base;
                continue;
            }
            double sum = 0.0;
            for(int k = 0; k < K; ++k) {
                const int aRow = transA ? k : i;
                const int aCol = transA ? i : k;
                const int bRow = transB ? j : k;
                const int bCol = transB ? k : j;
                const int aIdx = rowMajor ? (aRow * lda + aCol) : (aCol * lda + aRow);
                const int bIdx = rowMajor ? (bRow * ldb + bCol) : (bCol * ldb + bRow);
                sum += A[aIdx] * B[bIdx];
            }
            C[cIdx] = base + alpha * sum;
        }
    }
}

#pragma clang diagnostic pop

/* ==========================================================================
 * Pure guest C implementations: vImage ARGB8888 core
 * ========================================================================== */

static inline uint8_t LC32ClampByte(int64_t value) {
    if(value < 0) return 0;
    if(value > 255) return 255;
    return (uint8_t)value;
}

static int LC32BuffersMayOverlap(const vImage_Buffer *src,
        const vImage_Buffer *dest) {
    if(!src->data || !dest->data || src->height == 0 || dest->height == 0) {
        return 0;
    }
    const uint8_t *sStart = (const uint8_t *)src->data;
    const uint8_t *dStart = (const uint8_t *)dest->data;
    const size_t sBytes = (size_t)src->height * src->rowBytes;
    const size_t dBytes = (size_t)dest->height * dest->rowBytes;
    return (sStart < dStart + dBytes) && (dStart < sStart + sBytes);
}

static uint8_t *LC32CopyBufferPacked(const vImage_Buffer *src) {
    const size_t packedRow = (size_t)src->width * 4;
    if(src->height == 0 || packedRow == 0) return NULL;
    uint8_t *copy = (uint8_t *)malloc((size_t)src->height * packedRow);
    if(!copy) return NULL;
    const uint8_t *srcBytes = (const uint8_t *)src->data;
    for(vImagePixelCount y = 0; y < src->height; ++y) {
        memcpy(copy + (size_t)y * packedRow,
               srcBytes + (size_t)y * src->rowBytes,
               packedRow);
    }
    return copy;
}

vImage_Error vImagePermuteChannels_ARGB8888(const vImage_Buffer *src,
        const vImage_Buffer *dest, const uint8_t permuteMap[4],
        vImage_Flags flags) {
    (void)flags;
    if(!src || !dest || !permuteMap || !src->data || !dest->data) {
        return kvImageNullPointerArgument;
    }
    if(src->width != dest->width || src->height != dest->height) {
        return kvImageBufferSizeMismatch;
    }
    for(int c = 0; c < 4; ++c) {
        if(permuteMap[c] > 3) return kvImageInvalidParameter;
    }
    const uint8_t m0 = permuteMap[0];
    const uint8_t m1 = permuteMap[1];
    const uint8_t m2 = permuteMap[2];
    const uint8_t m3 = permuteMap[3];

    const uint8_t *srcBase = (const uint8_t *)src->data;
    uint8_t *dstBase = (uint8_t *)dest->data;
    for(vImagePixelCount y = 0; y < src->height; ++y) {
        const uint8_t *sRow = srcBase + (size_t)y * src->rowBytes;
        uint8_t *dRow = dstBase + (size_t)y * dest->rowBytes;
        for(vImagePixelCount x = 0; x < src->width; ++x) {
            const uint8_t *sp = sRow + (size_t)x * 4;
            uint8_t *dp = dRow + (size_t)x * 4;
            const uint8_t p0 = sp[0], p1 = sp[1], p2 = sp[2], p3 = sp[3];
            const uint8_t tmp[4] = {p0, p1, p2, p3};
            dp[0] = tmp[m0];
            dp[1] = tmp[m1];
            dp[2] = tmp[m2];
            dp[3] = tmp[m3];
        }
    }
    return kvImageNoError;
}

vImage_Error vImagePremultiplyData_ARGB8888(const vImage_Buffer *src,
        const vImage_Buffer *dest, vImage_Flags flags) {
    (void)flags;
    if(!src || !dest || !src->data || !dest->data) {
        return kvImageNullPointerArgument;
    }
    if(src->width != dest->width || src->height != dest->height) {
        return kvImageBufferSizeMismatch;
    }
    const uint8_t *srcBase = (const uint8_t *)src->data;
    uint8_t *dstBase = (uint8_t *)dest->data;
    for(vImagePixelCount y = 0; y < src->height; ++y) {
        const uint8_t *sRow = srcBase + (size_t)y * src->rowBytes;
        uint8_t *dRow = dstBase + (size_t)y * dest->rowBytes;
        for(vImagePixelCount x = 0; x < src->width; ++x) {
            const uint8_t *sp = sRow + (size_t)x * 4;
            uint8_t *dp = dRow + (size_t)x * 4;
            const uint32_t a = sp[0];
            dp[0] = (uint8_t)a;
            dp[1] = (uint8_t)((sp[1] * a + 127u) / 255u);
            dp[2] = (uint8_t)((sp[2] * a + 127u) / 255u);
            dp[3] = (uint8_t)((sp[3] * a + 127u) / 255u);
        }
    }
    return kvImageNoError;
}

vImage_Error vImageUnpremultiplyData_ARGB8888(const vImage_Buffer *src,
        const vImage_Buffer *dest, vImage_Flags flags) {
    (void)flags;
    if(!src || !dest || !src->data || !dest->data) {
        return kvImageNullPointerArgument;
    }
    if(src->width != dest->width || src->height != dest->height) {
        return kvImageBufferSizeMismatch;
    }
    const uint8_t *srcBase = (const uint8_t *)src->data;
    uint8_t *dstBase = (uint8_t *)dest->data;
    for(vImagePixelCount y = 0; y < src->height; ++y) {
        const uint8_t *sRow = srcBase + (size_t)y * src->rowBytes;
        uint8_t *dRow = dstBase + (size_t)y * dest->rowBytes;
        for(vImagePixelCount x = 0; x < src->width; ++x) {
            const uint8_t *sp = sRow + (size_t)x * 4;
            uint8_t *dp = dRow + (size_t)x * 4;
            const uint32_t a = sp[0];
            dp[0] = (uint8_t)a;
            if(a == 0) {
                dp[1] = 0;
                dp[2] = 0;
                dp[3] = 0;
            } else {
                const uint32_t half = a / 2u;
                uint32_t r = (sp[1] * 255u + half) / a;
                uint32_t g = (sp[2] * 255u + half) / a;
                uint32_t b = (sp[3] * 255u + half) / a;
                dp[1] = (uint8_t)(r > 255u ? 255u : r);
                dp[2] = (uint8_t)(g > 255u ? 255u : g);
                dp[3] = (uint8_t)(b > 255u ? 255u : b);
            }
        }
    }
    return kvImageNoError;
}

vImage_Error vImageMatrixMultiply_ARGB8888(const vImage_Buffer *src,
        const vImage_Buffer *dest, const int16_t *matrix, int32_t divisor,
        const int16_t *pre_bias, const int32_t *post_bias,
        vImage_Flags flags) {
    (void)flags;
    if(!src || !dest || !matrix || !src->data || !dest->data) {
        return kvImageNullPointerArgument;
    }
    if(src->width != dest->width || src->height != dest->height) {
        return kvImageBufferSizeMismatch;
    }
    if(divisor == 0) return kvImageInvalidParameter;

    const int64_t div = (int64_t)divisor;
    const uint8_t *srcBase = (const uint8_t *)src->data;
    uint8_t *dstBase = (uint8_t *)dest->data;
    for(vImagePixelCount y = 0; y < src->height; ++y) {
        const uint8_t *sRow = srcBase + (size_t)y * src->rowBytes;
        uint8_t *dRow = dstBase + (size_t)y * dest->rowBytes;
        for(vImagePixelCount x = 0; x < src->width; ++x) {
            const uint8_t *sp = sRow + (size_t)x * 4;
            uint8_t *dp = dRow + (size_t)x * 4;
            int64_t in[4];
            for(int i = 0; i < 4; ++i) {
                in[i] = (int64_t)sp[i] + (pre_bias ? (int64_t)pre_bias[i] : 0);
            }
            for(int j = 0; j < 4; ++j) {
                int64_t acc = post_bias ? (int64_t)post_bias[j] : 0;
                for(int i = 0; i < 4; ++i) {
                    acc += in[i] * (int64_t)matrix[i * 4 + j];
                }
                int64_t result = acc / div;
                dp[j] = LC32ClampByte(result);
            }
        }
    }
    return kvImageNoError;
}

vImage_Error vImageScale_ARGB8888(const vImage_Buffer *src,
        const vImage_Buffer *dest, void *tempBuffer, vImage_Flags flags) {
    (void)tempBuffer;
    if(!src || !dest) return kvImageNullPointerArgument;
    if(flags & kvImageGetTempBufferSize) return 0;
    if(!src->data || !dest->data) return kvImageNullPointerArgument;
    if(dest->width == 0 || dest->height == 0) return kvImageNoError;
    if(src->width == 0 || src->height == 0) return kvImageInvalidParameter;

    uint8_t *tempSrc = NULL;
    const uint8_t *srcBase = (const uint8_t *)src->data;
    size_t srcRowBytes = src->rowBytes;
    if(LC32BuffersMayOverlap(src, dest)) {
        tempSrc = LC32CopyBufferPacked(src);
        if(!tempSrc) return kvImageMemoryAllocationError;
        srcBase = tempSrc;
        srcRowBytes = (size_t)src->width * 4;
    }

    const double scaleX = (double)src->width / (double)dest->width;
    const double scaleY = (double)src->height / (double)dest->height;
    const vImagePixelCount maxSX = src->width - 1;
    const vImagePixelCount maxSY = src->height - 1;
    uint8_t *dstBase = (uint8_t *)dest->data;

    for(vImagePixelCount dy = 0; dy < dest->height; ++dy) {
        double sy = ((double)dy + 0.5) * scaleY - 0.5;
        if(sy < 0.0) sy = 0.0;
        if(sy > (double)maxSY) sy = (double)maxSY;
        const vImagePixelCount y0 = (vImagePixelCount)sy;
        const vImagePixelCount y1 = (y0 < maxSY) ? (y0 + 1) : maxSY;
        const double fy = sy - (double)y0;
        const uint8_t *sRow0 = srcBase + (size_t)y0 * srcRowBytes;
        const uint8_t *sRow1 = srcBase + (size_t)y1 * srcRowBytes;
        uint8_t *dRow = dstBase + (size_t)dy * dest->rowBytes;

        for(vImagePixelCount dx = 0; dx < dest->width; ++dx) {
            double sx = ((double)dx + 0.5) * scaleX - 0.5;
            if(sx < 0.0) sx = 0.0;
            if(sx > (double)maxSX) sx = (double)maxSX;
            const vImagePixelCount x0 = (vImagePixelCount)sx;
            const vImagePixelCount x1 = (x0 < maxSX) ? (x0 + 1) : maxSX;
            const double fx = sx - (double)x0;
            const uint8_t *p00 = sRow0 + (size_t)x0 * 4;
            const uint8_t *p10 = sRow0 + (size_t)x1 * 4;
            const uint8_t *p01 = sRow1 + (size_t)x0 * 4;
            const uint8_t *p11 = sRow1 + (size_t)x1 * 4;
            uint8_t *dp = dRow + (size_t)dx * 4;

            for(int c = 0; c < 4; ++c) {
                const double top = (double)p00[c] + fx * ((double)p10[c] - (double)p00[c]);
                const double bot = (double)p01[c] + fx * ((double)p11[c] - (double)p01[c]);
                const double val = top + fy * (bot - top);
                dp[c] = LC32ClampByte((int64_t)(val + 0.5));
            }
        }
    }

    free(tempSrc);
    return kvImageNoError;
}

vImage_Error vImageBoxConvolve_ARGB8888(const vImage_Buffer *src,
        const vImage_Buffer *dest, void *tempBuffer,
        vImagePixelCount srcOffsetToROI_X, vImagePixelCount srcOffsetToROI_Y,
        uint32_t kernel_height, uint32_t kernel_width,
        const Pixel_8 backgroundColor[4], vImage_Flags flags) {
    (void)tempBuffer;
    if(!src || !dest) return kvImageNullPointerArgument;
    if(flags & kvImageGetTempBufferSize) return 0;
    if(!src->data || !dest->data) return kvImageNullPointerArgument;
    if(kernel_height == 0 || kernel_width == 0) return kvImageInvalidKernelSize;
    if(dest->width == 0 || dest->height == 0) return kvImageNoError;
    if(src->width == 0 || src->height == 0) return kvImageInvalidParameter;

    const int useBg = (flags & kvImageBackgroundColorFill) != 0;
    const int useEdge = (flags & kvImageEdgeExtend) != 0;
    const int useTrunc = (flags & kvImageTruncateKernel) != 0;
    if(useBg && !backgroundColor) return kvImageNullPointerArgument;

    uint8_t *tempSrc = NULL;
    const uint8_t *srcBase = (const uint8_t *)src->data;
    size_t srcRowBytes = src->rowBytes;
    if(LC32BuffersMayOverlap(src, dest)) {
        tempSrc = LC32CopyBufferPacked(src);
        if(!tempSrc) return kvImageMemoryAllocationError;
        srcBase = tempSrc;
        srcRowBytes = (size_t)src->width * 4;
    }

    const int64_t halfW = (int64_t)(kernel_width / 2);
    const int64_t halfH = (int64_t)(kernel_height / 2);
    const int64_t kw = (int64_t)kernel_width;
    const int64_t kh = (int64_t)kernel_height;
    const int64_t srcW = (int64_t)src->width;
    const int64_t srcH = (int64_t)src->height;
    const size_t dstW = (size_t)dest->width;
    const size_t dstH = (size_t)dest->height;
    const Pixel_8 zeroBg[4] = {0, 0, 0, 0};
    const Pixel_8 *bg = useBg ? backgroundColor : zeroBg;
    uint8_t *dstBase = (uint8_t *)dest->data;

    // Separable O(W*H) sliding-window box filter using exact 64-bit sums so
    // there is zero rounding drift between horizontal and vertical passes.
    if(dstW > SIZE_MAX / (4u * sizeof(uint64_t)) ||
       (size_t)srcH > SIZE_MAX / (dstW * 4u * sizeof(uint64_t))) {
        free(tempSrc);
        return kvImageMemoryAllocationError;
    }
    const size_t rowSumElems = dstW * 4u;
    uint64_t *hSums = (uint64_t *)malloc((size_t)srcH * rowSumElems * sizeof(uint64_t));
    uint64_t *hCounts = (uint64_t *)malloc(dstW * sizeof(uint64_t));
    uint64_t *colSums = (uint64_t *)calloc(rowSumElems, sizeof(uint64_t));
    if(!hSums || !hCounts || !colSums) {
        free(hSums);
        free(hCounts);
        free(colSums);
        free(tempSrc);
        return kvImageMemoryAllocationError;
    }

    // Precompute horizontal valid counts per destination column.
    for(size_t dx = 0; dx < dstW; ++dx) {
        const int64_t centerX = (int64_t)srcOffsetToROI_X + (int64_t)dx;
        if(useTrunc) {
            int64_t x0 = centerX - halfW;
            int64_t x1 = x0 + kw;
            if(x0 < 0) x0 = 0;
            if(x1 > srcW) x1 = srcW;
            hCounts[dx] = (x1 > x0) ? (uint64_t)(x1 - x0) : 0u;
        } else {
            hCounts[dx] = (uint64_t)kw;
        }
    }

    // Pass 1: horizontal sliding window over each source row.
    const int64_t roiX0 = (int64_t)srcOffsetToROI_X - halfW;
    for(int64_t sy = 0; sy < srcH; ++sy) {
        const uint8_t *sRow = srcBase + (size_t)sy * srcRowBytes;
        uint64_t *dstSum = hSums + (size_t)sy * rowSumElems;
        uint64_t s0 = 0, s1 = 0, s2 = 0, s3 = 0;
        // Initialize window for dx = 0: [roiX0, roiX0 + kw).
        for(int64_t k = 0; k < kw; ++k) {
            int64_t sx = roiX0 + k;
            if(sx < 0 || sx >= srcW) {
                if(useEdge) {
                    sx = (sx < 0) ? 0 : (srcW - 1);
                    const uint8_t *sp = sRow + (size_t)sx * 4u;
                    s0 += sp[0]; s1 += sp[1]; s2 += sp[2]; s3 += sp[3];
                } else if(!useTrunc) {
                    s0 += bg[0]; s1 += bg[1]; s2 += bg[2]; s3 += bg[3];
                }
            } else {
                const uint8_t *sp = sRow + (size_t)sx * 4u;
                s0 += sp[0]; s1 += sp[1]; s2 += sp[2]; s3 += sp[3];
            }
        }
        dstSum[0] = s0; dstSum[1] = s1; dstSum[2] = s2; dstSum[3] = s3;
        for(size_t dx = 1; dx < dstW; ++dx) {
            const int64_t remX = roiX0 + (int64_t)dx - 1;
            const int64_t addX = remX + kw;
            if(remX < 0 || remX >= srcW) {
                if(useEdge) {
                    const int64_t cx = (remX < 0) ? 0 : (srcW - 1);
                    const uint8_t *sp = sRow + (size_t)cx * 4u;
                    s0 -= sp[0]; s1 -= sp[1]; s2 -= sp[2]; s3 -= sp[3];
                } else if(!useTrunc) {
                    s0 -= bg[0]; s1 -= bg[1]; s2 -= bg[2]; s3 -= bg[3];
                }
            } else {
                const uint8_t *sp = sRow + (size_t)remX * 4u;
                s0 -= sp[0]; s1 -= sp[1]; s2 -= sp[2]; s3 -= sp[3];
            }
            if(addX < 0 || addX >= srcW) {
                if(useEdge) {
                    const int64_t cx = (addX < 0) ? 0 : (srcW - 1);
                    const uint8_t *sp = sRow + (size_t)cx * 4u;
                    s0 += sp[0]; s1 += sp[1]; s2 += sp[2]; s3 += sp[3];
                } else if(!useTrunc) {
                    s0 += bg[0]; s1 += bg[1]; s2 += bg[2]; s3 += bg[3];
                }
            } else {
                const uint8_t *sp = sRow + (size_t)addX * 4u;
                s0 += sp[0]; s1 += sp[1]; s2 += sp[2]; s3 += sp[3];
            }
            const size_t o = dx * 4u;
            dstSum[o] = s0; dstSum[o + 1] = s1;
            dstSum[o + 2] = s2; dstSum[o + 3] = s3;
        }
    }

    // Pass 2: vertical sliding window over horizontal sums.
    const int64_t roiY0 = (int64_t)srcOffsetToROI_Y - halfH;
    uint64_t *bgRowSum = NULL;
    if(!useEdge && !useTrunc) {
        bgRowSum = (uint64_t *)malloc(4u * sizeof(uint64_t));
        if(!bgRowSum) {
            free(hSums);
            free(hCounts);
            free(colSums);
            free(tempSrc);
            return kvImageMemoryAllocationError;
        }
        bgRowSum[0] = (uint64_t)bg[0] * (uint64_t)kw;
        bgRowSum[1] = (uint64_t)bg[1] * (uint64_t)kw;
        bgRowSum[2] = (uint64_t)bg[2] * (uint64_t)kw;
        bgRowSum[3] = (uint64_t)bg[3] * (uint64_t)kw;
    }

    // Helper macro to add/subtract a row (in-bounds, edge-clamped, or bg).
    #define LC32_BOX_ACCUM_ROW(rowIdx, op) do { \
        const int64_t _r = (rowIdx); \
        if(_r < 0 || _r >= srcH) { \
            if(useEdge) { \
                const int64_t _cr = (_r < 0) ? 0 : (srcH - 1); \
                const uint64_t *_hs = hSums + (size_t)_cr * rowSumElems; \
                for(size_t _i = 0; _i < rowSumElems; ++_i) colSums[_i] op _hs[_i]; \
            } else if(!useTrunc) { \
                for(size_t _x = 0; _x < dstW; ++_x) { \
                    const size_t _o = _x * 4u; \
                    colSums[_o] op bgRowSum[0]; \
                    colSums[_o + 1] op bgRowSum[1]; \
                    colSums[_o + 2] op bgRowSum[2]; \
                    colSums[_o + 3] op bgRowSum[3]; \
                } \
            } \
        } else { \
            const uint64_t *_hs = hSums + (size_t)_r * rowSumElems; \
            for(size_t _i = 0; _i < rowSumElems; ++_i) colSums[_i] op _hs[_i]; \
        } \
    } while(0)

    for(int64_t k = 0; k < kh; ++k) {
        LC32_BOX_ACCUM_ROW(roiY0 + k, +=);
    }

    for(size_t dy = 0; dy < dstH; ++dy) {
        if(dy > 0) {
            const int64_t remY = roiY0 + (int64_t)dy - 1;
            const int64_t addY = remY + kh;
            LC32_BOX_ACCUM_ROW(remY, -=);
            LC32_BOX_ACCUM_ROW(addY, +=);
        }
        uint64_t vCount = (uint64_t)kh;
        if(useTrunc) {
            int64_t y0 = roiY0 + (int64_t)dy;
            int64_t y1 = y0 + kh;
            if(y0 < 0) y0 = 0;
            if(y1 > srcH) y1 = srcH;
            vCount = (y1 > y0) ? (uint64_t)(y1 - y0) : 0u;
        }
        uint8_t *dRow = dstBase + dy * dest->rowBytes;
        for(size_t dx = 0; dx < dstW; ++dx) {
            const uint64_t count = hCounts[dx] * vCount;
            uint8_t *dp = dRow + dx * 4u;
            if(count == 0u) {
                dp[0] = 0; dp[1] = 0; dp[2] = 0; dp[3] = 0;
            } else {
                const uint64_t half = count / 2u;
                const size_t o = dx * 4u;
                dp[0] = (uint8_t)((colSums[o] + half) / count);
                dp[1] = (uint8_t)((colSums[o + 1] + half) / count);
                dp[2] = (uint8_t)((colSums[o + 2] + half) / count);
                dp[3] = (uint8_t)((colSums[o + 3] + half) / count);
            }
        }
    }
    #undef LC32_BOX_ACCUM_ROW

    free(bgRowSum);
    free(hSums);
    free(hCounts);
    free(colSums);
    free(tempSrc);
    return kvImageNoError;
}

vImage_Error vImageTentConvolve_ARGB8888(const vImage_Buffer *src,
        const vImage_Buffer *dest, void *tempBuffer,
        vImagePixelCount srcOffsetToROI_X, vImagePixelCount srcOffsetToROI_Y,
        uint32_t kernel_height, uint32_t kernel_width,
        const Pixel_8 backgroundColor[4], vImage_Flags flags) {
    (void)tempBuffer;
    if(!src || !dest) return kvImageNullPointerArgument;
    if(flags & kvImageGetTempBufferSize) return 0;
    if(!src->data || !dest->data) return kvImageNullPointerArgument;
    if(kernel_height == 0 || kernel_width == 0) return kvImageInvalidKernelSize;
    if(dest->width == 0 || dest->height == 0) return kvImageNoError;
    if(src->width == 0 || src->height == 0) return kvImageInvalidParameter;

    // A tent filter of size k decomposes into two box filters of sizes
    // k1 = k / 2 + 1 and k2 = (k + 1) / 2 (with k1 + k2 - 1 == k).
    const uint32_t kw1 = kernel_width / 2u + 1u;
    const uint32_t kw2 = (kernel_width + 1u) / 2u;
    const uint32_t kh1 = kernel_height / 2u + 1u;
    const uint32_t kh2 = (kernel_height + 1u) / 2u;
    if(kw2 <= 1u && kh2 <= 1u) {
        return vImageBoxConvolve_ARGB8888(src, dest, NULL,
            srcOffsetToROI_X, srcOffsetToROI_Y,
            kh1, kw1, backgroundColor, flags);
    }

    const size_t interRowBytes = (size_t)src->width * 4u;
    uint8_t *interData = (uint8_t *)malloc((size_t)src->height * interRowBytes);
    if(!interData) return kvImageMemoryAllocationError;
    vImage_Buffer inter = {
        .data = interData,
        .height = src->height,
        .width = src->width,
        .rowBytes = interRowBytes,
    };
    vImage_Error err = vImageBoxConvolve_ARGB8888(src, &inter, NULL,
        0, 0, kh1, kw1, backgroundColor, flags);
    if(err == kvImageNoError) {
        err = vImageBoxConvolve_ARGB8888(&inter, dest, NULL,
            srcOffsetToROI_X, srcOffsetToROI_Y,
            kh2, kw2, backgroundColor, flags);
    }
    free(interData);
    return err;
}

vImage_Error vImageRotate90_ARGB8888(const vImage_Buffer *src,
        const vImage_Buffer *dest, uint8_t rotationConstant,
        const Pixel_8 backColor[4], vImage_Flags flags) {
    if(!src || !dest || !src->data || !dest->data)
        return kvImageNullPointerArgument;
    if(flags & kvImageGetTempBufferSize) return 0;
    const int useBg = (flags & kvImageBackgroundColorFill) != 0;
    if(useBg && !backColor) return kvImageNullPointerArgument;

    uint8_t *tempSrc = NULL;
    const uint8_t *srcBase = (const uint8_t *)src->data;
    size_t srcRowBytes = src->rowBytes;
    if(LC32BuffersMayOverlap(src, dest)) {
        tempSrc = LC32CopyBufferPacked(src);
        if(!tempSrc) return kvImageMemoryAllocationError;
        srcBase = tempSrc;
        srcRowBytes = (size_t)src->width * 4u;
    }

    const uint8_t rot = rotationConstant & 3u;
    const size_t srcW = (size_t)src->width;
    const size_t srcH = (size_t)src->height;
    const size_t dstW = (size_t)dest->width;
    const size_t dstH = (size_t)dest->height;
    const Pixel_8 zeroBg[4] = {0, 0, 0, 0};
    const Pixel_8 *bg = useBg ? backColor : zeroBg;
    uint8_t *dstBase = (uint8_t *)dest->data;

    for(size_t dy = 0; dy < dstH; ++dy) {
        uint8_t *dRow = dstBase + dy * dest->rowBytes;
        for(size_t dx = 0; dx < dstW; ++dx) {
            size_t sx = 0, sy = 0;
            int inBounds = 0;
            switch(rot) {
                case 0: // 0 degrees
                    sx = dx; sy = dy;
                    inBounds = (sx < srcW && sy < srcH);
                    break;
                case 1: // 90 degrees CCW
                    if(dx < srcH && dy < srcW) {
                        sx = srcW - 1u - dy;
                        sy = dx;
                        inBounds = 1;
                    }
                    break;
                case 2: // 180 degrees
                    if(dx < srcW && dy < srcH) {
                        sx = srcW - 1u - dx;
                        sy = srcH - 1u - dy;
                        inBounds = 1;
                    }
                    break;
                case 3: // 90 degrees CW
                    if(dx < srcH && dy < srcW) {
                        sx = dy;
                        sy = srcH - 1u - dx;
                        inBounds = 1;
                    }
                    break;
            }
            uint8_t *dp = dRow + dx * 4u;
            if(inBounds) {
                const uint8_t *sp = srcBase + sy * srcRowBytes + sx * 4u;
                memcpy(dp, sp, 4u);
            } else {
                memcpy(dp, bg, 4u);
            }
        }
    }

    free(tempSrc);
    return kvImageNoError;
}

vImage_Error vImageHorizontalReflect_ARGB8888(const vImage_Buffer *src,
        const vImage_Buffer *dest, vImage_Flags flags) {
    (void)flags;
    if(!src || !dest || !src->data || !dest->data)
        return kvImageNullPointerArgument;
    if(src->width != dest->width || src->height != dest->height)
        return kvImageBufferSizeMismatch;
    uint8_t *tempSrc = NULL;
    const uint8_t *srcBase = (const uint8_t *)src->data;
    size_t srcRowBytes = src->rowBytes;
    if(LC32BuffersMayOverlap(src, dest)) {
        tempSrc = LC32CopyBufferPacked(src);
        if(!tempSrc) return kvImageMemoryAllocationError;
        srcBase = tempSrc;
        srcRowBytes = (size_t)src->width * 4u;
    }
    const size_t w = (size_t)src->width;
    const size_t h = (size_t)src->height;
    uint8_t *dstBase = (uint8_t *)dest->data;
    for(size_t y = 0; y < h; ++y) {
        const uint8_t *sRow = srcBase + y * srcRowBytes;
        uint8_t *dRow = dstBase + y * dest->rowBytes;
        for(size_t x = 0; x < w; ++x) {
            memcpy(dRow + x * 4u, sRow + (w - 1u - x) * 4u, 4u);
        }
    }
    free(tempSrc);
    return kvImageNoError;
}

vImage_Error vImageVerticalReflect_ARGB8888(const vImage_Buffer *src,
        const vImage_Buffer *dest, vImage_Flags flags) {
    (void)flags;
    if(!src || !dest || !src->data || !dest->data)
        return kvImageNullPointerArgument;
    if(src->width != dest->width || src->height != dest->height)
        return kvImageBufferSizeMismatch;
    uint8_t *tempSrc = NULL;
    const uint8_t *srcBase = (const uint8_t *)src->data;
    size_t srcRowBytes = src->rowBytes;
    if(LC32BuffersMayOverlap(src, dest)) {
        tempSrc = LC32CopyBufferPacked(src);
        if(!tempSrc) return kvImageMemoryAllocationError;
        srcBase = tempSrc;
        srcRowBytes = (size_t)src->width * 4u;
    }
    const size_t rowCopy = (size_t)src->width * 4u;
    const size_t h = (size_t)src->height;
    uint8_t *dstBase = (uint8_t *)dest->data;
    for(size_t y = 0; y < h; ++y) {
        memcpy(dstBase + y * dest->rowBytes,
            srcBase + (h - 1u - y) * srcRowBytes, rowCopy);
    }
    free(tempSrc);
    return kvImageNoError;
}

vImage_Error vImageBuffer_Init(vImage_Buffer *buf,
        vImagePixelCount height, vImagePixelCount width,
        uint32_t pixelBits, vImage_Flags flags) {
    if(!buf) return kvImageNullPointerArgument;
    if(pixelBits == 0) return kvImageInvalidParameter;
    if((size_t)width > (SIZE_MAX - 7u) / (size_t)pixelBits) {
        return kvImageMemoryAllocationError;
    }
    const size_t minRowBytes = ((size_t)width * (size_t)pixelBits + 7u) / 8u;
    const size_t alignment = 16u;
    buf->height = height;
    buf->width = width;
    if(flags & kvImageNoAllocate) {
        buf->data = NULL;
        buf->rowBytes = minRowBytes;
        return (vImage_Error)alignment;
    }
    if(minRowBytes > SIZE_MAX - (alignment - 1u)) {
        return kvImageMemoryAllocationError;
    }
    const size_t alignedRowBytes = (minRowBytes + (alignment - 1u)) & ~(alignment - 1u);
    if(height > 0 && alignedRowBytes > SIZE_MAX / (size_t)height) {
        return kvImageMemoryAllocationError;
    }
    const size_t totalBytes = (size_t)height * alignedRowBytes;
    void *ptr = NULL;
    if(totalBytes == 0) {
        ptr = malloc(alignment);
        if(!ptr) return kvImageMemoryAllocationError;
    } else if(posix_memalign(&ptr, alignment, totalBytes) != 0) {
        return kvImageMemoryAllocationError;
    }
    buf->data = ptr;
    buf->rowBytes = alignedRowBytes;
    return kvImageNoError;
}

vImage_Error vImageConvert_Planar8toARGB8888(
        const vImage_Buffer *alpha, const vImage_Buffer *red,
        const vImage_Buffer *green, const vImage_Buffer *blue,
        const vImage_Buffer *dest, vImage_Flags flags) {
    (void)flags;
    if(!alpha || !red || !green || !blue || !dest ||
       !alpha->data || !red->data || !green->data || !blue->data || !dest->data) {
        return kvImageNullPointerArgument;
    }
    const vImagePixelCount w = dest->width;
    const vImagePixelCount h = dest->height;
    if(alpha->width != w || alpha->height != h ||
       red->width != w || red->height != h ||
       green->width != w || green->height != h ||
       blue->width != w || blue->height != h) {
        return kvImageBufferSizeMismatch;
    }
    const uint8_t *aBase = (const uint8_t *)alpha->data;
    const uint8_t *rBase = (const uint8_t *)red->data;
    const uint8_t *gBase = (const uint8_t *)green->data;
    const uint8_t *bBase = (const uint8_t *)blue->data;
    uint8_t *dBase = (uint8_t *)dest->data;
    for(vImagePixelCount y = 0; y < h; ++y) {
        const uint8_t *aRow = aBase + (size_t)y * alpha->rowBytes;
        const uint8_t *rRow = rBase + (size_t)y * red->rowBytes;
        const uint8_t *gRow = gBase + (size_t)y * green->rowBytes;
        const uint8_t *bRow = bBase + (size_t)y * blue->rowBytes;
        uint8_t *dRow = dBase + (size_t)y * dest->rowBytes;
        for(vImagePixelCount x = 0; x < w; ++x) {
            uint8_t *dp = dRow + (size_t)x * 4u;
            dp[0] = aRow[x];
            dp[1] = rRow[x];
            dp[2] = gRow[x];
            dp[3] = bRow[x];
        }
    }
    return kvImageNoError;
}

vImage_Error vImageConvert_ARGB8888toPlanar8(
        const vImage_Buffer *src, const vImage_Buffer *alpha,
        const vImage_Buffer *red, const vImage_Buffer *green,
        const vImage_Buffer *blue, vImage_Flags flags) {
    (void)flags;
    if(!src || !alpha || !red || !green || !blue ||
       !src->data || !alpha->data || !red->data || !green->data || !blue->data) {
        return kvImageNullPointerArgument;
    }
    const vImagePixelCount w = src->width;
    const vImagePixelCount h = src->height;
    if(alpha->width != w || alpha->height != h ||
       red->width != w || red->height != h ||
       green->width != w || green->height != h ||
       blue->width != w || blue->height != h) {
        return kvImageBufferSizeMismatch;
    }
    const uint8_t *sBase = (const uint8_t *)src->data;
    uint8_t *aBase = (uint8_t *)alpha->data;
    uint8_t *rBase = (uint8_t *)red->data;
    uint8_t *gBase = (uint8_t *)green->data;
    uint8_t *bBase = (uint8_t *)blue->data;
    for(vImagePixelCount y = 0; y < h; ++y) {
        const uint8_t *sRow = sBase + (size_t)y * src->rowBytes;
        uint8_t *aRow = aBase + (size_t)y * alpha->rowBytes;
        uint8_t *rRow = rBase + (size_t)y * red->rowBytes;
        uint8_t *gRow = gBase + (size_t)y * green->rowBytes;
        uint8_t *bRow = bBase + (size_t)y * blue->rowBytes;
        for(vImagePixelCount x = 0; x < w; ++x) {
            const uint8_t *sp = sRow + (size_t)x * 4u;
            aRow[x] = sp[0];
            rRow[x] = sp[1];
            gRow[x] = sp[2];
            bRow[x] = sp[3];
        }
    }
    return kvImageNoError;
}

static vImage_Error LC32UnpremultiplyData_AlphaLast8888(
        const vImage_Buffer *src, const vImage_Buffer *dest,
        vImage_Flags flags) {
    (void)flags;
    if(!src || !dest || !src->data || !dest->data) {
        return kvImageNullPointerArgument;
    }
    if(src->width != dest->width || src->height != dest->height) {
        return kvImageBufferSizeMismatch;
    }
    const uint8_t *srcBase = (const uint8_t *)src->data;
    uint8_t *dstBase = (uint8_t *)dest->data;
    for(vImagePixelCount y = 0; y < src->height; ++y) {
        const uint8_t *sRow = srcBase + (size_t)y * src->rowBytes;
        uint8_t *dRow = dstBase + (size_t)y * dest->rowBytes;
        for(vImagePixelCount x = 0; x < src->width; ++x) {
            const uint8_t *sp = sRow + (size_t)x * 4u;
            uint8_t *dp = dRow + (size_t)x * 4u;
            const uint32_t a = sp[3];
            dp[3] = (uint8_t)a;
            if(a == 0) {
                dp[0] = 0;
                dp[1] = 0;
                dp[2] = 0;
            } else {
                const uint32_t half = a / 2u;
                uint32_t c0 = (sp[0] * 255u + half) / a;
                uint32_t c1 = (sp[1] * 255u + half) / a;
                uint32_t c2 = (sp[2] * 255u + half) / a;
                dp[0] = (uint8_t)(c0 > 255u ? 255u : c0);
                dp[1] = (uint8_t)(c1 > 255u ? 255u : c1);
                dp[2] = (uint8_t)(c2 > 255u ? 255u : c2);
            }
        }
    }
    return kvImageNoError;
}

vImage_Error vImagePremultiplyData_RGBA8888(const vImage_Buffer *src,
        const vImage_Buffer *dest, vImage_Flags flags) {
    (void)flags;
    if(!src || !dest || !src->data || !dest->data) {
        return kvImageNullPointerArgument;
    }
    if(src->width != dest->width || src->height != dest->height) {
        return kvImageBufferSizeMismatch;
    }
    const uint8_t *srcBase = (const uint8_t *)src->data;
    uint8_t *dstBase = (uint8_t *)dest->data;
    for(vImagePixelCount y = 0; y < src->height; ++y) {
        const uint8_t *sRow = srcBase + (size_t)y * src->rowBytes;
        uint8_t *dRow = dstBase + (size_t)y * dest->rowBytes;
        for(vImagePixelCount x = 0; x < src->width; ++x) {
            const uint8_t *sp = sRow + (size_t)x * 4u;
            uint8_t *dp = dRow + (size_t)x * 4u;
            const uint32_t a = sp[3];
            dp[0] = (uint8_t)((sp[0] * a + 127u) / 255u);
            dp[1] = (uint8_t)((sp[1] * a + 127u) / 255u);
            dp[2] = (uint8_t)((sp[2] * a + 127u) / 255u);
            dp[3] = (uint8_t)a;
        }
    }
    return kvImageNoError;
}

vImage_Error vImageUnpremultiplyData_RGBA8888(const vImage_Buffer *src,
        const vImage_Buffer *dest, vImage_Flags flags) {
    return LC32UnpremultiplyData_AlphaLast8888(src, dest, flags);
}

#ifndef vImageUnpremultiplyData_BGRA8888
vImage_Error vImageUnpremultiplyData_BGRA8888(const vImage_Buffer *src,
        const vImage_Buffer *dest, vImage_Flags flags) {
    return LC32UnpremultiplyData_AlphaLast8888(src, dest, flags);
}
#endif

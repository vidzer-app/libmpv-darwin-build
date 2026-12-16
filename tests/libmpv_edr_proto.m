// Prototype for HDR (EDR) output through the render API on macOS ("route B"
// in Vidzer's .ai/plans/dolby_vision_gpu_next.md, phase 2).
//
// libmpv's OpenGL render API (gpu-next) renders into an IOSurface-backed FBO
// in 10-bit or half-float format; Metal wraps the same IOSurface and copies it
// into a native CAMetalLayer that asks for EDR, so the system composites the
// HDR picture. No mpv patch is needed: gpu-next queries the format of a
// wrapped FBO itself (libplacebo's gl_fb_query), mpv_opengl_fbo.internal_format
// can stay 0.
//
// Subcommands:
//   check
//     Offscreen. Encodes an HEVC Main10 PQ / BT.2020 clip with four grey bars
//     (100, 203, 1000, 4000 nits) and checks, for hwdec=videotoolbox and no:
//     - target-trc=pq into RGBA16F and RGB10A2 IOSurfaces gives the PQ code
//       values (the system maps PQ to the screen's headroom);
//     - target-trc=linear into RGBA16F keeps values above 1.0, 1.0 = 203 nits
//       (with tone-mapping=clip: mpv's default tone mapping still applies a
//       curve with target-peak=10000);
//     - the 8-bit SDR path (what media_kit's texture does today) stays <= 1.
//     GL only glFlush()es, like the texture path; the readback goes through
//     Metal on the same IOSurface.
//   play <file|url> [options]
//     Plays in a window, prints per second and a summary: mpv drops / avsync,
//     the screen's EDR headroom, present cadence (CAMetalDrawable.presentedTime)
//     and this process's GPU time (ioreg AGXDeviceUserClient accumulatedGPUTime,
//     the same counter Activity Monitor shows).
//       --mode pq|linear|sdr  output: PQ BT.2020 (default), extended linear
//                             BT.2020 (target-peak = 203 * potential headroom),
//                             or 8-bit sRGB like the texture path
//       --fb rgba16f|rgb10a2  IOSurface format for pq / linear (default rgba16f)
//       --screen N            index into NSScreen.screens (default 1, the
//                             secondary screen; clamped)
//       --fill                borderless window covering that screen
//       --fullscreen          native full screen on that screen
//       --guide               on-screen steps for a person at the screen, started
//                             by a click: look at the bars (10 s), change the
//                             brightness (20 s), wait (10 s); shows the headroom
//       --look                like --guide, but only asks which bar matches the
//                             white text (SDR white); a click closes the window
//       --edr-scale NITS      opticalOutputScale of the HDR10 EDR metadata
//                             (default 100: content nits shown as SDR white)
//       --rate-hint FPS       a display link on the view with preferredFrameRateRange
//                             FPS (asks ProMotion for the content's frame rate)
//       --seconds N --start S --hwdec X --no-edr-metadata --sync flush|finish
//       --pace block          present when the blocking render call returns
//                             (default, like the texture path)
//       --pace target         MPV_RENDER_PARAM_BLOCK_FOR_TARGET_TIME=0 and
//                             presentDrawable:atTime: the frame's target_time
//       --pace grid           like target, snapped to the vsync grid of the last
//                             presentedTime; --phase F commits F vsyncs early
//       --pace minduration    present when the blocking render call returns, with
//                             presentDrawable:afterMinimumDuration: the frame
//                             duration (frame pacing on ProMotion screens)
//       --pace display        video-sync=display-resample with report_swap after
//                             each commit; repeats skip rendering and present
//                             the previous IOSurface again (did not keep up)
//     Extra mpv options: EDR_PROTO_MPV_OPTS="key=value,key=value".
//   vsynctest [attime]
//     No mpv: a display link presents a solid colour every second vsync, the
//     same cadence statistics as play. The baseline for what a windowed
//     CAMetalLayer achieves on the machine.
//
// Note: mpv_render_frame_info.target_time is documented in render.h as
// microseconds on the mpv_get_time_us() base, but vo_libmpv fills it with
// vo_frame.pts, which is mp_time_ns() nanoseconds.
//
// Results on an M5 Pro with two 4K 120 Hz screens (2026-12-15) are in the
// Vidzer plan above.
#import <AVFoundation/AVFoundation.h>
#import <AppKit/AppKit.h>
#import <IOSurface/IOSurface.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#import <VideoToolbox/VideoToolbox.h>
#include <dlfcn.h>
#include <mach/mach_time.h>
#include <stdatomic.h>

#include <Mpv/client.h>
#include <Mpv/render_gl.h>
#include <OpenGL/CGLIOSurface.h>
#include <OpenGL/OpenGL.h>
#include <OpenGL/gl3.h>
#include <OpenGL/gl3ext.h>

#define SLOTS 3
#define MAXF 20000

typedef enum { MODE_PQ, MODE_LINEAR, MODE_SDR } out_mode;
typedef enum { FB_RGBA16F, FB_RGB10A2, FB_BGRA8 } fb_format;

static void *get_proc_address(void *ctx, const char *name) {
  (void)ctx;
  static void *gl;
  if (!gl)
    gl = dlopen("/System/Library/Frameworks/OpenGL.framework/OpenGL", RTLD_LAZY);
  return dlsym(gl, name);
}

static double now_ms(void) {
  static mach_timebase_info_data_t tb;
  if (!tb.denom)
    mach_timebase_info(&tb);
  return (double)mach_absolute_time() * tb.numer / tb.denom / 1e6;
}

static const char *mode_name(out_mode m) {
  return m == MODE_PQ ? "pq" : m == MODE_LINEAR ? "linear" : "sdr";
}
static const char *fb_name(fb_format f) {
  return f == FB_RGBA16F ? "rgba16f" : f == FB_RGB10A2 ? "rgb10a2" : "bgra8";
}

static int cmpd(const void *a, const void *b) {
  double x = *(const double *)a, y = *(const double *)b;
  return x < y ? -1 : x > y;
}
static double pct(const double *v, int n, double p) {
  if (n == 0)
    return NAN;
  double *c = malloc(n * sizeof *c);
  memcpy(c, v, n * sizeof *c);
  qsort(c, n, sizeof *c, cmpd);
  double r = c[MIN(n - 1, (int)(p * n))];
  free(c);
  return r;
}
static double avg(const double *v, int n) {
  double s = 0;
  for (int i = 0; i < n; i++)
    s += v[i];
  return n ? s / n : NAN;
}

// ---------- IOSurface + GL FBO + Metal texture ----------

typedef struct {
  IOSurfaceRef surface;
  GLuint tex, fbo;
  id<MTLTexture> mtl;
} slot;

static OSType fb_pixel_format(fb_format f) {
  switch (f) {
  case FB_RGBA16F: return kCVPixelFormatType_64RGBAHalf;           // 'RGhA'
  case FB_RGB10A2: return kCVPixelFormatType_ARGB2101010LEPacked;  // 'l10r'
  default: return kCVPixelFormatType_32BGRA;
  }
}
static MTLPixelFormat fb_mtl_format(fb_format f) {
  switch (f) {
  case FB_RGBA16F: return MTLPixelFormatRGBA16Float;
  case FB_RGB10A2: return MTLPixelFormatBGR10A2Unorm;
  default: return MTLPixelFormatBGRA8Unorm;
  }
}

static BOOL make_slot(slot *s, CGLContextObj cgl, id<MTLDevice> dev, fb_format f, int w, int h) {
  NSDictionary *props = @{
    (id)kIOSurfaceWidth : @(w),
    (id)kIOSurfaceHeight : @(h),
    (id)kIOSurfaceBytesPerElement : @(f == FB_RGBA16F ? 8 : 4),
    (id)kIOSurfacePixelFormat : @(fb_pixel_format(f)),
  };
  s->surface = IOSurfaceCreate((__bridge CFDictionaryRef)props);
  if (!s->surface) {
    printf("FAIL IOSurfaceCreate(%s)\n", fb_name(f));
    return NO;
  }
  glGenTextures(1, &s->tex);
  glBindTexture(GL_TEXTURE_RECTANGLE, s->tex);
  GLenum ifmt, fmt, type;
  switch (f) {
  case FB_RGBA16F: ifmt = GL_RGBA16F, fmt = GL_RGBA, type = GL_HALF_FLOAT; break;
  case FB_RGB10A2: ifmt = GL_RGB10_A2, fmt = GL_BGRA, type = GL_UNSIGNED_INT_2_10_10_10_REV; break;
  default: ifmt = GL_RGBA8, fmt = GL_BGRA, type = GL_UNSIGNED_INT_8_8_8_8_REV; break;
  }
  CGLError err = CGLTexImageIOSurface2D(cgl, GL_TEXTURE_RECTANGLE, ifmt, w, h, fmt, type, s->surface, 0);
  if (err != kCGLNoError) {
    printf("FAIL CGLTexImageIOSurface2D(%s): %s\n", fb_name(f), CGLErrorString(err));
    return NO;
  }
  glBindTexture(GL_TEXTURE_RECTANGLE, 0);
  glGenFramebuffers(1, &s->fbo);
  glBindFramebuffer(GL_FRAMEBUFFER, s->fbo);
  glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_RECTANGLE, s->tex, 0);
  GLenum status = glCheckFramebufferStatus(GL_FRAMEBUFFER);
  glBindFramebuffer(GL_FRAMEBUFFER, 0);
  if (status != GL_FRAMEBUFFER_COMPLETE) {
    printf("FAIL FBO on %s IOSurface incomplete: 0x%x\n", fb_name(f), status);
    return NO;
  }
  MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fb_mtl_format(f)
                                                                               width:w
                                                                              height:h
                                                                           mipmapped:NO];
  d.usage = MTLTextureUsageShaderRead;
  d.storageMode = MTLStorageModeShared;
  s->mtl = [dev newTextureWithDescriptor:d iosurface:s->surface plane:0];
  if (!s->mtl) {
    printf("FAIL Metal texture on %s IOSurface\n", fb_name(f));
    return NO;
  }
  return YES;
}

static void free_slot(slot *s) {
  if (s->fbo)
    glDeleteFramebuffers(1, &s->fbo);
  if (s->tex)
    glDeleteTextures(1, &s->tex);
  if (s->surface)
    CFRelease(s->surface);
  s->mtl = nil;
  *s = (slot){0};
}

static CGLContextObj make_cgl(void) {
  CGLPixelFormatAttribute attributes[] = {
      kCGLPFAOpenGLProfile, (CGLPixelFormatAttribute)kCGLOGLPVersion_3_2_Core,
      kCGLPFAAccelerated, kCGLPFAAllowOfflineRenderers, 0};
  CGLPixelFormatObj pf;
  GLint n;
  CGLContextObj cgl = NULL;
  CGLChoosePixelFormat(attributes, &pf, &n);
  CGLCreateContext(pf, NULL, &cgl);
  CGLReleasePixelFormat(pf);
  return cgl;
}

// media_kit's defaults for its texture, plus the output colour for the mode.
static void set_common_options(mpv_handle *mpv, out_mode m, const char *hwdec, double target_peak) {
  mpv_set_option_string(mpv, "vo", "libmpv");
  mpv_set_option_string(mpv, "hwdec", hwdec);
  mpv_set_option_string(mpv, "scale", "bilinear");
  mpv_set_option_string(mpv, "dscale", "bilinear");
  mpv_set_option_string(mpv, "dither", "no");
  mpv_set_option_string(mpv, "hdr-compute-peak", "no");
  mpv_set_option_string(mpv, "msg-level", "all=error");
  char peak[32];
  snprintf(peak, sizeof peak, "%.0f", target_peak);
  if (m != MODE_SDR) {
    mpv_set_option_string(mpv, "target-trc", m == MODE_PQ ? "pq" : "linear");
    mpv_set_option_string(mpv, "target-prim", "bt.2020");
    mpv_set_option_string(mpv, "target-peak", peak);
  }
  const char *extra = getenv("EDR_PROTO_MPV_OPTS");
  if (extra && *extra) {
    char *copy = strdup(extra), *save = NULL;
    for (char *kv = strtok_r(copy, ",", &save); kv; kv = strtok_r(NULL, ",", &save)) {
      char *eq = strchr(kv, '=');
      if (!eq)
        continue;
      *eq = 0;
      mpv_set_option_string(mpv, kv, eq + 1);
    }
    free(copy);
  }
}

static mpv_render_context *make_render(mpv_handle *mpv) {
  mpv_opengl_init_params gl_init = {.get_proc_address = get_proc_address};
  mpv_render_param params[] = {
      {MPV_RENDER_PARAM_API_TYPE, MPV_RENDER_API_TYPE_OPENGL},
      {MPV_RENDER_PARAM_OPENGL_INIT_PARAMS, &gl_init},
      {MPV_RENDER_PARAM_RENDERER, (void *)"gpu-next"},
      {0}};
  mpv_render_context *r = NULL;
  int e = mpv_render_context_create(&r, mpv, params);
  if (e < 0) {
    printf("FAIL mpv_render_context_create: %s\n", mpv_error_string(e));
    return NULL;
  }
  return r;
}

static void render_into(mpv_render_context *r, slot *s, int w, int h, int block) {
  glBindFramebuffer(GL_FRAMEBUFFER, s->fbo);
  mpv_opengl_fbo fbo = {.fbo = (int)s->fbo, .w = w, .h = h};
  mpv_render_param params[] = {{MPV_RENDER_PARAM_OPENGL_FBO, &fbo},
                               {MPV_RENDER_PARAM_BLOCK_FOR_TARGET_TIME, &block},
                               {0}};
  mpv_render_context_render(r, params);
  glBindFramebuffer(GL_FRAMEBUFFER, 0);
}

// ---------- check: synthetic HDR10 clip, output values ----------

#define CW 1280
#define CH 720
static const double patch_nits[4] = {100, 203, 1000, 4000};

static double pq_oetf(double nits) {
  const double m1 = 0.1593017578125, m2 = 78.84375, c1 = 0.8359375, c2 = 18.8515625,
               c3 = 18.6875;
  double y = pow(nits / 10000.0, m1);
  return pow((c1 + c2 * y) / (1 + c3 * y), m2);
}

// HEVC Main10, PQ / BT.2020: four neutral vertical bars at patch_nits, written
// straight into the encoder's 10-bit limited-range pixel buffers.
static NSURL *write_hdr_clip(void) {
  NSURL *url = [NSURL fileURLWithPath:[NSTemporaryDirectory()
                                          stringByAppendingPathComponent:@"libmpv_edr_proto_clip.mp4"]];
  [NSFileManager.defaultManager removeItemAtURL:url error:nil];
  NSError *error = nil;
  AVAssetWriter *writer = [AVAssetWriter assetWriterWithURL:url fileType:AVFileTypeMPEG4 error:&error];
  if (!writer)
    return nil;
  NSDictionary *settings = @{
    AVVideoCodecKey : AVVideoCodecTypeHEVC,
    AVVideoWidthKey : @CW,
    AVVideoHeightKey : @CH,
    AVVideoColorPropertiesKey : @{
      AVVideoColorPrimariesKey : AVVideoColorPrimaries_ITU_R_2020,
      AVVideoTransferFunctionKey : AVVideoTransferFunction_SMPTE_ST_2084_PQ,
      AVVideoYCbCrMatrixKey : AVVideoYCbCrMatrix_ITU_R_2020,
    },
    AVVideoCompressionPropertiesKey : @{
      AVVideoProfileLevelKey : (__bridge NSString *)kVTProfileLevel_HEVC_Main10_AutoLevel,
      AVVideoMaxKeyFrameIntervalKey : @1,
    },
  };
  AVAssetWriterInput *input = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo
                                                                  outputSettings:settings];
  OSType format = kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange;
  AVAssetWriterInputPixelBufferAdaptor *adaptor = [AVAssetWriterInputPixelBufferAdaptor
      assetWriterInputPixelBufferAdaptorWithAssetWriterInput:input
                                 sourcePixelBufferAttributes:@{
                                   (id)kCVPixelBufferPixelFormatTypeKey : @(format),
                                   (id)kCVPixelBufferWidthKey : @CW,
                                   (id)kCVPixelBufferHeightKey : @CH,
                                 }];
  [writer addInput:input];
  if (![writer startWriting])
    return nil;
  [writer startSessionAtSourceTime:kCMTimeZero];
  uint16_t luma[4];
  for (int i = 0; i < 4; i++)
    luma[i] = (uint16_t)lround(64 + 876 * pq_oetf(patch_nits[i]));
  for (int frame = 0; frame < 30; frame++) {
    while (!input.readyForMoreMediaData)
      [NSThread sleepForTimeInterval:0.005];
    CVPixelBufferRef buffer = NULL;
    CVPixelBufferPoolCreatePixelBuffer(NULL, adaptor.pixelBufferPool, &buffer);
    if (!buffer)
      return nil;
    CVPixelBufferLockBaseAddress(buffer, 0);
    uint8_t *y = CVPixelBufferGetBaseAddressOfPlane(buffer, 0);
    size_t ys = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0);
    uint8_t *c = CVPixelBufferGetBaseAddressOfPlane(buffer, 1);
    size_t cs = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1);
    for (int row = 0; row < CH; row++) {
      uint16_t *p = (uint16_t *)(y + row * ys);
      for (int x = 0; x < CW; x++)
        p[x] = luma[x * 4 / CW] << 6;
    }
    for (int row = 0; row < CH / 2; row++) {
      uint16_t *p = (uint16_t *)(c + row * cs);
      for (int x = 0; x < CW; x++)
        p[x] = 512 << 6;
    }
    CVPixelBufferUnlockBaseAddress(buffer, 0);
    [adaptor appendPixelBuffer:buffer withPresentationTime:CMTimeMake(frame, 30)];
    CVPixelBufferRelease(buffer);
  }
  [input markAsFinished];
  dispatch_semaphore_t done = dispatch_semaphore_create(0);
  [writer finishWritingWithCompletionHandler:^{
    dispatch_semaphore_signal(done);
  }];
  dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
  return writer.status == AVAssetWriterStatusCompleted ? url : nil;
}

// One pixel (R, G, B) read through Metal: GL only flushed, Metal copies the
// IOSurface texture into a shared buffer.
static void read_rgb_metal(id<MTLCommandQueue> q, slot *s, fb_format f, int x, int y, double out[3]) {
  id<MTLBuffer> buf = [q.device newBufferWithLength:8 options:MTLResourceStorageModeShared];
  id<MTLCommandBuffer> cb = [q commandBuffer];
  id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
  [blit copyFromTexture:s->mtl
               sourceSlice:0
               sourceLevel:0
              sourceOrigin:MTLOriginMake(x, y, 0)
                sourceSize:MTLSizeMake(1, 1, 1)
                  toBuffer:buf
         destinationOffset:0
    destinationBytesPerRow:8
  destinationBytesPerImage:8];
  [blit endEncoding];
  [cb commit];
  [cb waitUntilCompleted];
  if (f == FB_RGBA16F) {
    __fp16 *h = buf.contents;
    out[0] = h[0], out[1] = h[1], out[2] = h[2];
  } else if (f == FB_RGB10A2) {
    uint32_t v = *(uint32_t *)buf.contents;  // BGR10A2Unorm: R in the low 10 bits
    out[0] = (v & 1023) / 1023.0, out[1] = ((v >> 10) & 1023) / 1023.0,
    out[2] = ((v >> 20) & 1023) / 1023.0;
  } else {
    uint8_t *b = buf.contents;  // BGRA
    out[0] = b[2] / 255.0, out[1] = b[1] / 255.0, out[2] = b[0] / 255.0;
  }
}

static int failures;

static void check_one(NSURL *clip, out_mode m, fb_format f, const char *hwdec, CGLContextObj cgl,
                      id<MTLCommandQueue> q) {
  mpv_handle *mpv = mpv_create();
  set_common_options(mpv, m, hwdec, 10000);
  // mpv's default tone mapping still bends linear output with target-peak at
  // 10000; clip shows the plain scale (1.0 = 203 nits).
  if (m == MODE_LINEAR)
    mpv_set_option_string(mpv, "tone-mapping", "clip");
  mpv_set_option_string(mpv, "pause", "yes");
  mpv_set_option_string(mpv, "keep-open", "yes");
  mpv_initialize(mpv);
  mpv_render_context *r = make_render(mpv);
  slot s = {0};
  if (!r || !make_slot(&s, cgl, q.device, f, CW, CH)) {
    failures++;
    goto out;
  }
  const char *cmd[] = {"loadfile", clip.path.UTF8String, NULL};
  mpv_command(mpv, cmd);
  BOOL restarted = NO;
  for (int i = 0; i < 400 && !restarted; i++) {
    restarted = mpv_wait_event(mpv, 0.01)->event_id == MPV_EVENT_PLAYBACK_RESTART;
    mpv_render_context_update(r);
    render_into(r, &s, CW, CH, 1);
  }
  for (int k = 0; k < 10; k++) {
    mpv_wait_event(mpv, 0.02);
    mpv_render_context_update(r);
    render_into(r, &s, CW, CH, 1);
  }
  glFlush();  // flush only, like the texture path; Metal reads below
  char *cur = mpv_get_property_string(mpv, "hwdec-current");
  printf("--- mode=%s fb=%s hwdec=%s (current %s) restarted=%d\n", mode_name(m), fb_name(f), hwdec,
         cur ? cur : "-", restarted);
  mpv_free(cur);
  double prev = -1, maxv = 0;
  BOOL monotonic = YES, neutral = YES, expected = YES;
  for (int i = 0; i < 4; i++) {
    double rgb[3];
    read_rgb_metal(q, &s, f, CW * (2 * i + 1) / 8, CH / 2, rgb);
    double expect = m == MODE_PQ ? pq_oetf(patch_nits[i]) : m == MODE_LINEAR ? patch_nits[i] / 203.0 : NAN;
    printf("  %5.0f nits: R %.4f G %.4f B %.4f", patch_nits[i], rgb[0], rgb[1], rgb[2]);
    if (!isnan(expect))
      printf("   expect %.4f", expect);
    printf("\n");
    double tol = 0.01 * MAX(1, rgb[1]);
    neutral &= fabs(rgb[0] - rgb[1]) < tol && fabs(rgb[2] - rgb[1]) < tol;
    monotonic &= rgb[1] > prev;
    prev = rgb[1];
    maxv = MAX(maxv, rgb[1]);
    if (!isnan(expect))
      expected &= fabs(rgb[1] - expect) <= MAX(0.006, 0.02 * expect);
  }
  BOOL ok = restarted && neutral && monotonic && expected;
  if (m == MODE_LINEAR)
    ok = ok && maxv > 1.5;  // extended range not clamped to 1
  if (m == MODE_SDR)
    ok = ok && maxv <= 1.0;
  printf("%s mode=%s fb=%s hwdec=%s (neutral %d, monotonic %d, values as expected %d, max %.3f)\n",
         ok ? "ok" : "FAIL", mode_name(m), fb_name(f), hwdec, neutral, monotonic, expected, maxv);
  failures += !ok;
out:
  free_slot(&s);
  if (r)
    mpv_render_context_free(r);
  mpv_terminate_destroy(mpv);
}

static int run_check(void) {
  NSURL *clip = write_hdr_clip();
  if (!clip) {
    printf("FAIL could not encode the HDR10 clip\n");
    return 1;
  }
  CGLContextObj cgl = make_cgl();
  CGLSetCurrentContext(cgl);
  id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
  id<MTLCommandQueue> q = [dev newCommandQueue];
  const char *hwdecs[] = {"videotoolbox", "no"};
  for (int h = 0; h < 2; h++) {
    check_one(clip, MODE_PQ, FB_RGBA16F, hwdecs[h], cgl, q);
    check_one(clip, MODE_PQ, FB_RGB10A2, hwdecs[h], cgl, q);
    check_one(clip, MODE_LINEAR, FB_RGBA16F, hwdecs[h], cgl, q);
    check_one(clip, MODE_SDR, FB_BGRA8, hwdecs[h], cgl, q);
  }
  printf(failures ? "FAILED %d\n" : "all ok\n", failures);
  return failures ? 1 : 0;
}

// ---------- GPU time per process ----------

// accumulatedGPUTime (ns) of every AGXDeviceUserClient created by pid, from
// ioreg. Properties are sorted, so AppUsage comes before IOUserClientCreator:
// sum per object ("+-o" lines), not per line.
static double gpu_time_ms(int pid) {
  FILE *f = popen("/usr/sbin/ioreg -r -c AGXDeviceUserClient -l", "r");
  if (!f)
    return NAN;
  static char line[1 << 16];
  const char *creator = "\"IOUserClientCreator\" = \"pid ", *usage = "accumulatedGPUTime\"=";
  int block_pid = -1;
  double block = 0, total = 0;
  while (fgets(line, sizeof line, f)) {
    if (strstr(line, "+-o ")) {
      if (block_pid == pid)
        total += block;
      block_pid = -1, block = 0;
      continue;
    }
    char *c = strstr(line, creator);
    if (c)
      block_pid = atoi(c + strlen(creator));
    for (char *t = strstr(line, usage); t; t = strstr(t + 1, usage))
      block += strtod(t + strlen(usage), NULL);
  }
  if (block_pid == pid)
    total += block;
  pclose(f);
  return total / 1e6;
}

static int window_server_pid(void) {
  FILE *f = popen("/usr/bin/pgrep -x WindowServer", "r");
  int pid = -1;
  if (f) {
    if (fscanf(f, "%d", &pid) != 1)
      pid = -1;
    pclose(f);
  }
  return pid;
}

static NSScreen *pick_screen(int index) {
  NSArray<NSScreen *> *screens = NSScreen.screens;
  return screens[MIN((NSUInteger)MAX(0, index), screens.count - 1)];
}

// A window with the given content size centred on screen (or covering it).
static NSWindow *make_window(NSScreen *screen, BOOL fill) {
  NSRect sf = screen.frame;
  NSRect content = fill ? sf : NSMakeRect(NSMidX(sf) - 640, NSMidY(sf) - 360, 1280, 720);
  NSWindowStyleMask style = fill ? NSWindowStyleMaskBorderless
                                 : (NSWindowStyleMaskTitled | NSWindowStyleMaskClosable);
  NSWindow *w = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, content.size.width, content.size.height)
                                            styleMask:style
                                              backing:NSBackingStoreBuffered
                                                defer:NO];
  // Absolute coordinates, so the window lands on the chosen screen.
  [w setFrame:[w frameRectForContentRect:content] display:NO];
  w.backgroundColor = NSColor.blackColor;
  return w;
}

// ---------- play: CAMetalLayer in a window ----------

static struct {
  out_mode mode;
  fb_format fb;
  const char *url, *hwdec;
  double seconds, start, phase, rate_hint, edr_scale;
  int screen;
  BOOL guide, look, fill, fullscreen, edr_metadata, finish, pace_target, pace_display, pace_grid, pace_minduration;
} opt = {
    .mode = MODE_PQ,
    .fb = FB_RGBA16F,
    .hwdec = "videotoolbox",
    .seconds = 20,
    .phase = 0.25,
    .screen = 1,
    .edr_metadata = YES,
    .edr_scale = 100,
};

@interface Player : NSObject
@end

@implementation Player {
  NSWindow *_window;
  CAMetalLayer *_layer;
  id<MTLCommandQueue> _queue;
  CGLContextObj _cgl;
  mpv_handle *_mpv;
  mpv_render_context *_render;
  dispatch_queue_t _renderQueue;
  atomic_bool _pending, _stopped;
  slot _slots[SLOTS];
  int _next, _lastSlot, _w, _h, _wsPid;
  // statistics
  int _rendered, _repeats, _presented, _notPresented, _noDrawable, _resyncs, _leadCount, _lateCommits;
  double _presentedAt[MAXF], _lead[MAXF];
  double _headroomMin, _headroomMax, _avsyncMax, _startedAt, _gpuSelf0, _gpuWs0;
  double _clockOffset, _vsync;
  double _ideal, _frameDur, _vsyncAnchor;  // grid: ideal time, frame duration (s), last presentedTime
  BOOL _playing;
  CADisplayLink *_rateLink;
  NSTextField *_guideLabel;
  double _guideStart;  // ms, 0 until the click
  id _clickMonitor;
  double _guideMin[3], _guideMax[3];  // headroom per step
}

- (void)rateLinkTick:(CADisplayLink *)link {
}

- (void)setup {
  _headroomMin = 1e9;
  NSScreen *screen = pick_screen(opt.screen);
  _window = make_window(screen, opt.fill);
  _window.title = [NSString stringWithFormat:@"libmpv_edr_proto %s %s", mode_name(opt.mode), fb_name(opt.fb)];
  if (!opt.fullscreen) {
    [_window orderFrontRegardless];
    [self setupPlayer:screen];
    return;
  }
  // Native full screen, the way a player is usually watched. The drawable
  // size is only known once the transition is over.
  _window.styleMask |= NSWindowStyleMaskResizable;  // full screen resizes the window
  _window.collectionBehavior = NSWindowCollectionBehaviorFullScreenPrimary;
  [NSApp activateIgnoringOtherApps:YES];
  [_window makeKeyAndOrderFront:nil];
  __block id observer = [NSNotificationCenter.defaultCenter
      addObserverForName:NSWindowDidEnterFullScreenNotification
                  object:_window
                   queue:NSOperationQueue.mainQueue
              usingBlock:^(NSNotification *n) {
                [NSNotificationCenter.defaultCenter removeObserver:observer];
                [self setupPlayer:screen];
              }];
  [_window toggleFullScreen:nil];
}

- (void)setupPlayer:(NSScreen *)screen {
  id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
  _queue = [dev newCommandQueue];
  _layer = [CAMetalLayer layer];
  _layer.device = dev;
  _layer.pixelFormat = fb_mtl_format(opt.fb);
  _layer.framebufferOnly = NO;  // blit target
  _layer.maximumDrawableCount = 3;
  CGFloat scale = _window.backingScaleFactor;
  NSView *view = _window.contentView;
  if (opt.guide) {
    // The video in a subview, the text above it.
    NSView *content = _window.contentView;
    content.wantsLayer = YES;
    view = [[NSView alloc] initWithFrame:content.bounds];
    view.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    [content addSubview:view];
  }
  view.layer = _layer;
  view.wantsLayer = YES;
  if (opt.guide) {
    NSRect b = _window.contentView.bounds;
    _guideLabel = [NSTextField wrappingLabelWithString:@""];
    _guideLabel.frame = NSMakeRect(16, b.size.height - 160, b.size.width - 32, 144);
    _guideLabel.font = [NSFont systemFontOfSize:20];
    _guideLabel.textColor = NSColor.whiteColor;
    _guideLabel.drawsBackground = YES;
    _guideLabel.backgroundColor = [NSColor colorWithWhite:0 alpha:0.75];
    [_window.contentView addSubview:_guideLabel];
    for (int k = 0; k < 3; k++)
      _guideMin[k] = 1e9, _guideMax[k] = 0;
    [NSApp activateIgnoringOtherApps:YES];
    [_window makeKeyAndOrderFront:nil];
    _clickMonitor = [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskLeftMouseDown | NSEventMaskKeyDown
                                                          handler:^NSEvent *(NSEvent *e) {
                                                            if (self->_guideStart == 0) {
                                                              self->_guideStart = now_ms();
                                                              printf("  guide started\n");
                                                            }
                                                            return e;
                                                          }];
  }
  _layer.contentsScale = scale;
  _w = (int)lround(view.bounds.size.width * scale);
  _h = (int)lround(view.bounds.size.height * scale);
  _layer.drawableSize = CGSizeMake(_w, _h);
  if (opt.rate_hint > 0) {
    _rateLink = [view displayLinkWithTarget:self selector:@selector(rateLinkTick:)];
    float r = (float)opt.rate_hint;
    _rateLink.preferredFrameRateRange = CAFrameRateRangeMake(r, r, r);
    [_rateLink addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
  }
  // Set on the main thread before the first frame: the headroom rose at once
  // (media_kit_hdr needs a periodic toggle because MoltenVK sets these on
  // mpv's VO thread).
  if (opt.mode == MODE_PQ) {
    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceITUR_2100_PQ);
    _layer.colorspace = cs;
    CGColorSpaceRelease(cs);
    _layer.wantsExtendedDynamicRangeContent = YES;
    if (opt.edr_metadata)
      _layer.EDRMetadata = [CAEDRMetadata HDR10MetadataWithMinLuminance:0.005
                                                           maxLuminance:1000
                                                     opticalOutputScale:opt.edr_scale];
  } else if (opt.mode == MODE_LINEAR) {
    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceExtendedLinearITUR_2020);
    _layer.colorspace = cs;
    CGColorSpaceRelease(cs);
    _layer.wantsExtendedDynamicRangeContent = YES;
  } else {
    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    _layer.colorspace = cs;
    CGColorSpaceRelease(cs);
  }
  // NSScreen objects get recreated: compare display IDs, not pointers.
  if (![_window.screen.deviceDescription[@"NSScreenNumber"] isEqual:screen.deviceDescription[@"NSScreenNumber"]])
    printf("WARN window landed on %s, not %s\n", _window.screen.localizedName.UTF8String,
           screen.localizedName.UTF8String);

  double potential = screen.maximumPotentialExtendedDynamicRangeColorComponentValue;
  double peak = opt.mode == MODE_LINEAR ? MAX(203, 203 * potential) : 1000;
  printf("screen %s: headroom current %.2f potential %.2f; refresh %.0f-%.0f Hz; drawable %dx%d; target-peak %.0f\n",
         screen.localizedName.UTF8String, screen.maximumExtendedDynamicRangeColorComponentValue,
         potential, 1 / screen.maximumRefreshInterval, 1 / screen.minimumRefreshInterval, _w, _h, peak);

  _cgl = make_cgl();
  CGLSetCurrentContext(_cgl);
  for (int i = 0; i < SLOTS; i++)
    if (!make_slot(&_slots[i], _cgl, dev, opt.fb, _w, _h))
      exit(1);

  _mpv = mpv_create();
  set_common_options(_mpv, opt.mode, opt.hwdec, peak);
  mpv_set_option_string(_mpv, "volume", "0");
  mpv_set_option_string(_mpv, "keep-open", "yes");
  if (opt.pace_display) {
    char fps[32];
    snprintf(fps, sizeof fps, "%ld", (long)screen.maximumFramesPerSecond);
    mpv_set_option_string(_mpv, "video-sync", "display-resample");
    mpv_set_option_string(_mpv, "display-fps-override", fps);
  }
  if (opt.start > 0) {
    char s[32];
    snprintf(s, sizeof s, "%.3f", opt.start);
    mpv_set_option_string(_mpv, "start", s);
  }
  mpv_initialize(_mpv);
  _render = make_render(_mpv);
  if (!_render)
    exit(1);
  CGLSetCurrentContext(NULL);

  // mpv's clock and CACurrentMediaTime are both mach_absolute_time based.
  // target_time is mp_time_ns() nanoseconds (render.h says microseconds).
  _clockOffset = CACurrentMediaTime() - mpv_get_time_ns(_mpv) / 1e9;
  _vsync = 1.0 / MAX(1, screen.maximumFramesPerSecond);
  _wsPid = window_server_pid();
  _renderQueue = dispatch_queue_create("render", DISPATCH_QUEUE_SERIAL);
  mpv_render_context_set_update_callback(_render, update_cb, (__bridge void *)self);
  const char *cmd[] = {"loadfile", opt.url, NULL};
  mpv_command(_mpv, cmd);

  [NSTimer scheduledTimerWithTimeInterval:0.25
                                  repeats:YES
                                    block:^(NSTimer *t) {
                                      [self tick];
                                    }];
}

static void update_cb(void *ctx) {
  [(__bridge Player *)ctx schedule];
}

- (void)schedule {
  if (atomic_exchange(&_pending, true))
    return;
  dispatch_async(_renderQueue, ^{
    atomic_store(&self->_pending, false);
    [self renderFrame];
  });
}

// The present time for --pace target / grid, 0 to present at once.
- (double)plannedPresentTime:(const mpv_render_frame_info *)info {
  if (!(info->flags & MPV_RENDER_FRAME_INFO_PRESENT) || info->target_time <= 0)
    return 0;
  double t = info->target_time / 1e9 + _clockOffset;
  if (!opt.pace_grid)
    return t - _vsync / 2;
  if (_frameDur <= 0) {
    double fps = 0;
    mpv_get_property(_mpv, "container-fps", MPV_FORMAT_DOUBLE, &fps);
    _frameDur = fps > 0 ? 1 / fps : 0;
  }
  // The ideal time advances by whole frame durations; resync when it is more
  // than 10 ms off mpv's target (seeks, clock drift).
  if (_ideal <= 0 || _frameDur <= 0 || fabs(_ideal + _frameDur - t) > 0.010) {
    _ideal = t;
    _resyncs++;
  } else {
    _ideal += _frameDur;
  }
  double anchor = _vsyncAnchor;
  if (anchor <= 0)
    return _ideal - _vsync / 2;
  return anchor + round((_ideal - anchor) / _vsync) * _vsync - _vsync * opt.phase;
}

- (void)renderFrame {
  CGLSetCurrentContext(_cgl);
  if (!(mpv_render_context_update(_render) & MPV_RENDER_UPDATE_FRAME)) {
    CGLSetCurrentContext(NULL);
    return;
  }
  mpv_render_frame_info info = {0};
  mpv_render_context_get_info(_render, (mpv_render_param){MPV_RENDER_PARAM_NEXT_FRAME_INFO, &info});
  if (opt.pace_display && (info.flags & MPV_RENDER_FRAME_INFO_REPEAT) && _rendered > 0) {
    // Same frame for one more vsync: mpv only advances its timing, the
    // previous IOSurface is presented again.
    int skip = 1;
    mpv_opengl_fbo fbo = {.fbo = (int)_slots[_lastSlot].fbo, .w = _w, .h = _h};
    mpv_render_param rp[] = {
        {MPV_RENDER_PARAM_OPENGL_FBO, &fbo}, {MPV_RENDER_PARAM_SKIP_RENDERING, &skip}, {0}};
    mpv_render_context_render(_render, rp);
    CGLSetCurrentContext(NULL);
    _repeats++;
    [self present:_lastSlot isNew:NO at:0];
    return;
  }
  int i = _next;
  _next = (_next + 1) % SLOTS;
  _lastSlot = i;
  double at = opt.pace_target ? [self plannedPresentTime:&info] : 0;
  if (opt.pace_minduration && _frameDur <= 0) {
    double fps = 0;
    mpv_get_property(_mpv, "container-fps", MPV_FORMAT_DOUBLE, &fps);
    _frameDur = fps > 0 ? 1 / fps : 0;
  }
  render_into(_render, &_slots[i], _w, _h, opt.pace_target ? 0 : 1);
  if (opt.finish)
    glFinish();
  else
    glFlush();
  CGLSetCurrentContext(NULL);
  _rendered++;
  [self present:i isNew:YES at:at];
}

- (void)present:(int)i isNew:(BOOL)isNew at:(double)at {
  id<CAMetalDrawable> drawable = [_layer nextDrawable];
  if (!drawable) {
    _noDrawable++;
    if (opt.pace_display)
      mpv_render_context_report_swap(_render);
    return;
  }
  id<MTLCommandBuffer> cb = [_queue commandBuffer];
  id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
  [blit copyFromTexture:_slots[i].mtl toTexture:drawable.texture];
  [blit endEncoding];
  [drawable addPresentedHandler:^(id<MTLDrawable> d) {
    CFTimeInterval t = d.presentedTime;
    if (t <= 0) {
      dispatch_async(dispatch_get_main_queue(), ^{
        self->_notPresented++;
      });
      return;
    }
    self->_vsyncAnchor = t;
    if (isNew)
      dispatch_async(dispatch_get_main_queue(), ^{
        if (self->_presented < MAXF)
          self->_presentedAt[self->_presented] = t * 1000;
        self->_presented++;
      });
  }];
  if (at > 0) {
    double lead = (at - CACurrentMediaTime()) * 1000;
    if (_leadCount < MAXF)
      _lead[_leadCount++] = lead;
    _lateCommits += lead < 0;
    [cb presentDrawable:drawable atTime:at];
  } else if (opt.pace_minduration && _frameDur > 0) {
    [cb presentDrawable:drawable afterMinimumDuration:_frameDur];
  } else {
    [cb presentDrawable:drawable];
  }
  [cb commit];
  // Report the swap right after the commit and let nextDrawable's triple
  // buffering throttle to the refresh rate, like mpv's own swapchains.
  if (opt.pace_display)
    mpv_render_context_report_swap(_render);
}

// Steps for --guide; returns YES once they are over.
- (BOOL)guideTick:(double)h {
  if (opt.look) {
    _guideLabel.stringValue = [NSString
        stringWithFormat:@"下面从左到右：100、203、1000、4000 尼特。\n哪一条和这行白字的亮度最接近？第 3、4 条是否明显更亮？\n看完点一下窗口关闭。　EDR 余量 %.2f", h];
    return _guideStart != 0;
  }
  if (_guideStart == 0) {
    _guideLabel.stringValue = [NSString
        stringWithFormat:@"点一下这个窗口开始。开始后按这里的提示操作，一共 40 秒。\n当前 EDR 余量 %.2f", h];
    return NO;
  }
  double g = (now_ms() - _guideStart) / 1000;
  int step = g < 10 ? 0 : g < 30 ? 1 : 2;
  _guideMin[step] = MIN(_guideMin[step], h);
  _guideMax[step] = MAX(_guideMax[step], h);
  NSString *lines[3] = {
      @"1. 0–10 秒：看灰带。左起第 2 条约等于界面的白，第 3、4 条应明显更亮",
      @"2. 10–30 秒：把亮度调低几格，停几秒，再调回原来的亮度",
      @"3. 30–40 秒：不用操作，窗口会自己关。看完在对话里说一下灰带的样子",
  };
  NSMutableString *text = [NSMutableString stringWithFormat:@"EDR 余量 %.2f　·　第 %d 秒", h, (int)g];
  for (int k = 0; k < 3; k++)
    [text appendFormat:@"\n%@ %@", k == step ? @"▶" : @"　", lines[k]];
  _guideLabel.stringValue = text;
  static int lastSecond = -1;
  if ((int)g != lastSecond) {
    lastSecond = (int)g;
    printf("  guide %2ds step %d headroom %.2f\n", (int)g, step + 1, h);
  }
  return g >= 40;
}

- (void)tick {
  double h = _window.screen.maximumExtendedDynamicRangeColorComponentValue;
  double avsync = 0, tpos = 0;
  int idle = 1;
  mpv_get_property(_mpv, "avsync", MPV_FORMAT_DOUBLE, &avsync);
  mpv_get_property(_mpv, "core-idle", MPV_FORMAT_FLAG, &idle);
  mpv_get_property(_mpv, "time-pos", MPV_FORMAT_DOUBLE, &tpos);
  if (!_playing && !idle && tpos > 0) {
    // Statistics start with playback.
    _playing = YES;
    _startedAt = now_ms();
    _gpuSelf0 = gpu_time_ms(getpid());
    _gpuWs0 = gpu_time_ms(_wsPid);
  }
  if (!_playing)
    return;
  _headroomMin = MIN(_headroomMin, h);
  _headroomMax = MAX(_headroomMax, h);
  _avsyncMax = MAX(_avsyncMax, fabs(avsync));
  double elapsed = (now_ms() - _startedAt) / 1000;
  static int lastSecond = -1;
  if ((int)elapsed != lastSecond) {
    lastSecond = (int)elapsed;
    int64_t drops = 0;
    mpv_get_property(_mpv, "frame-drop-count", MPV_FORMAT_INT64, &drops);
    printf("  t=%2ds pos %.1f headroom %.2f avsync %+.3f drops %lld rendered %d presented %d\n",
           (int)elapsed, tpos, h, avsync, drops, _rendered, _presented);
  }
  if (opt.guide) {
    // Give up waiting for the click after two minutes.
    if ([self guideTick:h] || (_guideStart == 0 && elapsed > 120))
      [self finish];
    return;
  }
  if (elapsed >= opt.seconds)
    [self finish];
}

- (void)finish {
  double gpuSelf = gpu_time_ms(getpid()) - _gpuSelf0, gpuWs = gpu_time_ms(_wsPid) - _gpuWs0;
  double secs = (now_ms() - _startedAt) / 1000;
  atomic_store(&_stopped, true);
  mpv_render_context_set_update_callback(_render, NULL, NULL);
  dispatch_sync(_renderQueue, ^{
                });
  usleep(100000);  // presented handlers still in flight

  int64_t drops = 0, decDrops = 0, delayed = 0, mistimed = 0;
  double fps = 0, containerFps = 0, vsyncJitter = 0, vsyncRatio = 0;
  mpv_get_property(_mpv, "frame-drop-count", MPV_FORMAT_INT64, &drops);
  mpv_get_property(_mpv, "decoder-frame-drop-count", MPV_FORMAT_INT64, &decDrops);
  mpv_get_property(_mpv, "vo-delayed-frame-count", MPV_FORMAT_INT64, &delayed);
  mpv_get_property(_mpv, "mistimed-frame-count", MPV_FORMAT_INT64, &mistimed);
  mpv_get_property(_mpv, "estimated-vf-fps", MPV_FORMAT_DOUBLE, &fps);
  mpv_get_property(_mpv, "container-fps", MPV_FORMAT_DOUBLE, &containerFps);
  mpv_get_property(_mpv, "vsync-jitter", MPV_FORMAT_DOUBLE, &vsyncJitter);
  mpv_get_property(_mpv, "vsync-ratio", MPV_FORMAT_DOUBLE, &vsyncRatio);
  char *hw = mpv_get_property_string(_mpv, "hwdec-current");
  char *gamma = mpv_get_property_string(_mpv, "video-params/gamma");
  char *prim = mpv_get_property_string(_mpv, "video-params/primaries");
  char *w = mpv_get_property_string(_mpv, "video-params/w");
  char *h = mpv_get_property_string(_mpv, "video-params/h");

  // Intervals between presented new frames, against the screen's refresh:
  // late / early = more than half a vsync off the cadence the frame rate allows.
  int n = MIN(_presented, MAXF), ni = 0, late = 0, early = 0;
  double *iv = malloc(MAX(1, n) * sizeof *iv);
  double vsync = 1000.0 / MAX(1, _window.screen.maximumFramesPerSecond);
  double frame = containerFps > 0 ? 1000 / containerFps : 0;
  double hi = ceil(frame / vsync - 1e-6) * vsync + vsync / 2;
  double lo = floor(frame / vsync + 1e-6) * vsync - vsync / 2;
  for (int i = 1; i < n; i++) {
    iv[ni] = _presentedAt[i] - _presentedAt[i - 1];
    late += frame > 0 && iv[ni] > hi;
    early += frame > 0 && iv[ni] < lo;
    ni++;
  }
  // Against the frame duration itself (what a variable refresh screen can hit):
  // spread of the intervals and the share within 1 ms of the frame duration.
  double mean = avg(iv, ni), var = 0;
  int exact = 0;
  for (int i = 0; i < ni; i++) {
    var += (iv[i] - mean) * (iv[i] - mean);
    exact += frame > 0 && fabs(iv[i] - frame) <= 1.0;
  }
  double sd = ni ? sqrt(var / ni) : NAN;
  const char *pace = opt.pace_display ? "display" : opt.pace_grid ? "grid" : opt.pace_target ? "target"
                     : opt.pace_minduration ? "minduration" : "block";
  printf("RESULT pace=%s mode=%s fb=%s sync=%s hwdec=%s video=%sx%s %s/%s fps=%.3f\n", pace,
         mode_name(opt.mode), fb_name(opt.fb), opt.finish ? "finish" : "flush", hw ? hw : "-",
         w ? w : "?", h ? h : "?", gamma ? gamma : "-", prim ? prim : "-", containerFps);
  printf("  drawable %dx%d, %.0fs: rendered %d (+%d repeats), new frames presented %d, "
         "not presented %d, no drawable %d\n",
         _w, _h, secs, _rendered, _repeats, _presented, _notPresented, _noDrawable);
  if (opt.pace_grid)
    printf("  grid: phase %.2f vsync, resyncs %d\n", opt.phase, _resyncs);
  if (opt.pace_target)
    printf("  commit lead ms: p1 %.2f p5 %.2f median %.2f p95 %.2f; committed after planned time %d of %d\n",
           pct(_lead, _leadCount, 0.01), pct(_lead, _leadCount, 0.05), pct(_lead, _leadCount, 0.5),
           pct(_lead, _leadCount, 0.95), _lateCommits, _leadCount);
  if (opt.pace_display)
    printf("  display-sync: mistimed-frame-count %lld vsync-jitter %.4f vsync-ratio %.3f\n", mistimed,
           vsyncJitter, vsyncRatio);
  printf("  GPU time: self %.1f ms/s (%.2f ms per rendered frame), WindowServer %.1f ms/s (whole system)\n",
         gpuSelf / secs, gpuSelf / MAX(1, _rendered), gpuWs / secs);
  printf("  present interval ms avg %.2f p5 %.2f p95 %.2f max %.2f; vsync %.2f: late %d early %d of %d "
         "(%.1f%% off cadence)\n",
         avg(iv, ni), pct(iv, ni, 0.05), pct(iv, ni, 0.95), pct(iv, ni, 1.0), vsync, late, early, ni,
         100.0 * (late + early) / MAX(1, ni));
  printf("  vs frame duration %.2f ms: stddev %.2f ms, within 1 ms %.1f%%\n", frame, sd, 100.0 * exact / MAX(1, ni));
  printf("  mpv frame-drop-count %lld decoder-drops %lld vo-delayed %lld estimated-vf-fps %.2f |avsync| max %.3f\n",
         drops, decDrops, delayed, fps, _avsyncMax);
  if (opt.guide)
    printf("  guide headroom: look %.2f-%.2f, brightness %.2f-%.2f, wait %.2f-%.2f%s\n", _guideMin[0],
           _guideMax[0], _guideMin[1], _guideMax[1], _guideMin[2], _guideMax[2],
           _guideStart == 0 ? " (never started)" : "");
  printf("  screen headroom during playback: min %.2f max %.2f (potential %.2f)\n", _headroomMin,
         _headroomMax, _window.screen.maximumPotentialExtendedDynamicRangeColorComponentValue);
  mpv_free(hw), mpv_free(gamma), mpv_free(prim), mpv_free(w), mpv_free(h);
  free(iv);

  CGLSetCurrentContext(_cgl);
  mpv_render_context_free(_render);
  for (int i = 0; i < SLOTS; i++)
    free_slot(&_slots[i]);
  CGLSetCurrentContext(NULL);
  mpv_terminate_destroy(_mpv);
  exit(0);
}
@end

// ---------- vsynctest: windowed present cadence without mpv ----------

@interface VsyncTest : NSObject
@end

@implementation VsyncTest {
  NSWindow *_w;
  CAMetalLayer *_layer;
  id<MTLCommandQueue> _q;
  CADisplayLink *_link;
  long _ticks;
  int _n;
  double _at[MAXF], _start, _seconds;
  BOOL _atTime;
}

- (instancetype)initWithSeconds:(double)secs atTime:(BOOL)atTime {
  self = [super init];
  _seconds = secs;
  _atTime = atTime;
  _w = make_window(pick_screen(opt.screen), NO);
  id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
  _q = [dev newCommandQueue];
  _layer = [CAMetalLayer layer];
  _layer.device = dev;
  _layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
  NSView *v = _w.contentView;
  v.layer = _layer;
  v.wantsLayer = YES;
  _layer.contentsScale = _w.backingScaleFactor;
  _layer.drawableSize = CGSizeMake(v.bounds.size.width * _w.backingScaleFactor,
                                   v.bounds.size.height * _w.backingScaleFactor);
  [_w orderFrontRegardless];
  printf("vsynctest on %s, %ld Hz, %s\n", _w.screen.localizedName.UTF8String,
         (long)_w.screen.maximumFramesPerSecond,
         atTime ? "presentDrawable:atTime: link.targetTimestamp" : "presentDrawable on every 2nd link callback");
  _link = [v displayLinkWithTarget:self selector:@selector(tick:)];
  [_link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
  _start = CACurrentMediaTime();
  return self;
}

- (void)tick:(CADisplayLink *)link {
  if (CACurrentMediaTime() - _start > _seconds) {
    [self report];
    return;
  }
  if (_ticks++ % 2)
    return;
  id<CAMetalDrawable> d = [_layer nextDrawable];
  if (!d)
    return;
  MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
  rp.colorAttachments[0].texture = d.texture;
  rp.colorAttachments[0].loadAction = MTLLoadActionClear;
  double c = (_ticks / 2) % 2 ? 0.8 : 0.2;
  rp.colorAttachments[0].clearColor = MTLClearColorMake(c, c, c, 1);
  id<MTLCommandBuffer> cb = [_q commandBuffer];
  [[cb renderCommandEncoderWithDescriptor:rp] endEncoding];
  [d addPresentedHandler:^(id<MTLDrawable> dd) {
    double t = dd.presentedTime;
    if (t > 0)
      dispatch_async(dispatch_get_main_queue(), ^{
        if (self->_n < MAXF)
          self->_at[self->_n++] = t * 1000;
      });
  }];
  if (_atTime)
    [cb presentDrawable:d atTime:link.targetTimestamp];
  else
    [cb presentDrawable:d];
  [cb commit];
}

- (void)report {
  [_link invalidate];
  double vsync = 1000.0 / _w.screen.maximumFramesPerSecond, frame = 2 * vsync;
  int late = 0, early = 0, ni = 0;
  double *iv = malloc(MAX(1, _n) * sizeof *iv);
  for (int i = 1; i < _n; i++) {
    iv[ni] = _at[i] - _at[i - 1];
    late += iv[ni] > frame + vsync / 2;
    early += iv[ni] < frame - vsync / 2;
    ni++;
  }
  printf("RESULT vsynctest: presented %d; interval ms avg %.2f p5 %.2f p95 %.2f; late %d early %d of %d "
         "(%.1f%% off cadence)\n",
         _n, avg(iv, ni), pct(iv, ni, 0.05), pct(iv, ni, 0.95), late, early, ni,
         100.0 * (late + early) / MAX(1, ni));
  free(iv);
  exit(0);
}
@end

static int usage(void) {
  fprintf(stderr, "usage: libmpv_edr_proto check | play <file|url> [options] | vsynctest [attime]\n"
                  "       (see the comment at the top of libmpv_edr_proto.m)\n");
  return 2;
}

int main(int argc, char **argv) {
  setvbuf(stdout, NULL, _IONBF, 0);
  @autoreleasepool {
    if (argc < 2)
      return usage();
    if (!strcmp(argv[1], "check"))
      return run_check();
    BOOL play = !strcmp(argv[1], "play") && argc >= 3;
    BOOL vsynctest = !strcmp(argv[1], "vsynctest");
    if (!play && !vsynctest)
      return usage();
    for (int i = play ? 3 : 2; i < argc; i++) {
      const char *a = argv[i], *v = i + 1 < argc ? argv[i + 1] : "";
      if (!strcmp(a, "--mode"))
        opt.mode = !strcmp(v, "linear") ? MODE_LINEAR : !strcmp(v, "sdr") ? MODE_SDR : MODE_PQ, i++;
      else if (!strcmp(a, "--fb"))
        opt.fb = !strcmp(v, "rgb10a2") ? FB_RGB10A2 : FB_RGBA16F, i++;
      else if (!strcmp(a, "--seconds"))
        opt.seconds = atof(v), i++;
      else if (!strcmp(a, "--start"))
        opt.start = atof(v), i++;
      else if (!strcmp(a, "--hwdec"))
        opt.hwdec = v, i++;
      else if (!strcmp(a, "--screen"))
        opt.screen = atoi(v), i++;
      else if (!strcmp(a, "--phase"))
        opt.phase = atof(v), i++;
      else if (!strcmp(a, "--sync"))
        opt.finish = !strcmp(v, "finish"), i++;
      else if (!strcmp(a, "--pace")) {
        opt.pace_target = !strcmp(v, "target") || !strcmp(v, "grid");
        opt.pace_grid = !strcmp(v, "grid");
        opt.pace_display = !strcmp(v, "display");
        opt.pace_minduration = !strcmp(v, "minduration");
        i++;
      } else if (!strcmp(a, "--fill"))
        opt.fill = YES;
      else if (!strcmp(a, "--fullscreen"))
        opt.fullscreen = YES;
      else if (!strcmp(a, "--guide"))
        opt.guide = YES;
      else if (!strcmp(a, "--look"))
        opt.guide = opt.look = YES;
      else if (!strcmp(a, "--edr-scale"))
        opt.edr_scale = atof(v), i++;
      else if (!strcmp(a, "--rate-hint"))
        opt.rate_hint = atof(v), i++;
      else if (!strcmp(a, "--no-edr-metadata"))
        opt.edr_metadata = NO;
    }
    if (opt.mode == MODE_SDR)
      opt.fb = FB_BGRA8;
    [NSApplication sharedApplication];
    [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
    if (vsynctest) {
      VsyncTest *t = [[VsyncTest alloc] initWithSeconds:10 atTime:argc >= 3 && !strcmp(argv[2], "attime")];
      (void)t;
    } else {
      opt.url = argv[2];
      [[Player new] setup];
    }
    [NSApp run];
  }
  return 0;
}

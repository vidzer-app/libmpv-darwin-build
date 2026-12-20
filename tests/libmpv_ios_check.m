// Check for the iOS libmpv build used by Vidzer (media_kit, render API on EAGL).
//
// Runs in the iOS simulator (tests/libmpv_ios_check.sh). For each renderer
// (gpu-next, then the legacy gpu):
// - an OpenGL ES 3 render context can be created on an EAGL context, the way
//   media_kit_video's TextureHW does it;
// - OSD text is drawn, and a short line drawn after a long one matches a fresh
//   render (Apple's GL drops PBO uploads with GL_UNPACK_ROW_LENGTH, see
//   patches/libplacebo-fix-apple-gl-pbo-row-length.patch);
// - a BGRA overlay, the format of image subtitles, is drawn in the right
//   colours (no bgra8 texture format on iOS GLES: the first one used to crash,
//   see patches/mpv-gpu-next-bgra-overlay-fallback.patch);
// - an H.264 clip encoded here with VideoToolbox plays through the ios-gl
//   hwdec interop (hwdec-current=videotoolbox) and through software decoding,
//   with the right colours on both halves of the frame
//   (patches/mpv-ios-gl-regular-texture-formats.patch);
// - a 10-bit HEVC HDR10 clip (PQ, BT.2020) decoded by VideoToolbox comes out
//   as NV12 (patches/ffmpeg-fix-ios-hdr-texture.patch; P010 cannot be mapped
//   without 16-bit UNORM textures, and with the BGRA it used to be Dolby
//   Vision Profile 5 cannot be reshaped) and looks the same as the software
//   decoded one after tone mapping, with zero-copy and with copy-back,
//   and the software decoded one is right at all (10-bit planes are integer
//   textures here, see patches/libplacebo-gles-half-float-fbo.patch).
// - gpu-next maps that HDR10 clip to the same SDR colours as on macOS (the
//   gamut mapping LUT, patches/libplacebo-gles-gamut-lut-float.patch).
// Finally mpv_terminate_destroy() must return.
#import <AVFoundation/AVFoundation.h>
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>
#import <OpenGLES/EAGL.h>
#import <OpenGLES/ES3/gl.h>
#import <VideoToolbox/VideoToolbox.h>
#include <dlfcn.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <Mpv/client.h>
#include <Mpv/render_gl.h>

#define W 640
#define H 360

static int failures;

static void report(BOOL ok, NSString *what) {
  printf("%s %s\n", ok ? "ok" : "FAIL", what.UTF8String);
  failures += !ok;
}

static void *get_proc_address(void *ctx, const char *name) {
  (void)ctx;
  // Same lookup as media_kit_video's TextureHW.getProcAddress.
  CFStringRef symbol = CFStringCreateWithCString(kCFAllocatorDefault, name, kCFStringEncodingASCII);
  CFBundleRef bundle = CFBundleGetBundleWithIdentifier(CFSTR("com.apple.opengles"));
  void *address = CFBundleGetFunctionPointerForName(bundle, symbol);
  CFRelease(symbol);
  return address;
}

// Left half red, right half blue: two seconds at 30 fps, every frame an IDR.
static NSURL *write_clip(void) {
  NSURL *url = [NSURL fileURLWithPath:[NSTemporaryDirectory()
                                          stringByAppendingPathComponent:@"libmpv_ios_check.mp4"]];
  [NSFileManager.defaultManager removeItemAtURL:url error:nil];
  NSError *error = nil;
  AVAssetWriter *writer = [AVAssetWriter assetWriterWithURL:url fileType:AVFileTypeMPEG4 error:&error];
  if (!writer)
    return nil;
  NSDictionary *settings = @{
    AVVideoCodecKey : AVVideoCodecTypeH264,
    AVVideoWidthKey : @W,
    AVVideoHeightKey : @H,
    AVVideoColorPropertiesKey : @{
      AVVideoColorPrimariesKey : AVVideoColorPrimaries_ITU_R_709_2,
      AVVideoTransferFunctionKey : AVVideoTransferFunction_ITU_R_709_2,
      AVVideoYCbCrMatrixKey : AVVideoYCbCrMatrix_ITU_R_709_2,
    },
    AVVideoCompressionPropertiesKey : @{AVVideoMaxKeyFrameIntervalKey : @1},
  };
  AVAssetWriterInput *input = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo
                                                                  outputSettings:settings];
  input.expectsMediaDataInRealTime = NO;
  AVAssetWriterInputPixelBufferAdaptor *adaptor = [AVAssetWriterInputPixelBufferAdaptor
      assetWriterInputPixelBufferAdaptorWithAssetWriterInput:input
                                 sourcePixelBufferAttributes:@{
                                   (id)kCVPixelBufferPixelFormatTypeKey : @(kCVPixelFormatType_32BGRA),
                                   (id)kCVPixelBufferWidthKey : @W,
                                   (id)kCVPixelBufferHeightKey : @H,
                                 }];
  [writer addInput:input];
  if (![writer startWriting])
    return nil;
  [writer startSessionAtSourceTime:kCMTimeZero];
  for (int frame = 0; frame < 60; frame++) {
    while (!input.readyForMoreMediaData)
      [NSThread sleepForTimeInterval:0.005];
    CVPixelBufferRef buffer = NULL;
    CVPixelBufferPoolCreatePixelBuffer(NULL, adaptor.pixelBufferPool, &buffer);
    if (!buffer)
      return nil;
    CVPixelBufferLockBaseAddress(buffer, 0);
    uint8_t *base = CVPixelBufferGetBaseAddress(buffer);
    size_t stride = CVPixelBufferGetBytesPerRow(buffer);
    for (int y = 0; y < H; y++) {
      uint8_t *row = base + y * stride;
      for (int x = 0; x < W; x++) {
        BOOL left = x < W / 2;
        row[x * 4 + 0] = left ? 0 : 255;  // B
        row[x * 4 + 1] = 0;               // G
        row[x * 4 + 2] = left ? 255 : 0;  // R
        row[x * 4 + 3] = 255;
      }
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

// HEVC Main10, PQ / BT.2020: two flat halves given as 10-bit limited-range
// Y'CbCr, written straight into the encoder's pixel buffers.
static NSURL *write_hdr_clip(void) {
  NSURL *url = [NSURL fileURLWithPath:[NSTemporaryDirectory()
                                          stringByAppendingPathComponent:@"libmpv_ios_check_hdr.mp4"]];
  [NSFileManager.defaultManager removeItemAtURL:url error:nil];
  NSError *error = nil;
  AVAssetWriter *writer = [AVAssetWriter assetWriterWithURL:url fileType:AVFileTypeMPEG4 error:&error];
  if (!writer)
    return nil;
  NSDictionary *settings = @{
    AVVideoCodecKey : AVVideoCodecTypeHEVC,
    AVVideoWidthKey : @W,
    AVVideoHeightKey : @H,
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
  input.expectsMediaDataInRealTime = NO;
  OSType format = kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange;
  AVAssetWriterInputPixelBufferAdaptor *adaptor = [AVAssetWriterInputPixelBufferAdaptor
      assetWriterInputPixelBufferAdaptorWithAssetWriterInput:input
                                 sourcePixelBufferAttributes:@{
                                   (id)kCVPixelBufferPixelFormatTypeKey : @(format),
                                   (id)kCVPixelBufferWidthKey : @W,
                                   (id)kCVPixelBufferHeightKey : @H,
                                 }];
  if (![writer canAddInput:input])
    return nil;
  [writer addInput:input];
  if (![writer startWriting])
    return nil;
  [writer startSessionAtSourceTime:kCMTimeZero];
  const uint16_t left[3] = {520, 420, 700}, right[3] = {300, 650, 450};  // Y, Cb, Cr
  for (int frame = 0; frame < 30; frame++) {
    while (!input.readyForMoreMediaData)
      [NSThread sleepForTimeInterval:0.005];
    CVPixelBufferRef buffer = NULL;
    CVPixelBufferPoolCreatePixelBuffer(NULL, adaptor.pixelBufferPool, &buffer);
    if (!buffer || CVPixelBufferGetPixelFormatType(buffer) != format)
      return nil;
    CVPixelBufferLockBaseAddress(buffer, 0);
    uint8_t *luma = CVPixelBufferGetBaseAddressOfPlane(buffer, 0);
    size_t luma_stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0);
    uint8_t *chroma = CVPixelBufferGetBaseAddressOfPlane(buffer, 1);
    size_t chroma_stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1);
    for (int y = 0; y < H; y++) {
      uint16_t *row = (uint16_t *)(luma + y * luma_stride);
      for (int x = 0; x < W; x++)
        row[x] = (x < W / 2 ? left : right)[0] << 6;
    }
    for (int y = 0; y < H / 2; y++) {
      uint16_t *row = (uint16_t *)(chroma + y * chroma_stride);
      for (int x = 0; x < W / 2; x++) {
        const uint16_t *c = x < W / 4 ? left : right;
        row[x * 2] = c[1] << 6;
        row[x * 2 + 1] = c[2] << 6;
      }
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

// Extra mpv options for play_first_frame(), NULL terminated.
static const char *extra_options[8];

typedef struct {
  mpv_handle *mpv;
  mpv_render_context *render;
  GLuint tex, fbo;
} player;

static BOOL open_player(player *p, const char *renderer, const char **options) {
  *p = (player){0};
  p->mpv = mpv_create();
  mpv_set_option_string(p->mpv, "vo", "libmpv");
  mpv_set_option_string(p->mpv, "msg-level", "all=error");
  for (int i = 0; options && options[i]; i += 2)
    mpv_set_option_string(p->mpv, options[i], options[i + 1]);
  int r = mpv_initialize(p->mpv);
  if (r < 0) {
    printf("mpv_initialize: %s\n", mpv_error_string(r));
    return NO;
  }
  mpv_opengl_init_params gl_init = {.get_proc_address = get_proc_address};
  mpv_render_param params[] = {
      {MPV_RENDER_PARAM_API_TYPE, MPV_RENDER_API_TYPE_OPENGL},
      {MPV_RENDER_PARAM_OPENGL_INIT_PARAMS, &gl_init},
      {MPV_RENDER_PARAM_RENDERER, (void *)renderer},
      {0}};
  r = mpv_render_context_create(&p->render, p->mpv, params);
  if (r < 0) {
    printf("mpv_render_context_create(%s): %s\n", renderer, mpv_error_string(r));
    return NO;
  }
  glGenTextures(1, &p->tex);
  glBindTexture(GL_TEXTURE_2D, p->tex);
  glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA8, W, H, 0, GL_RGBA, GL_UNSIGNED_BYTE, NULL);
  glGenFramebuffers(1, &p->fbo);
  glBindFramebuffer(GL_FRAMEBUFFER, p->fbo);
  glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, p->tex, 0);
  return YES;
}

static void render_frame(player *p) {
  mpv_opengl_fbo target = {.fbo = (int)p->fbo, .w = W, .h = H};
  int flip = 1;
  mpv_render_param params[] = {
      {MPV_RENDER_PARAM_OPENGL_FBO, &target}, {MPV_RENDER_PARAM_FLIP_Y, &flip}, {0}};
  mpv_render_context_update(p->render);
  glBindFramebuffer(GL_FRAMEBUFFER, p->fbo);
  mpv_render_context_render(p->render, params);
}

static unsigned char *read_frame(player *p) {
  glFinish();
  unsigned char *pixels = malloc(W * H * 4);
  glBindFramebuffer(GL_FRAMEBUFFER, p->fbo);
  glReadPixels(0, 0, W, H, GL_RGBA, GL_UNSIGNED_BYTE, pixels);
  return pixels;
}

static void close_player(player *p) {
  if (p->fbo)
    glDeleteFramebuffers(1, &p->fbo);
  if (p->tex)
    glDeleteTextures(1, &p->tex);
  if (p->render)
    mpv_render_context_free(p->render);
  if (p->mpv)
    mpv_terminate_destroy(p->mpv);
}

// Shows each text in turn and returns the frame rendered for the last one.
static unsigned char *render_texts(const char *renderer, const char **texts, int count) {
  const char *options[] = {"idle", "yes", "osd-duration", "100000", NULL};
  player p;
  unsigned char *pixels = NULL;
  if (open_player(&p, renderer, options)) {
    // vo_libmpv needs the render context, so only ask for the window now.
    mpv_set_property_string(p.mpv, "force-window", "yes");
    for (int i = 0; i < count; i++) {
      const char *cmd[] = {"show-text", texts[i], "100000", NULL};
      mpv_command(p.mpv, cmd);
      for (int k = 0; k < 10; k++) {
        mpv_wait_event(p.mpv, 0.02);
        render_frame(&p);
      }
    }
    pixels = read_frame(&p);
  }
  close_player(&p);
  return pixels;
}

static int bright_pixels(const unsigned char *p) {
  int n = 0;
  for (int i = 0; i < W * H * 4; i += 4)
    n += p[i] > 200 && p[i + 1] > 200 && p[i + 2] > 200;
  return n;
}

static int differing_pixels(const unsigned char *a, const unsigned char *b) {
  int n = 0;
  for (int i = 0; i < W * H * 4; i += 4)
    n += abs(a[i] - b[i]) + abs(a[i + 1] - b[i + 1]) + abs(a[i + 2] - b[i + 2]) > 30;
  return n;
}

static void check_osd(const char *renderer) {
  const char *long_line =
      "We need a better way to measure my intellectual inferiority by comparison.";
  const char *short_line = "Okay.";
  const char *sequence[] = {long_line, short_line};
  const char *fresh[] = {short_line};
  unsigned char *first = render_texts(renderer, sequence, 1);
  unsigned char *after = render_texts(renderer, sequence, 2);
  unsigned char *alone = render_texts(renderer, fresh, 1);
  if (!first || !after || !alone) {
    report(NO, [NSString stringWithFormat:@"%s: could not render OSD", renderer]);
  } else {
    int drawn = bright_pixels(first);
    report(drawn > 300, [NSString stringWithFormat:@"%s: OSD text drawn (%d bright pixels)",
                                                   renderer, drawn]);
    int stale = differing_pixels(after, alone);
    report(stale == 0,
           [NSString stringWithFormat:@"%s: short line after a long one matches a fresh render "
                                      @"(%d pixels differ)",
                                      renderer, stale]);
  }
  free(first);
  free(after);
  free(alone);
}

// An overlay in BGRA, the format of image subtitles (PGS, VobSub) and of
// overlay-add: left half red, right half blue. On iOS gpu-next has no bgra8
// texture format, and the first such overlay crashed in pl_tex_recreate()
// (patches/mpv-gpu-next-bgra-overlay-fallback.patch uploads it as rgba8 with
// red and blue swapped). The overlay straddles the middle row, so the row
// order of the readback doesn't matter.
#define OW 64
#define OH 64
static unsigned char overlay_bgra[OW * OH * 4];

static unsigned char *render_bgra_overlay(const char *renderer) {
  for (int y = 0; y < OH; y++) {
    for (int x = 0; x < OW; x++) {
      unsigned char *px = overlay_bgra + (y * OW + x) * 4;
      int red = x < OW / 2;
      px[0] = red ? 0 : 255;  // B
      px[1] = 0;              // G
      px[2] = red ? 255 : 0;  // R
      px[3] = 255;            // A
    }
  }
  const char *options[] = {"idle", "yes", NULL};
  player p;
  unsigned char *pixels = NULL;
  if (open_player(&p, renderer, options)) {
    mpv_set_property_string(p.mpv, "force-window", "yes");
    char addr[32], x[16], y[16];
    snprintf(addr, sizeof(addr), "&%llu", (unsigned long long)(uintptr_t)overlay_bgra);
    snprintf(x, sizeof(x), "%d", W / 2 - OW / 2);
    snprintf(y, sizeof(y), "%d", H / 2 - OH / 2);
    const char *cmd[] = {"overlay-add", "0", x, y, addr, "0", "bgra", "64", "64", "256", NULL};
    mpv_command(p.mpv, cmd);
    for (int k = 0; k < 10; k++) {
      mpv_wait_event(p.mpv, 0.02);
      render_frame(&p);
    }
    pixels = read_frame(&p);
  }
  close_player(&p);
  return pixels;
}

static void check_bgra_overlay(const char *renderer) {
  unsigned char *pixels = render_bgra_overlay(renderer);
  if (!pixels) {
    report(NO, [NSString stringWithFormat:@"%s: could not render a BGRA overlay", renderer]);
    return;
  }
  const unsigned char *l = pixels + ((H / 2) * W + W / 2 - OW / 4) * 4;
  const unsigned char *r = pixels + ((H / 2) * W + W / 2 + OW / 4) * 4;
  int ok = l[0] > 200 && l[1] < 60 && l[2] < 60 && r[2] > 200 && r[0] < 60 && r[1] < 60;
  report(ok, [NSString stringWithFormat:@"%s: BGRA overlay colours left=(%d,%d,%d) right=(%d,%d,%d)",
                                       renderer, l[0], l[1], l[2], r[0], r[1], r[2]]);
  free(pixels);
}

// Plays the clip paused on its first frame and returns the rendered frame,
// or NULL when playback did not start.
static unsigned char *play_first_frame(const char *renderer, NSURL *clip, const char *hwdec,
                                       NSString *label) {
  const char *options[16] = {"hwdec", hwdec, "pause", "yes", "keep-open", "yes"};
  int count = 6;
  for (int i = 0; extra_options[i]; i++)
    options[count++] = extra_options[i];
  options[count] = NULL;
  player p;
  if (!open_player(&p, renderer, options)) {
    report(NO, [label stringByAppendingString:@": could not open player"]);
    close_player(&p);
    return NULL;
  }
  const char *cmd[] = {"loadfile", clip.path.UTF8String, NULL};
  mpv_command(p.mpv, cmd);
  BOOL restarted = NO;
  for (int i = 0; i < 400 && !restarted; i++) {
    mpv_event *event = mpv_wait_event(p.mpv, 0.01);
    restarted = event->event_id == MPV_EVENT_PLAYBACK_RESTART;
    render_frame(&p);
  }
  for (int k = 0; k < 10; k++) {
    mpv_wait_event(p.mpv, 0.02);
    render_frame(&p);
  }
  char *current = mpv_get_property_string(p.mpv, "hwdec-current");
  BOOL hardware = strcmp(hwdec, "no") != 0;
  BOOL decoderOk = hardware ? (current && strcmp(current, hwdec) == 0)
                            : (!current || strcmp(current, "no") == 0);
  char *hw_format = mpv_get_property_string(p.mpv, "video-params/hw-pixelformat");
  if (strcmp(hwdec, "videotoolbox") == 0)
    decoderOk = decoderOk && hw_format && strcmp(hw_format, "nv12") == 0;
  if (strcmp(hwdec, "videotoolbox-copy") == 0) {
    char *format = mpv_get_property_string(p.mpv, "video-params/pixelformat");
    decoderOk = decoderOk && format && strcmp(format, "nv12") == 0;
    mpv_free(format);
  }
  char *gamma = mpv_get_property_string(p.mpv, "video-params/gamma");
  report(restarted && decoderOk,
         [NSString stringWithFormat:@"%@: playback started, hwdec-current=%s (%s, %s)", label,
                                    current ? current : "(none)",
                                    hw_format ? hw_format : "-", gamma ? gamma : "-"]);
  mpv_free(current);
  mpv_free(hw_format);
  mpv_free(gamma);
  unsigned char *pixels = restarted && decoderOk ? read_frame(&p) : NULL;
  close_player(&p);
  return pixels;
}

static void check_video(const char *renderer, NSURL *clip, const char *hwdec) {
  NSString *label = [NSString stringWithFormat:@"%s hwdec=%s", renderer, hwdec];
  unsigned char *pixels = play_first_frame(renderer, clip, hwdec, label);
  if (!pixels)
    return;
  const unsigned char *left = pixels + ((H / 2) * W + W / 4) * 4;
  const unsigned char *right = pixels + ((H / 2) * W + 3 * W / 4) * 4;
  BOOL red = left[0] > 180 && left[1] < 70 && left[2] < 70;
  BOOL blue = right[0] < 70 && right[1] < 70 && right[2] > 180;
  report(red && blue, [NSString stringWithFormat:@"%@: colours left=(%d,%d,%d) right=(%d,%d,%d)",
                                                 label, left[0], left[1], left[2], right[0],
                                                 right[1], right[2]]);
  free(pixels);
}

// Compares the hardware decoded first frame with the software decoded one.
static void compare_hdr(const char *renderer, unsigned char *hw, unsigned char *sw,
                        const char *what) {
  if (hw && sw) {
    int worst = 0;
    NSMutableString *detail = [NSMutableString string];
    for (int side = 0; side < 2; side++) {
      size_t offset = ((H / 2) * W + (side ? 3 * W / 4 : W / 4)) * 4;
      for (int c = 0; c < 3; c++)
        worst = MAX(worst, abs(hw[offset + c] - sw[offset + c]));
      [detail appendFormat:@" %s hw=(%d,%d,%d) sw=(%d,%d,%d)", side ? "right" : "left",
                           hw[offset], hw[offset + 1], hw[offset + 2], sw[offset],
                           sw[offset + 1], sw[offset + 2]];
    }
    report(worst <= 12, [NSString stringWithFormat:@"%s HDR10: %s matches software "
                                                   @"(max diff %d)%@",
                                                   renderer, what, worst, detail]);
  }
}

// Without tone mapping (target PQ / BT.2020) the software decoded frame must
// show the encoded Y'CbCr converted with the BT.2020 matrix.
static void check_hdr_software_values(const char *renderer, NSURL *clip) {
  extra_options[0] = "target-trc";
  extra_options[1] = "pq";
  extra_options[2] = "target-prim";
  extra_options[3] = "bt.2020";
  extra_options[4] = NULL;
  NSString *label = [NSString stringWithFormat:@"%s HDR10 hwdec=no, no tone mapping", renderer];
  unsigned char *sw = play_first_frame(renderer, clip, "no", label);
  extra_options[0] = NULL;
  if (!sw)
    return;
  // left Y'CbCr 520/420/700, right 300/650/450 (10-bit, limited range)
  const int expected[2][3] = {{212, 106, 83}, {43, 72, 143}};
  int worst = 0;
  for (int side = 0; side < 2; side++) {
    size_t offset = ((H / 2) * W + (side ? 3 * W / 4 : W / 4)) * 4;
    for (int c = 0; c < 3; c++)
      worst = MAX(worst, abs(sw[offset + c] - expected[side][c]));
  }
  report(worst <= 8, [NSString stringWithFormat:@"%@: values as encoded (max diff %d)", label,
                                                worst]);
  free(sw);
}

// gpu-next maps HDR to SDR with a gamut mapping 3D LUT. libplacebo wanted a
// 16-bit UNORM texture for it, which iOS GLES doesn't have, and silently fell
// back to showing the BT.2020 values as BT.709 (washed out, the left half's
// red turned pink). The expected colours are what gpu-next renders for the
// same clip on macOS (patches/libplacebo-gles-gamut-lut-float.patch).
static void check_hdr_sdr_colours(unsigned char *pixels) {
  if (!pixels)
    return;
  static const int expect_left[3] = {241, 63, 41}, expect_right[3] = {0, 36, 146};
  const unsigned char *l = pixels + ((H / 2) * W + W / 4) * 4;
  const unsigned char *r = pixels + ((H / 2) * W + 3 * W / 4) * 4;
  int worst = 0;
  for (int c = 0; c < 3; c++) {
    worst = MAX(worst, abs(l[c] - expect_left[c]));
    worst = MAX(worst, abs(r[c] - expect_right[c]));
  }
  report(worst <= 10,
         [NSString stringWithFormat:@"gpu-next HDR10: SDR colours left=(%d,%d,%d) right=(%d,%d,%d) "
                                    @"like macOS (max diff %d)",
                                    l[0], l[1], l[2], r[0], r[1], r[2], worst]);
}

static void check_hdr_video(const char *renderer, NSURL *clip) {
  NSString *sw_label = [NSString stringWithFormat:@"%s HDR10 hwdec=no", renderer];
  unsigned char *sw = play_first_frame(renderer, clip, "no", sw_label);
  if (strcmp(renderer, "gpu-next") == 0)
    check_hdr_sdr_colours(sw);
  const char *hwdecs[] = {"videotoolbox", "videotoolbox-copy"};
  for (int i = 0; i < 2; i++) {
    NSString *label = [NSString stringWithFormat:@"%s HDR10 hwdec=%s", renderer, hwdecs[i]];
    unsigned char *hw = play_first_frame(renderer, clip, hwdecs[i], label);
    compare_hdr(renderer, hw, sw, hwdecs[i]);
    free(hw);
  }
  free(sw);
  check_hdr_software_values(renderer, clip);
}

int main(void) {
  @autoreleasepool {
    setvbuf(stdout, NULL, _IONBF, 0);
    EAGLContext *context = [[EAGLContext alloc] initWithAPI:kEAGLRenderingAPIOpenGLES3];
    if (!context || ![EAGLContext setCurrentContext:context]) {
      printf("FAIL EAGL context (OpenGL ES 3)\n");
      return 1;
    }
    printf("GL_RENDERER %s, GL_VERSION %s\n", glGetString(GL_RENDERER), glGetString(GL_VERSION));

    NSURL *clip = write_clip();
    report(clip != nil, @"H.264 clip encoded with VideoToolbox");
    NSURL *hdr_clip = write_hdr_clip();
    report(hdr_clip != nil, @"HEVC Main10 HDR10 clip encoded with VideoToolbox");

    const char *renderers[] = {"gpu-next", "gpu"};
    for (int i = 0; i < 2; i++) {
      check_osd(renderers[i]);
      check_bgra_overlay(renderers[i]);
      if (clip) {
        check_video(renderers[i], clip, "videotoolbox");
        check_video(renderers[i], clip, "no");
      }
      if (hdr_clip)
        check_hdr_video(renderers[i], hdr_clip);
    }

    // Plain create/destroy without a render context, as media_kit does for
    // players that never get a video output.
    mpv_handle *mpv = mpv_create();
    mpv_set_option_string(mpv, "vo", "libmpv");
    int r = mpv_initialize(mpv);
    report(r >= 0, [NSString stringWithFormat:@"mpv_initialize: %s", mpv_error_string(r)]);
    mpv_terminate_destroy(mpv);
    report(YES, @"mpv_terminate_destroy returned");
  }
  return failures ? 1 : 0;
}

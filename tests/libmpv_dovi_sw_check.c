// Dolby Vision in the software renderer (patches/mpv-sw-render-dovi.patch).
//
// Usage: libmpv_dovi_sw_check <Dolby Vision profile 5 file or URL> [seconds ...]
// Set DOVI_CHECK_OUT=<dir> to also write the frames as BMP files.
//
// There is no profile 5 sample that may be committed here, so the file is an
// argument (tests/libmpv_dovi_sw_check.sh passes $DOVI_SAMPLE). For each
// position, the same paused frame is rendered
// - with the software render API, as Vidzer's iOS picture in picture does
//   (sws-scaler=fast-bilinear): from P010 (videotoolbox-copy on macOS) and
//   from 8-bit NV12 (what videotoolbox-copy gives on iOS);
// - with gpu-next over OpenGL, which reshapes with libplacebo (the reference),
//   told to output what the software renderer outputs: PQ-encoded BT.2020 for
//   a 10000 nit display, so it neither tone maps nor gamut maps, no dithering,
//   bilinear scaling in the signal domain;
// - with the software renderer and vf=format:dolbyvision=no, i.e. the plain
//   libswscale path the patch replaces (the control: must come out wrong).
// The frames are compared per block (mean code value of R, G, B), which
// evens out the different scalers and chroma upsampling. Also reports the
// software render time per frame.
#include <dlfcn.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include <Mpv/client.h>
#include <Mpv/render.h>
#include <Mpv/render_gl.h>
#include <OpenGL/OpenGL.h>
#include <OpenGL/gl3.h>

// 2.4:1 like the usual profile 5 movie, so neither path letterboxes.
#define W 1152
#define H 480
#define BX 24
#define BY 10
#define TIMED_RENDERS 10

static double now_ms(void) {
  struct timespec t;
  clock_gettime(CLOCK_MONOTONIC, &t);
  return t.tv_sec * 1e3 + t.tv_nsec / 1e6;
}

static void *get_proc_address(void *ctx, const char *name) {
  (void)ctx;
  static void *gl;
  if (!gl)
    gl = dlopen("/System/Library/Frameworks/OpenGL.framework/OpenGL", RTLD_LAZY);
  return dlsym(gl, name);
}

struct frame {
  unsigned char *rgbx;  // W * H * 4, top row first, R G B x
  double render_ms;     // software render only
  int dovi_path;        // the patch logged that it decoded Dolby Vision
};

static mpv_handle *create_player(const char *hwdec, const char *vf, int gl) {
  mpv_handle *mpv = mpv_create();
  mpv_set_option_string(mpv, "vo", "libmpv");
  mpv_set_option_string(mpv, "terminal", "no");
  mpv_set_option_string(mpv, "pause", "yes");
  mpv_set_option_string(mpv, "aid", "no");
  mpv_set_option_string(mpv, "sid", "no");
  mpv_set_option_string(mpv, "osd-level", "0");
  mpv_set_option_string(mpv, "hwdec", hwdec);
  mpv_set_option_string(mpv, "sws-scaler", "fast-bilinear");
  if (vf)
    mpv_set_option_string(mpv, "vf", vf);
  if (gl) {
    mpv_set_option_string(mpv, "target-prim", "bt.2020");
    mpv_set_option_string(mpv, "target-trc", "pq");
    mpv_set_option_string(mpv, "target-peak", "10000");
    mpv_set_option_string(mpv, "tone-mapping", "clip");
    mpv_set_option_string(mpv, "gamut-mapping-mode", "clip");
    mpv_set_option_string(mpv, "hdr-compute-peak", "no");
    mpv_set_option_string(mpv, "dither-depth", "no");
    mpv_set_option_string(mpv, "dscale", "bilinear");
    mpv_set_option_string(mpv, "cscale", "bilinear");
    mpv_set_option_string(mpv, "linear-downscaling", "no");
    mpv_set_option_string(mpv, "correct-downscaling", "no");
  }
  if (mpv_initialize(mpv) < 0) {
    mpv_terminate_destroy(mpv);
    return NULL;
  }
  mpv_request_log_messages(mpv, "v");
  return mpv;
}

// Loads the file at the position and waits until the paused frame is there.
static int load(mpv_handle *mpv, const char *path, double seconds, int *dovi_path) {
  char start[32];
  snprintf(start, sizeof(start), "%.3f", seconds);
  mpv_set_property_string(mpv, "start", start);
  const char *cmd[] = {"loadfile", path, NULL};
  mpv_command(mpv, cmd);
  double deadline = now_ms() + 60000;
  while (now_ms() < deadline) {
    mpv_event *ev = mpv_wait_event(mpv, 1.0);
    if (ev->event_id == MPV_EVENT_PLAYBACK_RESTART)
      return 0;
    if (ev->event_id == MPV_EVENT_END_FILE) {
      printf("FAIL could not open the file\n");
      return -1;
    }
    if (ev->event_id == MPV_EVENT_LOG_MESSAGE && dovi_path) {
      mpv_event_log_message *msg = ev->data;
      if (strstr(msg->text, "decoding Dolby Vision on the CPU"))
        *dovi_path = 1;
    }
  }
  printf("FAIL timed out waiting for the frame\n");
  return -1;
}

static void drain_log(mpv_handle *mpv, int *dovi_path) {
  for (;;) {
    mpv_event *ev = mpv_wait_event(mpv, 0);
    if (ev->event_id == MPV_EVENT_NONE)
      return;
    if (ev->event_id == MPV_EVENT_LOG_MESSAGE) {
      mpv_event_log_message *msg = ev->data;
      if (strstr(msg->text, "decoding Dolby Vision on the CPU"))
        *dovi_path = 1;
    }
  }
}

static int render_sw(const char *path, double seconds, const char *hwdec, const char *vf,
                     struct frame *out) {
  mpv_handle *mpv = create_player(hwdec, vf, 0);
  if (!mpv)
    return -1;
  mpv_render_param params[] = {{MPV_RENDER_PARAM_API_TYPE, MPV_RENDER_API_TYPE_SW}, {0}};
  mpv_render_context *render = NULL;
  if (mpv_render_context_create(&render, mpv, params) < 0) {
    printf("FAIL software render context\n");
    mpv_terminate_destroy(mpv);
    return -1;
  }
  out->dovi_path = 0;
  if (load(mpv, path, seconds, &out->dovi_path) < 0) {
    mpv_render_context_free(render);
    mpv_terminate_destroy(mpv);
    return -1;
  }
  int size[2] = {W, H};
  size_t stride = W * 4;
  out->rgbx = calloc(W * H, 4);
  mpv_render_param rp[] = {{MPV_RENDER_PARAM_SW_SIZE, size},
                           {MPV_RENDER_PARAM_SW_FORMAT, "rgb0"},
                           {MPV_RENDER_PARAM_SW_STRIDE, &stride},
                           {MPV_RENDER_PARAM_SW_POINTER, out->rgbx},
                           {0}};
  // The first renders set the context up (and build the lookup table).
  for (int i = 0; i < 5; i++) {
    mpv_render_context_update(render);
    mpv_render_context_render(render, rp);
    mpv_wait_event(mpv, 0.02);
  }
  double t = now_ms();
  for (int i = 0; i < TIMED_RENDERS; i++)
    mpv_render_context_render(render, rp);
  out->render_ms = (now_ms() - t) / TIMED_RENDERS;
  drain_log(mpv, &out->dovi_path);
  mpv_render_context_free(render);
  mpv_terminate_destroy(mpv);
  return 0;
}

static int render_gl(const char *path, double seconds, struct frame *out) {
  mpv_handle *mpv = create_player("videotoolbox", NULL, 1);
  if (!mpv)
    return -1;
  mpv_opengl_init_params gl_init = {.get_proc_address = get_proc_address};
  mpv_render_param params[] = {{MPV_RENDER_PARAM_API_TYPE, MPV_RENDER_API_TYPE_OPENGL},
                               {MPV_RENDER_PARAM_OPENGL_INIT_PARAMS, &gl_init},
                               {MPV_RENDER_PARAM_RENDERER, (void *)"gpu-next"},
                               {0}};
  mpv_render_context *render = NULL;
  if (mpv_render_context_create(&render, mpv, params) < 0) {
    printf("FAIL gpu-next render context\n");
    mpv_terminate_destroy(mpv);
    return -1;
  }
  if (load(mpv, path, seconds, NULL) < 0) {
    mpv_render_context_free(render);
    mpv_terminate_destroy(mpv);
    return -1;
  }
  GLuint tex, fbo;
  glGenTextures(1, &tex);
  glBindTexture(GL_TEXTURE_2D, tex);
  glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA8, W, H, 0, GL_RGBA, GL_UNSIGNED_BYTE, NULL);
  glGenFramebuffers(1, &fbo);
  glBindFramebuffer(GL_FRAMEBUFFER, fbo);
  glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, tex, 0);
  mpv_opengl_fbo target = {.fbo = (int)fbo, .w = W, .h = H};
  int flip = 0;
  mpv_render_param rp[] = {{MPV_RENDER_PARAM_OPENGL_FBO, &target},
                           {MPV_RENDER_PARAM_FLIP_Y, &flip},
                           {0}};
  for (int i = 0; i < 10; i++) {
    mpv_wait_event(mpv, 0.02);
    mpv_render_context_update(render);
    glBindFramebuffer(GL_FRAMEBUFFER, fbo);
    mpv_render_context_render(render, rp);
  }
  glFinish();
  // Without FLIP_Y the picture's top row lands at GL row 0, which is where
  // glReadPixels starts, so the buffer is top row first like the software one.
  out->rgbx = malloc(W * H * 4);
  glBindFramebuffer(GL_FRAMEBUFFER, fbo);
  glReadPixels(0, 0, W, H, GL_RGBA, GL_UNSIGNED_BYTE, out->rgbx);
  glDeleteFramebuffers(1, &fbo);
  glDeleteTextures(1, &tex);
  mpv_render_context_free(render);
  mpv_terminate_destroy(mpv);
  return 0;
}

// Mean code value of R, G, B per block.
static void block_means(const unsigned char *rgbx, double out[BX * BY][3]) {
  for (int by = 0; by < BY; by++) {
    for (int bx = 0; bx < BX; bx++) {
      double sum[3] = {0, 0, 0};
      int n = 0;
      for (int y = by * H / BY; y < (by + 1) * H / BY; y++) {
        for (int x = bx * W / BX; x < (bx + 1) * W / BX; x++) {
          for (int c = 0; c < 3; c++)
            sum[c] += rgbx[(y * W + x) * 4 + c];
          n++;
        }
      }
      for (int c = 0; c < 3; c++)
        out[by * BX + bx][c] = sum[c] / n;
    }
  }
}

static int cmp_double(const void *a, const void *b) {
  double x = *(const double *)a, y = *(const double *)b;
  return x < y ? -1 : x > y;
}

struct distance {
  double mean, p90, max;  // code values, per block the worst of R, G, B
};

static struct distance compare(const unsigned char *frame, const unsigned char *reference) {
  static double a[BX * BY][3], b[BX * BY][3];
  double d[BX * BY];
  block_means(frame, a);
  block_means(reference, b);
  struct distance r = {0, 0, 0};
  for (int i = 0; i < BX * BY; i++) {
    d[i] = 0;
    for (int c = 0; c < 3; c++)
      d[i] = fmax(d[i], fabs(a[i][c] - b[i][c]));
    r.mean += d[i] / (BX * BY);
  }
  qsort(d, BX * BY, sizeof(d[0]), cmp_double);
  r.p90 = d[BX * BY * 9 / 10];
  r.max = d[BX * BY - 1];
  return r;
}

static void write_bmp(const char *dir, const char *name, double seconds,
                      const unsigned char *rgbx) {
  if (!dir)
    return;
  char path[1024];
  snprintf(path, sizeof(path), "%s/%s-%.0f.bmp", dir, name, seconds);
  FILE *f = fopen(path, "wb");
  if (!f)
    return;
  unsigned int size = 54 + W * H * 3;
  unsigned char header[54] = {'B', 'M'};
  memcpy(header + 2, &size, 4);
  header[10] = 54;
  header[14] = 40;
  int w = W, h = -H;  // top-down
  memcpy(header + 18, &w, 4);
  memcpy(header + 22, &h, 4);
  header[26] = 1;
  header[28] = 24;
  fwrite(header, 1, 54, f);
  for (int i = 0; i < W * H; i++) {
    unsigned char bgr[3] = {rgbx[i * 4 + 2], rgbx[i * 4 + 1], rgbx[i * 4]};
    fwrite(bgr, 1, 3, f);
  }
  fclose(f);
}

int main(int argc, char **argv) {
  setvbuf(stdout, NULL, _IONBF, 0);
  if (argc < 2) {
    printf("usage: %s <Dolby Vision profile 5 file or URL> [seconds ...]\n", argv[0]);
    return 2;
  }
  const char *path = argv[1];
  double defaults[] = {120, 600, 1200};
  int count = argc > 2 ? argc - 2 : 3;
  const char *out_dir = getenv("DOVI_CHECK_OUT");

  CGLPixelFormatAttribute attributes[] = {
      kCGLPFAOpenGLProfile, (CGLPixelFormatAttribute)kCGLOGLPVersion_3_2_Core,
      kCGLPFAAccelerated, kCGLPFAAllowOfflineRenderers, 0};
  CGLPixelFormatObj pixel_format;
  GLint npix;
  CGLContextObj gl;
  CGLChoosePixelFormat(attributes, &pixel_format, &npix);
  CGLCreateContext(pixel_format, NULL, &gl);
  CGLSetCurrentContext(gl);

  int failures = 0;
  for (int k = 0; k < count; k++) {
    double seconds = argc > 2 ? atof(argv[k + 2]) : defaults[k];
    struct frame ref = {0}, p010 = {0}, nv12 = {0}, plain = {0};
    if (render_gl(path, seconds, &ref) < 0 ||
        render_sw(path, seconds, "videotoolbox-copy", NULL, &p010) < 0 ||
        render_sw(path, seconds, "videotoolbox-copy", "format=nv12", &nv12) < 0 ||
        render_sw(path, seconds, "videotoolbox-copy", "format:dolbyvision=no", &plain) < 0) {
      printf("FAIL %.0f s: could not render\n", seconds);
      failures++;
      continue;
    }
    write_bmp(out_dir, "gpu-next", seconds, ref.rgbx);
    write_bmp(out_dir, "sw-p010", seconds, p010.rgbx);
    write_bmp(out_dir, "sw-nv12", seconds, nv12.rgbx);
    write_bmp(out_dir, "sw-plain", seconds, plain.rgbx);

    struct {
      const char *name;
      struct frame *f;
      int expect_dovi;
    } cases[] = {{"sw p010", &p010, 1}, {"sw nv12", &nv12, 1}, {"sw plain (control)", &plain, 0}};
    for (int i = 0; i < 3; i++) {
      struct distance d = compare(cases[i].f->rgbx, ref.rgbx);
      int close = d.mean < 1.0 && d.p90 < 2.0;
      int ok = cases[i].expect_dovi ? close && cases[i].f->dovi_path
                                    : !close && !cases[i].f->dovi_path;
      printf("%s %.0f s %s: block difference mean %.2f, p90 %.2f, max %.2f; "
             "%.1f ms per frame; Dolby Vision path %s\n",
             ok ? "ok" : "FAIL", seconds, cases[i].name, d.mean, d.p90, d.max,
             cases[i].f->render_ms, cases[i].f->dovi_path ? "used" : "not used");
      failures += !ok;
    }
    free(ref.rgbx);
    free(p010.rgbx);
    free(nv12.rgbx);
    free(plain.rgbx);
  }
  return failures ? 1 : 0;
}

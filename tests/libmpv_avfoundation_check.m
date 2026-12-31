// Checks vo=avfoundation without a window: the layer is never on screen, so
// this looks at what mpv hands over, not at the picture.
//
// - track-list has the container's colour info in the on_preloaded hook, for
//   MP4 as well as Matroska (the host picks the video output there);
// - HDR frames reach the layer through VideoToolbox, the renderer stays
//   healthy and seeking back works;
// - with hwdec-image-format=p010, as the iOS app sets it, 10 bit streams are
//   decoded to p010 and 8 bit ones stay nv12;
// - text is drawn again when contentsScale changes while paused (the window
//   moved to a screen with another scale), and its layer is gone after quit.
//
// Usage: libmpv_avfoundation_check <file> <expected colour, "pq bt.2020">
//                                  <expected decoder output, "p010">
#import <AVFoundation/AVFoundation.h>
#import <Mpv/client.h>
#import <QuartzCore/QuartzCore.h>

static int failures;

static void check(BOOL ok, NSString *what) {
  printf("%s %s\n", ok ? "ok" : "FAIL", what.UTF8String);
  failures += !ok;
}

static NSString *prop(mpv_handle *mpv, const char *name) {
  char *v = mpv_get_property_string(mpv, name);
  NSString *s = v ? @(v) : @"(none)";
  mpv_free(v);
  return s;
}

// Runs the event loop until the event arrives; answers the hook on the way.
static BOOL wait_for(mpv_handle *mpv, mpv_event_id id, NSString **gamma) {
  for (int i = 0; i < 100; i++) {
    mpv_event *e = mpv_wait_event(mpv, 0.1);
    if (e->event_id == MPV_EVENT_LOG_MESSAGE) {
      mpv_event_log_message *m = e->data;
      printf("  [%s] %s", m->prefix, m->text);
    }
    if (e->event_id == MPV_EVENT_HOOK) {
      *gamma = [NSString stringWithFormat:@"%@ %@", prop(mpv, "track-list/0/demux-gamma"),
                                          prop(mpv, "track-list/0/demux-primaries")];
      mpv_hook_continue(mpv, ((mpv_event_hook *)e->data)->id);
    }
    if (e->event_id == id)
      return YES;
    if (e->event_id == MPV_EVENT_END_FILE)
      return NO;
  }
  return NO;
}

// The display layer has sublayers of its own; mpv adds the text layer last.
static NSUInteger sublayers(CALayer *layer) {
  __block NSUInteger count;
  dispatch_sync(dispatch_get_main_queue(), ^{ count = layer.sublayers.count; });
  return count;
}

static size_t osd_width(CALayer *layer) {
  __block size_t width = 0;
  dispatch_sync(dispatch_get_main_queue(), ^{
    CALayer *osd = layer.sublayers.lastObject;
    if (osd && !osd.hidden && osd.contents)
      width = CGImageGetWidth((__bridge CGImageRef)osd.contents);
  });
  return width;
}

static size_t wait_width(CALayer *layer, size_t other_than) {
  size_t w = 0;
  for (int i = 0; i < 40; i++) {
    w = osd_width(layer);
    if (w && w != other_than)
      break;
    [NSThread sleepForTimeInterval:0.05];
  }
  return w;
}

static void run(const char *file, NSString *expected, NSString *format,
                AVSampleBufferDisplayLayer *layer) {
  NSUInteger own = sublayers(layer);
  mpv_handle *mpv = mpv_create();
  int64_t wid = (intptr_t)(__bridge void *)layer;
  mpv_set_option(mpv, "wid", MPV_FORMAT_INT64, &wid);
  mpv_set_option_string(mpv, "vo", "avfoundation");
  mpv_set_option_string(mpv, "hwdec", "videotoolbox");
  mpv_set_option_string(mpv, "hwdec-image-format", "p010");
  mpv_set_option_string(mpv, "ao", "null");
  mpv_set_option_string(mpv, "keep-open", "yes");
  check(mpv_initialize(mpv) >= 0, @"mpv_initialize");
  mpv_request_log_messages(mpv, "error");
  mpv_hook_add(mpv, 0, "on_preloaded", 0);
  const char *load[] = {"loadfile", file, NULL};
  mpv_command(mpv, load);

  NSString *gamma = @"(no hook)";
  BOOL started = wait_for(mpv, MPV_EVENT_PLAYBACK_RESTART, &gamma);
  check(started, @"playback starts");
  check([gamma isEqual:expected],
        [NSString stringWithFormat:@"container colour before decoding: %@", gamma]);
  check([prop(mpv, "current-vo") isEqual:@"avfoundation"], @"current-vo is avfoundation");
  check([prop(mpv, "hwdec-current") isEqual:@"videotoolbox"], @"decoded by VideoToolbox");
  NSString *output = prop(mpv, "video-params/hw-pixelformat");
  check([output isEqual:format], [NSString stringWithFormat:@"decoder output: %@", output]);

  [NSThread sleepForTimeInterval:1];
  double before = prop(mpv, "time-pos").doubleValue;
  check(before > 0.5, [NSString stringWithFormat:@"plays (time-pos %.2f)", before]);
  const char *seek[] = {"seek", "0", "absolute", NULL};
  mpv_command(mpv, seek);
  check(wait_for(mpv, MPV_EVENT_PLAYBACK_RESTART, &gamma) &&
            prop(mpv, "time-pos").doubleValue < before,
        @"seeks back");
  check(layer.sampleBufferRenderer.status != AVQueuedSampleBufferRenderingStatusFailed,
        @"renderer has not failed");

  mpv_set_property_string(mpv, "pause", "yes");
  const char *text[] = {"show-text", "text follows contentsScale", "20000", NULL};
  mpv_command(mpv, text);
  size_t w2 = wait_width(layer, 0);
  dispatch_sync(dispatch_get_main_queue(), ^{ layer.contentsScale = 3; });
  size_t w3 = wait_width(layer, w2);
  // Not exactly 1.5: the image has a fixed margin around the text.
  check(w2 && fabs(w3 / (double)w2 - 1.5) < 0.1,
        [NSString stringWithFormat:@"text follows contentsScale 2 -> 3: %zu -> %zu", w2, w3]);

  mpv_terminate_destroy(mpv);
  check(sublayers(layer) == own, @"text layer removed on quit");
}

int main(int argc, char **argv) {
  setvbuf(stdout, NULL, _IONBF, 0);
  if (argc != 4)
    return 2;
  @autoreleasepool {
    AVSampleBufferDisplayLayer *layer = [AVSampleBufferDisplayLayer layer];
    layer.bounds = CGRectMake(0, 0, 640, 360);
    layer.contentsScale = 2;
    dispatch_async(dispatch_get_global_queue(0, 0), ^{
      @autoreleasepool {
        run(argv[1], @(argv[2]), @(argv[3]), layer);
      }
      exit(failures ? 1 : 0);
    });
    CFRunLoopRun();
  }
}

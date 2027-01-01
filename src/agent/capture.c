/*
 * SPDX-License-Identifier: GPL-3.0-or-later
 * SPDX-FileCopyrightText: 2026 Orbylis Desktop
 */

#include "capture.h"

#include <string.h>

#include <pipewire/pipewire.h>
#include <spa/param/video/format-utils.h>

typedef struct
{
  struct pw_thread_loop *loop;
  struct pw_context *context;
  struct pw_core *core;
  struct pw_stream *stream;
  struct spa_hook listener;
  struct spa_source *again;
  GstElement *source; /* not held: this is freed with it */
  GstBuffer *last;
  gint64 pushed_at;
  int width, height;
} Capture;

static void
push (Capture *self, GstBuffer *buffer)
{
  GstFlowReturn result;

  self->pushed_at = g_get_monotonic_time ();
  g_signal_emit_by_name (self->source, "push-buffer", buffer, &result);
}

static void
on_process (void *data)
{
  Capture *self = data;
  struct pw_buffer *next, *newest = NULL;
  struct spa_data *plane;

  /* Only the latest picture is worth sending */
  while ((next = pw_stream_dequeue_buffer (self->stream)) != NULL)
    {
      if (newest != NULL)
        pw_stream_queue_buffer (self->stream, newest);
      newest = next;
    }
  if (newest == NULL)
    return;

  plane = &newest->buffer->datas[0];
  /* A buffer with no size only says that the pointer moved */
  if (plane->data != NULL && plane->chunk->size > 0 && !(plane->chunk->flags & SPA_CHUNK_FLAG_CORRUPTED))
    {
      gsize row = (gsize) self->width * 4;
      gsize stride = plane->chunk->stride > 0 ? (gsize) plane->chunk->stride : row;

      if (stride >= row && plane->chunk->offset + stride * (self->height - 1) + row <= plane->maxsize)
        {
          GstBuffer *buffer = gst_buffer_new_allocate (NULL, row * self->height, NULL);
          const guint8 *from = (const guint8 *) plane->data + plane->chunk->offset;
          GstMapInfo map;

          if (buffer != NULL && gst_buffer_map (buffer, &map, GST_MAP_WRITE))
            {
              for (int y = 0; y < self->height; y++)
                memcpy (map.data + y * row, from + y * stride, row);
              gst_buffer_unmap (buffer, &map);
              gst_buffer_replace (&self->last, buffer);
              push (self, buffer);
            }
          if (buffer != NULL)
            gst_buffer_unref (buffer);
        }
    }
  pw_stream_queue_buffer (self->stream, newest);
}

/* A still screen sends nothing, and a viewer who has just arrived needs a picture to start from */
static void
on_again (void *data, uint64_t expirations)
{
  Capture *self = data;

  if (self->last != NULL && g_get_monotonic_time () - self->pushed_at > G_USEC_PER_SEC)
    {
      /* A new timestamp is put on it */
      GstBuffer *buffer = gst_buffer_copy (self->last);

      GST_BUFFER_PTS (buffer) = GST_BUFFER_DTS (buffer) = GST_CLOCK_TIME_NONE;
      push (self, buffer);
      gst_buffer_unref (buffer);
    }
}

static void
on_param_changed (void *data, uint32_t id, const struct spa_pod *param)
{
  Capture *self = data;
  uint8_t bytes[512];
  struct spa_pod_builder builder = SPA_POD_BUILDER_INIT (bytes, sizeof (bytes));
  const struct spa_pod *params[1];

  if (param == NULL || id != SPA_PARAM_Format)
    return;
  /* Frames in shared memory */
  params[0] = spa_pod_builder_add_object (&builder, SPA_TYPE_OBJECT_ParamBuffers, SPA_PARAM_Buffers,
                                          SPA_PARAM_BUFFERS_dataType,
                                          SPA_POD_CHOICE_FLAGS_Int (1 << SPA_DATA_MemFd));
  pw_stream_update_params (self->stream, params, 1);
}

static void
on_state_changed (void *data, enum pw_stream_state old, enum pw_stream_state state, const char *error)
{
  Capture *self = data;

  if (state == PW_STREAM_STATE_ERROR)
    GST_ELEMENT_ERROR (self->source, RESOURCE, FAILED, ("The screen could not be captured"),
                       ("%s", error != NULL ? error : ""));
}

static const struct pw_stream_events events = {
  PW_VERSION_STREAM_EVENTS,
  .state_changed = on_state_changed,
  .param_changed = on_param_changed,
  .process = on_process,
};

static void
capture_free (gpointer data)
{
  Capture *self = data;

  if (self->loop != NULL)
    pw_thread_loop_stop (self->loop);
  if (self->again != NULL)
    pw_loop_destroy_source (pw_thread_loop_get_loop (self->loop), self->again);
  if (self->stream != NULL)
    pw_stream_destroy (self->stream);
  if (self->core != NULL)
    pw_core_disconnect (self->core);
  if (self->context != NULL)
    pw_context_destroy (self->context);
  if (self->loop != NULL)
    pw_thread_loop_destroy (self->loop);
  gst_clear_buffer (&self->last);
  g_free (self);
}

static gboolean
start (Capture *self, guint node, int fps)
{
  uint8_t bytes[1024];
  struct spa_pod_builder builder = SPA_POD_BUILDER_INIT (bytes, sizeof (bytes));
  const struct spa_pod *params[1];
  struct spa_pod_frame frame;
  struct spa_rectangle size = SPA_RECTANGLE (self->width, self->height);
  struct spa_fraction any = SPA_FRACTION (0, 1), rate = SPA_FRACTION (fps, 1), least = SPA_FRACTION (1, 1);
  struct timespec half = { 0, 500 * SPA_NSEC_PER_MSEC };

  pw_init (NULL, NULL);
  self->loop = pw_thread_loop_new ("hdr-capture", NULL);
  if (self->loop == NULL)
    return FALSE;
  self->context = pw_context_new (pw_thread_loop_get_loop (self->loop), NULL, 0);
  if (self->context == NULL || pw_thread_loop_start (self->loop) < 0)
    return FALSE;

  pw_thread_loop_lock (self->loop);
  self->core = pw_context_connect (self->context, NULL, 0);
  if (self->core != NULL)
    self->stream = pw_stream_new (self->core, "porthole-hdr",
                                  pw_properties_new (PW_KEY_MEDIA_TYPE, "Video", PW_KEY_MEDIA_CATEGORY, "Capture",
                                                     PW_KEY_MEDIA_ROLE, "Screen", NULL));
  if (self->stream == NULL)
    {
      pw_thread_loop_unlock (self->loop);
      return FALSE;
    }
  pw_stream_add_listener (self->stream, &self->listener, &events, self);

  spa_pod_builder_push_object (&builder, &frame, SPA_TYPE_OBJECT_Format, SPA_PARAM_EnumFormat);
  spa_pod_builder_add (&builder,
                       SPA_FORMAT_mediaType, SPA_POD_Id (SPA_MEDIA_TYPE_video),
                       SPA_FORMAT_mediaSubtype, SPA_POD_Id (SPA_MEDIA_SUBTYPE_raw),
                       /* R in the lowest bits: GStreamer's RGB10A2_LE */
                       SPA_FORMAT_VIDEO_format, SPA_POD_Id (SPA_VIDEO_FORMAT_xBGR_210LE),
                       SPA_FORMAT_VIDEO_colorPrimaries, SPA_POD_Id (SPA_VIDEO_COLOR_PRIMARIES_BT2020),
                       SPA_FORMAT_VIDEO_transferFunction, SPA_POD_Id (SPA_VIDEO_TRANSFER_SMPTE2084),
                       /* The compositor makes the screen this size */
                       SPA_FORMAT_VIDEO_size, SPA_POD_Rectangle (&size),
                       SPA_FORMAT_VIDEO_framerate, SPA_POD_Fraction (&any),
                       SPA_FORMAT_VIDEO_maxFramerate, SPA_POD_CHOICE_RANGE_Fraction (&rate, &least, &rate),
                       0);
  params[0] = spa_pod_builder_pop (&builder, &frame);

  self->again = pw_loop_add_timer (pw_thread_loop_get_loop (self->loop), on_again, self);
  pw_loop_update_timer (pw_thread_loop_get_loop (self->loop), self->again, &half, &half, false);

  if (pw_stream_connect (self->stream, PW_DIRECTION_INPUT, node,
                         PW_STREAM_FLAG_AUTOCONNECT | PW_STREAM_FLAG_MAP_BUFFERS, params, 1) < 0)
    {
      pw_thread_loop_unlock (self->loop);
      return FALSE;
    }
  pw_thread_loop_unlock (self->loop);
  return TRUE;
}

void
porthole_capture_stop (GstElement *source)
{
  g_object_set_data (G_OBJECT (source), "porthole-capture", NULL);
}

GstElement *
porthole_capture_new (guint node, int width, int height, int fps)
{
  GstElement *source = gst_element_factory_make ("appsrc", NULL);
  g_autoptr (GstCaps) caps = NULL;
  Capture *self;

  if (source == NULL)
    return NULL;
  caps = gst_caps_new_simple ("video/x-raw", "format", G_TYPE_STRING, "RGB10A2_LE", "width", G_TYPE_INT, width,
                              "height", G_TYPE_INT, height, "framerate", GST_TYPE_FRACTION, 0, 1,
                              "max-framerate", GST_TYPE_FRACTION, fps, 1,
                              "colorimetry", G_TYPE_STRING, "1:1:14:7", NULL);
  /* One picture waiting at most: an older one is dropped */
  g_object_set (source, "caps", caps, "is-live", TRUE, "do-timestamp", TRUE, "format", GST_FORMAT_TIME,
                "max-buffers", (guint64) 1, "max-bytes", (guint64) 0, NULL);
  gst_util_set_object_arg (G_OBJECT (source), "leaky-type", "downstream");

  self = g_new0 (Capture, 1);
  self->source = source;
  self->width = width;
  self->height = height;
  g_object_set_data_full (G_OBJECT (source), "porthole-capture", self, capture_free);
  if (!start (self, node, fps))
    {
      gst_object_unref (gst_object_ref_sink (source));
      return NULL;
    }
  /* A reference of the caller's own, not a floating one */
  return gst_object_ref_sink (source);
}

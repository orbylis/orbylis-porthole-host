/*
 * SPDX-License-Identifier: GPL-3.0-or-later
 * SPDX-FileCopyrightText: 2026 Orbylis Desktop
 */

#pragma once

#include <gst/gst.h>

/* A source element with the HDR picture of a PipeWire screen cast node: RGB10A2_LE, BT.2020 primaries, PQ, full
 * range, at the size given. pipewiresrc knows none of PipeWire's 10 bit formats. NULL if it could not be started. */
GstElement *porthole_capture_new (guint node, int width, int height, int fps);

/* Ends the capture. It runs whatever the element's state, so this has to be called when the session ends. */
void porthole_capture_stop (GstElement *source);

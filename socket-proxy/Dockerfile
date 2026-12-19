# Docker Socket Proxy - Home Assistant add-on
# Copyright (C) 2025 Fergus Stevens
#
# SPDX-License-Identifier: GPL-3.0-or-later

ARG BUILD_FROM
FROM $BUILD_FROM

# HAProxy patch releases float within one branch. Alpine removes the previous
# haproxy package when it ships a new one, so an exact pin stops shipped
# versions from building (issue #25). The weekly update job still bumps the
# tested version below and releases, which rebuilds existing installs.
# HAProxy tested: 3.4.10-r0
RUN apk add --no-cache haproxy~=3.4

COPY rootfs /

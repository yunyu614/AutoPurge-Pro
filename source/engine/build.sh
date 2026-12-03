#!/bin/sh
# 本机（aarch64）编译扫描引擎为 Android 可直接执行的静态二进制
set -e
cd "$(dirname "$0")"
CC=${CC:-gcc}
$CC -static -O2 -Wall -o autopurge_scan autopurge_scan.c
echo "built: $(ls -lh autopurge_scan | awk '{print $5}')"

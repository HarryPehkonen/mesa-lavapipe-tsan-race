#!/bin/sh
# Build and run the probe. Needs: gcc, libvulkan-dev, glslang-tools, mesa-vulkan-drivers.
set -e
glslangValidator -V -o tri.vert.spv tri.vert
glslangValidator -V -o tri.frag.spv tri.frag
gcc -g -O1 -fsanitize=thread -o probe probe.c -lvulkan
# only lavapipe, so this cannot silently pick a real GPU
VK_DRIVER_FILES=/usr/share/vulkan/icd.d/lvp_icd.json \
TSAN_OPTIONS=halt_on_error=0 ./probe 1

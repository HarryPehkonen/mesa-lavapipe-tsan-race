# ThreadSanitizer reports data races in lavapipe on teardown

A one-frame Vulkan program — instance, software device, one graphics pipeline, one
triangle, teardown — makes ThreadSanitizer report two data races inside
`libvulkan_lvp.so`. No application frame appears in either stack.

## Environment

| | |
|---|---|
| Mesa | `25.0.7-2+deb13u1` (Debian 13, `mesa-vulkan-drivers`) |
| Device | lavapipe, `llvmpipe (LLVM 19.1.7, 256 bits)`, `VK_PHYSICAL_DEVICE_TYPE_CPU` |
| Loader | `libvulkan1 1.4.309.0-1` |
| TSan | GCC 14.2.0, `-fsanitize=thread` |
| Kernel | `6.12.118+deb13-amd64`, x86-64 |

## Reproduce

```sh
./run.sh          # needs gcc, libvulkan-dev, glslang-tools, mesa-vulkan-drivers
```

Expected: exit status 66 and two `WARNING: ThreadSanitizer: data race` reports.
Reproduced 3/3 runs.

## The reports

```
WARNING: ThreadSanitizer: data race
  Write of size 1 at 0x722000030010 by thread T1 (mutexes: write M0):
    #0 pthread_mutex_destroy  tsan_interceptors_posix.cpp:1332  (libtsan.so.2+0x52bcc)
    #1 <null> <null>                                            (libvulkan_lvp.so+0x2cc737)
  Previous atomic read of size 1 at 0x722000030010 by thread T2:
    #0 pthread_mutex_lock     tsan_interceptors_posix.cpp:1341  (libtsan.so.2+0x558ce)
    #1 <null> <null>                                            (libvulkan_lvp.so+0x1817ec)

WARNING: ThreadSanitizer: data race
  Write of size 8 at 0x722000030038 by thread T1 (mutexes: write M0):
    #0 pthread_cond_destroy   tsan_interceptors_posix.cpp:1303  (libtsan.so.2+0x55f29)
    #1 <null> <null>                                            (libvulkan_lvp.so+0x2cc740)
```

**The two addresses are 0x28 apart (0x…030010 and 0x…030038), and the two destroy
call sites are 9 bytes apart (`+0x2cc737` and `+0x2cc740`).** That is one struct
holding a mutex and a condition variable, destroyed together while another thread
still locks it — the shape of a thread pool or queue being torn down while a worker
is running.

`libvulkan_lvp.so` on this system is stripped, so those offsets could not be
resolved to function names here. The full log is in `tsan-report.txt`.

## What is and is not ruled out

- **Not reproduced** by a probe that creates and destroys the instance, device,
  queue and command pool **100 times** with no pipeline: 0 warnings.
- **Not reproduced** by a probe that runs a render pass with a clear but **no
  graphics pipeline**: 0 warnings over 10 cycles.
- **Reproduced 3/3** as soon as a **graphics pipeline** is created and one triangle
  is drawn.

So the trigger involves pipeline creation (shader compilation / driver worker
threads) rather than device or command-pool teardown.

## Why this might be worth fixing

Any application rendered with lavapipe under any ThreadSanitizer build sees this as
a fatal report. Downstream that means projects either suppress `lavapipe` wholesale
or give up on TSan for their rendering tests. A driver-side teardown that joins its
workers before destroying their synchronisation would remove that.

## Files

- `probe.c` — the whole program (one frame, repeated only if you pass a count)
- `tri.vert`, `tri.frag` — a two-shader triangle, compiled by `run.sh`
- `tsan-report.txt` — the full ThreadSanitizer output from a run

## Where it happens, measured

Markers on stderr around every step put both reports **after the submit completes and before
the next call** — while the application is still alive and working:

```
== MARK H submit done
WARNING: ThreadSanitizer: data race   (libvulkan_lvp.so+0x2cc737)
WARNING: ThreadSanitizer: data race   (libvulkan_lvp.so+0x2cc740)
== MARK I destroy pool
```

Ruled out, each by a measurement:

| hypothesis | result |
|---|---|
| it is the process exiting | **no** — the reports appear mid-run, before any destroy |
| it is `vkDestroyDevice` / `vkDestroyInstance` | **no** — still races when both calls are removed entirely |
| the app forgot to idle | **no** — `vkDeviceWaitIdle` before teardown changes nothing |
| it is per-frame | **no** — one cycle and five cycles both give exactly two reports |
| it is the first frame, once per process | **consistent with every run so far** |

**One report per process, at the first pipeline's first submit**, is the signature of a one-time
initialisation path -- for lavapipe, the shader-compilation worker pool.

## It is not fixed as of Mesa 26.1.6

The same probe was run against a newer lavapipe, extracted from Debian's pool into a private
prefix (`mesa-vulkan-drivers 26.1.6-1~bpo13+1`, plus `libdisplay-info2`), pointed at with
`VK_DRIVER_FILES` and `LD_LIBRARY_PATH`. **It still races, 3 runs out of 3, two reports each.**

Verified as a genuinely different binary: different md5sum, and every frame moved:

| | Mesa 25.0.7 | Mesa 26.1.6 |
|---|---|---|
| distinct frames | 3 | **7** |
| offsets | `+0x2cc737`, `+0x1817ec` | `+0x1aee0c`, `+0x1aef61`, `+0x1aef7c`, `+0x1aeff3`, `+0x415d3a`, `+0x415da7`, `+0x415db0` |

### What does not make it go away

| attempted fix or explanation | result |
|---|---|
| `vkDeviceWaitForIdle` before teardown | still races |
| removing the `vkDestroyDevice` call entirely | still races |
| removing the `vkDestroyInstance` call as well | still races |
| `GALLIUM_THREAD=0` | still races |
| `LP_NUM_THREADS=1` | still races |
| both of the above together | still races |
| no graphics pipeline at all (100 create/destroy cycles) | **clean** |

**So it is not rasteriser threading and not teardown order**: it survives every one of those.
What it needs is a graphics pipeline, and it fires once per process at the first frame.

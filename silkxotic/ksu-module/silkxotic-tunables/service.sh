#!/system/bin/sh
# Late re-assert of hung_task_panic.
#
# post-fs-data.sh sets it, and then loses it. /system/etc/init/llkd.rc clobbers it
# through a property-trigger chain that runs AFTER post-fs-data:
#
#   on property:ro.debuggable=*        -> setprop khungtask.enable ${ro.khungtask.enable:-0}
#   on property:khungtask.enable=0     -> setprop khungtask.enable false
#   on property:khungtask.enable=false -> write /proc/sys/kernel/hung_task_panic 0
#
# Verified 2026-09-07 across a reboot: timeout(120), warnings(65535) and
# panic_on_rcu_stall(1) all survived from post-fs-data, while hung_task_panic alone
# came back 0 -- it is the only one of the four that appears in that chain.
#
# This is the fourth instance of the device's recurring pattern: the kernel offers the
# capability, crDroid's userspace switches it off. Verify the runtime value, never the
# config, and never assume an early write wins.
until [ "$(getprop sys.boot_completed)" = "1" ]; do sleep 2; done
sleep 5
echo 1     > /proc/sys/kernel/hung_task_panic
# hung_task_selective_monitoring: Qualcomm addition, defaults to 1. When set, khungtaskd
# only checks tasks whose /proc/PID/hang_detection_enabled is true -- and on this device
# NOTHING sets it, so the count is zero and khungtaskd checks NO tasks at all. That is why
# hung_task_panic=1 sat armed through freezes #6/#7/#8 and never fired: the detector was
# never looking. Verified 2026-09-13: sysctl was 1, enabled-task count was 0.
echo 0     > /proc/sys/kernel/hung_task_selective_monitoring
echo 120   > /proc/sys/kernel/hung_task_timeout_secs
echo 65535 > /proc/sys/kernel/hung_task_warnings
echo 1     > /proc/sys/kernel/panic_on_rcu_stall

# softlockup_panic: only exists once CONFIG_SOFTLOCKUP_DETECTOR=y is flashed (added to
# silkxotic-hungtask.config 2026-09-07). Guarded so this module stays correct on older
# kernels. A soft lockup is a CPU spinning in kernel mode >20 s (watchdog_thresh) with
# the task still in state R -- invisible to khungtaskd, which is why freeze #6 could sit
# wedged for 13 min with hung_task_panic=1 armed and never fire. Panic so the report
# reaches pstore and the phone resets itself, same reasoning as hung_task_panic.
[ -e /proc/sys/kernel/softlockup_panic ] && echo 1 > /proc/sys/kernel/softlockup_panic

# --- independent /dev/kmsg capture (freeze #5/#6 discriminator) ---
#
# Both freezes showed kernel lines vanishing from logcat while userspace lines kept
# flowing. That was read as "the kernel stopped printing", but logcat's kernel buffer
# is fed by logd's own /dev/kmsg reader thread, so a wedge in THAT thread produces an
# identical symptom with a completely different root cause. Nothing we have can tell
# the two apart.
#
# This reader is independent of logd. On the next freeze:
#   - kmsg.log also stops  -> the kernel really did stop printing
#   - kmsg.log keeps going -> logd's reader wedged; the kernel was fine, look at logd
#
# Self-bounding: head -c exits after 64 MB, the loop rotates and reopens. Opening
# /dev/kmsg restarts at the oldest retained record, so expect ~1 MB of overlap per
# rotation -- harmless. Records carry <prio>,<seq>,<monotonic_us>, so they align to
# the freeze onset directly.
#
# Keeps KLOG_KEEP old files (.1 newest). A boot writes ~54 MB/day, so 4 backups cover
# ~4-5 days -- one backup could not reach back to the 2026-11-28 UFS reset from 12-03.
KLOG=/data/local/tmp/kmsg.log
KLOG_KEEP=4
(
  while true; do
    i=$KLOG_KEEP
    while [ $i -gt 1 ]; do
      mv -f "$KLOG.$((i - 1))" "$KLOG.$i" 2>/dev/null
      i=$((i - 1))
    done
    mv -f "$KLOG" "$KLOG.1" 2>/dev/null
    head -c 67108864 /dev/kmsg > "$KLOG" 2>/dev/null
    sleep 1
  done
) &

# --- persistent logcat (replaces logcatd) ---
# A17 dropped /system/etc/init/logcatd.rc, so persist.logd.logpersistd=logcatd does
# nothing and /data/misc/logd stopped growing on 2026-11-05. logcat appends to the file
# and rotates it itself: 128 x 4 MB = 512 MB, the old logcatd budget -- ~15 h at the
# ~34 MB/h this ROM logs. logcat.log.001 .. .128, oldest last.
logcat -b all -v threadtime -f /data/local/tmp/logcat.log -r 4096 -n 128 &

# --- wedge sampler (freezes #5-#8) ---
# Fork-free /proc sampler; see wedge-sampler.sh for what it records and why it
# may not fork. Started here so it is already running before the next wedge.
MODDIR=${0%/*}
[ -x "$MODDIR/wedge-sampler.sh" ] && "$MODDIR/wedge-sampler.sh" &

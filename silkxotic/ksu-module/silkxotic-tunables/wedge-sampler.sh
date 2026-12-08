#!/system/bin/sh
# Wedge sampler for freezes #5-#8.
#
# Every one of those wedges killed process creation and kernel printk while
# userspace kept running for minutes to hours. Any post-mortem tool that has to
# fork() is therefore useless at exactly the moment we need it. This loop is
# started once, up front, and then NEVER FORKS AGAIN:
#
#   - every /proc read goes through the `read` builtin, not cat
#   - the 10 s delay is `read -t 10` on a fifo held open read-write (fd 9),
#     because `sleep` is a separate binary and would fork
#   - the fork *counter* comes from /proc/stat `processes`, which is
#     system-wide and free; a live fork canary was deliberately left out,
#     since a canary that blocks takes the whole sampler down with it
#
# Output ping-pongs between two files, 120 samples (~20 min) each, so it is
# self-bounding at ~1 MB and the last 20-40 min is always on disk. Read the
# tail of both after the next wedge: the last complete sample is the state of
# the machine at the wedge, and the T lines say which subsystems were still
# advancing.
#
#   T  uptime, /proc/stat fork count, runnable/total, last pid allocated
#      -> forks= flat means process creation is dead (the #5-#8 signature)
#      -> lastpid flat says the same thing from the other side
#   P  /proc/pressure/{io,cpu} -> tests the storage-stall reading of the
#      page-hole finding: `full` climbing = everything blocked on I/O
#   D  /proc/diskstats for /data's dm device (looked up once from
#      /proc/mounts; it moves between ROM builds) -> field 12 is in-flight;
#      stuck non-zero with writes flat = I/O issued and never completed
#   V  nr_dirty / nr_writeback from /proc/vmstat -> writeback stuck with dirty
#      pages piling up is the other half of the storage reading
#   S  per-task kernel stack for kthreadd, khungtaskd, both zygotes, logd and
#      surfaceflinger -> if zygote is parked in copy_process/cgroup/mnt code
#      that is the deadlock, named, without needing khungtaskd to fire
D=/data/local/tmp
[ -p "$D/wedge.fifo" ] || mkfifo "$D/wedge.fifo"
PIDS="2 $(pidof zygote64) $(pidof zygote) $(pidof logd) $(pidof surfaceflinger)"
# khungtaskd is a kernel thread, so pidof misses it -- find it by comm, once.
for d in /proc/[0-9]*; do
	c=
	while read -r l; do c=$l; done < "$d/comm" 2>/dev/null
	if [ "$c" = khungtaskd ]; then PIDS="$PIDS ${d#/proc/}"; break; fi
done

DATA=dm-44
while read -r dev mnt _; do [ "$mnt" = /data ] && DATA=${dev##*/}; done < /proc/mounts

exec 9<>"$D/wedge.fifo"
f=$D/wedge.log
n=0
exec 8>"$f"
print -u8 -r -- "# wedge-sampler start pids=$PIDS data=$DATA"

while :; do
	read up _ < /proc/uptime
	forks=0
	while read -r k v _; do
		[ "$k" = processes ] && forks=$v
	done < /proc/stat
	read _ _ _ nrun lastpid < /proc/loadavg
	print -u8 -r -- "T up=$up forks=$forks nrun=$nrun lastpid=$lastpid"

	for g in io cpu; do
		while read -r l; do print -u8 -r -- "P $g $l"; done < /proc/pressure/$g
	done

	while read -r l; do
		case $l in *" $DATA "*) print -u8 -r -- "D $l" ;; esac
	done < /proc/diskstats

	while read -r k v; do
		case $k in nr_dirty|nr_writeback|nr_writeback_temp|nr_free_pages)
			print -u8 -r -- "V $k $v" ;;
		esac
	done < /proc/vmstat

	for p in $PIDS; do
		c=
		while read -r l; do c=$l; done < /proc/$p/comm
		print -u8 -r -- "S $p $c"
		while read -r l; do print -u8 -r -- "   $l"; done < /proc/$p/stack
	done

	n=$((n + 1))
	if [ $n -ge 120 ]; then
		n=0
		if [ "$f" = "$D/wedge.log" ]; then f=$D/wedge.log.1; else f=$D/wedge.log; fi
		exec 8>"$f"
		print -u8 -r -- "# wedge-sampler rotate pids=$PIDS"
	fi

	read -t 10 x <&9
done

#!/system/bin/sh
# ============================================================================
#  dastool - ev 装载驱动 + 内核捕获加密加载器的明文 ko
#
#  用法:
#    sh dastool.sh            交互菜单
#    sh dastool.sh check      环境自检
#    sh dastool.sh load <ko>  用 ev 装载一个 ko
#    sh dastool.sh cap on     装载捕获模块
#    sh dastool.sh cap watch  等目标程序跑完, 自动把镜像存盘
#    sh dastool.sh cap save [文件]  立刻把当前缓冲区存盘
#    sh dastool.sh cap off    卸载捕获模块
#    sh dastool.sh diag       打印诊断报告（装不上时用）
#    sh dastool.sh adapt      打印适配信息（换 ev / 重编模块时用）
#
#  必须 root 运行:  su -c "sh /data/adb/dastool.sh"
# ============================================================================

VERSION="2.4"
VERBOSE="${MADEON_VERBOSE:-}"

REAL=/data/local/tmp/kernelsu.ko
CAPKO=/data/adb/evcap.ko
CAPPROC=/proc/opensesame_cap
CAPMOD=opensesame
OUTDIR=/data/adb/ko_capture
EVLOG=/data/adb/.ev_last.log

say()  { echo "$*"; }
warn() { echo "[!] $*"; }
ok()   { echo "[ok] $*"; }
die()  { echo "[x] $*" >&2; exit 1; }
hr()   { echo "------------------------------------------------------------"; }

need_root() {
	[ "$(id -u)" = "0" ] || die "需要 root：su -c \"sh $0 $*\""
}

# 提权工具和 ev 是同一个程序，只是叫法不同。
# 所以提权完的人手上已经有一份，这里把常见名字都扫一遍。
find_ev() {
	for p in \
		/data/local/tmp/ev \
		/data/adb/ev \
		/data/local/tmp/exploit-vivo \
		/data/adb/exploit-vivo \
		/data/local/tmp/exploit_vivo \
		/data/adb/exploit_vivo
	do
		[ -f "$p" ] && [ -x "$p" ] && { echo "$p"; return 0; }
	done
	for p in /data/local/tmp/ev[0-9]* /data/local/tmp/ev_* /data/adb/ev[0-9]* /data/adb/ev_* \
	         /data/local/tmp/exploit-vivo* /data/adb/exploit-vivo*; do
		case "$p" in *.log|*.txt|*.json) continue ;; esac
		[ -f "$p" ] && [ -x "$p" ] && { echo "$p"; return 0; }
	done
	return 1
}

# 只带提权、不带放行功能的旧版本没有 whitelist 子命令，得拦下来提示换新版
ev_has_whitelist() {
	grep -aq 'whitelist' "$1" 2>/dev/null
}

# 提权完那个进程会常驻在后台，占着内核的 tracefs 接口，
# 后面再来的 whitelist 就会一直 [plant] failed after retries。
# KSU 已经在跑的时候可以安全清掉它（root 由 KSU 提供，不靠它了）；
# KSU 没在跑就千万别动——那会儿 root 就是它给的。
reap_stale_daemon() {
	grep -q '^kernelsu ' /proc/modules 2>/dev/null || return 0
	n=0
	for d in /proc/[0-9]*; do
		# argv[0] 和 comm 分别检查，任一命中就杀。
		# setsid 进程 cmdline 为空只能靠 comm；child-hold 的 argv[0] 是
		# /proc/self/exe（base=exe），只有 comm=child-hold 能认出来。
		hit=0
		if [ -r "$d/cmdline" ]; then
			argv0=$(tr '\0' '\n' < "$d/cmdline" 2>/dev/null | head -1)
			case "${argv0##*/}" in
				exploit-vivo*|exploit_vivo*|ev|ev[0-9]*|ev_*|x200_auto*|auto_plant*|child-hold|child-load) hit=1 ;;
			esac
		fi
		[ "$hit" = "0" ] && [ -r "$d/comm" ] && {
			c=$(head -1 "$d/comm" 2>/dev/null)
			case "$c" in
				exploit-vivo*|exploit_vivo*|ev|ev[0-9]*|ev_*|x200_auto*|auto_plant*|child-hold|child-load) hit=1 ;;
			esac
		}
		[ "$hit" = "0" ] && continue
		pid=${d#/proc/}
		[ "$pid" = "$$" ] && continue
		kill -9 "$pid" 2>/dev/null && n=$((n + 1))
	done
	[ "$n" -gt 0 ] && say "清掉 $n 个残留提权进程（占着内核接口，会卡住装载）"
	return 0
}

md5of() { md5sum "$1" 2>/dev/null | cut -d' ' -f1; }

# 从 ko 里取一个 modinfo 字段。
# 注意取最后一条：编译器会把 vermagic 原始串留在别处，靠前那条是编译记录，不是加载校验用的。
ko_field() {
	if command -v strings >/dev/null 2>&1; then
		strings "$1" 2>/dev/null | grep "^$2=" | tail -1
	else
		grep -a -o "$2=[^[:cntrl:]]*" "$1" 2>/dev/null | tail -1
	fi
}

# ------------------------------------------------------------------ 装载 --
# 三条路，按可靠性排：
#   1) ev            —— 最正的路，能过 hks-dfd，但只认它编译时那个内核
#   2) x200_auto     —— 别人那份提权工具，内置多个内核版本的适配，能装任意 ko
#   3) 直接 insmod   —— 没有白名单防护的机器才走得通
ev_load() {
	target="$1"
	[ -f "$target" ] || die "找不到 $target"
	say "目标:      $target"

	KH_VAL=
	tried_ev=0

	if ev=$(find_ev); then
		say "ev:        $ev"
		if ! ev_has_whitelist "$ev"; then
			warn "这个 ev 没有 whitelist 功能（多半是老版提权器，只带 wait/sites）"
			warn "换一个新版本，或者把它改名放到 /data/local/tmp/ev"
		else
			tried_ev=1
			if load_via_ev "$target" "$ev"; then
				echo "RESULT_KH=$KH_VAL"
				echo "RESULT_INIT=1"
				return 0
			fi
			warn "ev 这条路没成，看看还有没有别的通道"
		fi
	else
		say "没找到 ev（/data/local/tmp/ 下常见名字都试过了）"
	fi

	# ev 挂了或者压根没有，试试别人那份自带多版本适配的提权工具
	if x=$(find_x200); then
		say "x200_auto: $x"
		if load_via_x200 "$target" "$x"; then
			echo "RESULT_KH="
			echo "RESULT_INIT=1"
			return 0
		fi
		warn "x200_auto 也没成"
	elif [ "$tried_ev" = "0" ]; then
		say "也没有 x200_auto，只能直接 insmod 了"
	fi

	if [ "$tried_ev" = "1" ] || [ -n "$x" ]; then
		# 有正规通道但都没过去，把原因摊开
		diag_report
		echo "RESULT_KH="
		echo "RESULT_INIT=0"
		return 1
	fi

	load_plain "$target"
}

# 直装：没有 ev 的环境走这里
load_plain() {
	target="$1"
	say "没找到 ev，改用直接 insmod"
	err=/data/adb/.insmod_last.log
	insmod "$target" 2>"$err"
	rc=$?
	if [ "$rc" -eq 0 ]; then
		ok "insmod 成功"
	else
		warn "insmod 失败（rc=$rc）"
		tail -3 "$err" 2>/dev/null | sed 's/^/    /'
		say "若提示 Operation not permitted / EPERM：这台机器有内核白名单防护（vivo 常见）。"
		say "必须放一个 ev 到 /data/local/tmp/ 才能装载，占位文件工具会自己建。"
	fi
	echo "RESULT_KH="
	if [ "$rc" -eq 0 ]; then
		echo "RESULT_INIT=1"
	else
		echo "RESULT_INIT=0"
	fi
	return $rc
}

# 白名单通道：用 bind 挂载替换路径，真实 kernelsu.ko 的内容不动；装完必须还原并校验。
load_via_ev() {
	target="$1"
	ev="$2"

	reap_stale_daemon

	# ev 写死了这个路径。文件本身内容无所谓——下面会被 bind 挂载盖住，
	# 它只是个"挂载点"。没有就临时建一个空文件，省得用户自己准备。
	placeholder=
	if [ ! -e "$REAL" ]; then
		mkdir -p /data/local/tmp 2>/dev/null
		: > "$REAL" && placeholder=1 \
			&& say "占位文件不存在，已临时创建 $REAL"
	fi

	before=$(md5of "$REAL")
	say "kernelsu:  $before"

	mount --bind "$target" "$REAL" || die "bind 挂载失败"
	evlog="$EVLOG"
	# ev 自检 50 次 kread，内核不匹配时会一路卡住（曾见残留进程 park 死）。
	# 外层限时，超时就杀掉走兜底，别让界面干等 4 分钟。
	( cd /data/local/tmp && timeout 45 "$ev" whitelist ) >"$evlog" 2>&1
	rc=$?
	if [ "$rc" = "124" ]; then
		warn "ev 超时（45s），内核读取卡住，转其他通道"
		# timeout 杀的是子进程组里的 ev；兜底按 comm 精确清，防 park 残留占接口
		# （不用 pkill -f，那会误杀命令行里提到这串字的 shell）
		for d in /proc/[0-9]*; do
			[ -r "$d/comm" ] || continue
			c=$(head -1 "$d/comm" 2>/dev/null)
			case "$c" in
				exploit-vivo*|ev|ev[0-9]*) kill -9 "${d#/proc/}" 2>/dev/null ;;
			esac
		done
	fi

	# hks-dfd 的放行标志：1=放行, 0=拒绝
	kh=$(dmesg 2>/dev/null | grep -o 'kh_in_ret=[0-9]*' | tail -1)
	[ -n "$kh" ] && say "hks-dfd:  $kh"

	if [ -n "$VERBOSE" ]; then
		cat "$evlog"
	else
		# 失败时不能只挑 rc=0 那行看——把 ev 自己报的错也带出来
		grep -aE 'init_module|whitelist|write_hash|khs_num|DIRECT_|denied|failed|error|No such|Invalid' "$evlog" | tail -6
		say "（ev 完整输出: $evlog）"
	fi

	umount "$REAL" 2>/dev/null

	# 驱动可能挂 tmpfs 盖住 /data/local/tmp，先摘掉再校验
	if [ "$(md5of "$REAL")" != "$before" ]; then
		warn "kernelsu.ko 未还原，尝试清理 tmpfs 遮盖"
		umount /data/local/tmp 2>/dev/null
		umount "$REAL" 2>/dev/null
	fi

	after=$(md5of "$REAL")
	if [ -n "$placeholder" ]; then
		rm -f "$REAL" 2>/dev/null
		ok "临时占位文件已清理"
	elif [ "$after" = "$before" ]; then
		ok "kernelsu.ko 已还原 ($after)"
	else
		warn "kernelsu.ko 内容异常！当前 $after（原 $before）"
		warn "副本在 /data/adb/kernelsu_6.6.127.ko.bak，必要时手工拷回"
	fi

	# 返回码：0=成功 1=失败（由 ev_load 统一决定要不要兜底）
	init_ok=$(grep -c 'init_module rc=0' "$evlog" 2>/dev/null)
	init_ok=$((init_ok + 0))
	KH_VAL=${kh#*=}
	[ "$init_ok" -gt 0 ] && return 0

	warn "内核没有接受这份驱动（init_module 未成功）"
	return 1
}

# x200_auto（别人那份提权工具）：它内部写死了多个内核版本的适配，
# 而且用 PYB110_KO 指定要装的模块，所以换台机器不用等新版，直接指过去就行。
find_x200() {
	# 优先用 APK 内置的补丁版（park 改成 _exit，装完不残留）。
	# 它在专用路径，不覆盖用户自己那份 /data/local/tmp/x200_auto。
	for p in /data/local/tmp/x200_auto_madeon \
	         /data/local/tmp/x200_auto /data/local/tmp/auto_plant \
	         /data/adb/x200_auto /data/adb/auto_plant; do
		[ -f "$p" ] && [ -x "$p" ] && { echo "$p"; return 0; }
	done
	for p in /data/local/tmp/x200_auto[0-9]* /data/adb/x200_auto[0-9]*; do
		case "$p" in *.log|*.txt|*.ko) continue ;; esac
		[ -f "$p" ] && [ -x "$p" ] && { echo "$p"; return 0; }
	done
	return 1
}

load_via_x200() {
	target="$1"
	tool="$2"
	name=$(ko_field "$target" name 2>/dev/null | cut -d= -f2)
	[ -n "$name" ] || name=ko
	say "模块名:    $name"

	# 这工具装完会停在那儿不退出（park），必须限时，否则界面会一直卡着
	xlog=/data/adb/.x200_last.log
	: > "$xlog"
	( cd /data/local/tmp 2>/dev/null || cd /data/adb
	  PYB110_KO="$target" PYB110_MODNAME="$name" "$tool" --auto ) >"$xlog" 2>&1 &
	pid=$!

	i=0
	while [ "$i" -lt 90 ]; do
		# 不能用 $CAPPROC（捕获模块接口）——它在跑会让轮询第一次就 break。
		# 也看工具日志的 MODULE_LOADED：隐身模块（如 DAS hack）装完自我注销，
		# /proc/modules 里永远看不到，只能靠工具自己报的 init_module 结果。
		grep -qE "^${name}[[:space:]]" /proc/modules 2>/dev/null && break
		[ -d "/sys/module/$name" ] && break
		grep -aq 'MODULE_LOADED' "$xlog" 2>/dev/null && break
		kill -0 "$pid" 2>/dev/null || break
		sleep 1
		i=$((i + 1))
	done
	# 关键：MODULE_LOADED 出现时工具还在跑 churn_timers（它用 POSIX timer 做内存 churn），
	# 此时立刻 kill -9 会打断 timer_delete，timer 悬在内核里；devwh 这类驱动退出时
	# 走 posix_cpu_timers_exit -> timerqueue_del 删到坏节点就 panic（实测崩过）。
	# 让它自己跑完 _exit（补丁版 park 已改成 _exit），给 8 秒宽限；超时才强杀。
	w=0
	while [ "$w" -lt 8 ] && kill -0 "$pid" 2>/dev/null; do
		sleep 1
		w=$((w + 1))
	done
	kill -9 "$pid" 2>/dev/null

	# park 的残留会占住内核接口，清掉。
	# argv[0] 和 comm 都要单独检查：child-hold 的 argv[0] 是 /proc/self/exe（base=exe），
	# 只有 comm=child-hold 能认出来；反过来 setsid 的进程 cmdline 为空，只能靠 comm。
	# 两个都看、任一命中就杀，任一匹配都只认进程名，不会误杀 shell。
	n=0
	for d in /proc/[0-9]*; do
		hit=0
		if [ -r "$d/cmdline" ]; then
			a=$(tr '\0' '\n' < "$d/cmdline" 2>/dev/null | head -1)
			case "${a##*/}" in
				x200_auto*|auto_plant*|child-hold|child-load) hit=1 ;;
			esac
		fi
		[ "$hit" = "0" ] && [ -r "$d/comm" ] && {
			c=$(head -1 "$d/comm" 2>/dev/null)
			case "$c" in
				x200_auto*|auto_plant*|child-hold|child-load) hit=1 ;;
			esac
		}
		[ "$hit" = "0" ] && continue
		cp=${d#/proc/}
		[ "$cp" = "$$" ] && continue
		kill -9 "$cp" 2>/dev/null && n=$((n + 1))
	done
	[ "$n" -gt 0 ] && say "清掉 $n 个残留进程"
	say "耗时 ${i}s"

	grep -aE 'whitelist|\[load\]|LATE_LOAD|X200|init_module|plant|fail' "$xlog" 2>/dev/null | tail -6
	say "（完整输出: $xlog）"

	# 判断成功，两条路：
	#   a) 目标模块在 /proc/modules 或 /sys/module（普通模块）
	#   b) 工具日志出现 init_module ok + MODULE_LOADED（隐身模块，装完自我注销，
	#      /proc/modules 里永远看不到——DAS hack 就是这类）
	# 绝不能用 $CAPPROC：那是捕获模块自己的接口，会让装任何 ko 都误报成功。
	st=0
	grep -qE "^${name}[[:space:]]" /proc/modules 2>/dev/null && st=1
	[ "$st" = "0" ] && [ -d "/sys/module/$name" ] && st=1
	if [ "$st" = "0" ] && grep -aq 'MODULE_LOADED' "$xlog" 2>/dev/null \
	   && grep -aq 'init_module ok' "$xlog" 2>/dev/null; then
		st=1
		say "目标模块是隐身模块（装完自我注销，/proc/modules 看不到），按 init_module 结果判定"
	fi

	if [ "$st" = "1" ]; then
		ok "装载成功"
		return 0
	fi
	warn "没看到装载成功的迹象"
	return 1
}

# ------------------------------------------------------------------ 自检 --
# 给图形界面用的机器可读状态：key=value，一行一个
do_state() {
	echo "root=$(id -u)"
	ev=$(find_ev 2>/dev/null)
	echo "ev=${ev:-none}"
	[ -n "$ev" ] && { ev_has_whitelist "$ev" && echo "ev_wl=1" || echo "ev_wl=0"; }
	if [ -f "$REAL" ]; then
		echo "kernelsu=$(md5of "$REAL")"
	else
		echo "kernelsu=none"
	fi
	if [ -f "$CAPKO" ]; then echo "capko=ok"; else echo "capko=none"; fi
	if [ -e "$CAPPROC" ]; then
		echo "capchan=on"
	else
		echo "capchan=off"
	fi
}

do_check() {
	hr
	say "dastool $VERSION  设备自检"
	hr

	say "root:      $(id -u) / $(id -un 2>/dev/null)"
	[ "$(id -u)" = "0" ] && ok "root 正常" || warn "不是 root，很多操作做不了"

	say "内核:      $(cut -d' ' -f3 /proc/version 2>/dev/null)"
	say "机型:      $(getprop ro.product.model 2>/dev/null)"

	ev=$(find_ev) && ok "ev:        $ev" || warn "没找到 ev（/data/local/tmp/ev*）"

	if [ -f "$REAL" ]; then
		m=$(md5of "$REAL")
		say "kernelsu:  $m"
		[ "$m" = "e4f19e632207142ed60231c0183f91f1" ] && ok "md5 正确" || warn "md5 与已知值不符"
	else
		warn "缺少 $REAL（ev 的 bind 目标 + 还原基准）"
	fi

	[ -f "$CAPKO" ] && ok "捕获模块:  $CAPKO" || warn "缺少捕获模块 $CAPKO"

	if [ -e "$CAPPROC" ]; then
		n=$(cat "$CAPPROC" | wc -c)
		ok "捕获通道:  已就绪，当前缓冲区 $n 字节"
	else
		say "捕获通道:  未开启（运行 cap on）"
	fi

	say "hks-dfd:   $(ls /sys/module | grep -c hooks_defend) 个模块"
	hr
	say "提示: 这类驱动装完会自我注销，lsmod 看不到属于正常，"
	say "      不要用 lsmod 判断装载结果。"
}

# ------------------------------------------------------------------ 诊断 --
# 装载失败时把判定依据全摊开，截图就能定位，不用来回问。
diag_report() {
	[ -n "$DIAG_DONE" ] && return 0
	DIAG_DONE=1
	hr
	say " 诊断报告（整段发给作者即可）"
	hr

	model=$(getprop ro.product.model 2>/dev/null)
	dev=$(getprop ro.product.device 2>/dev/null)
	rel=$(getprop ro.build.version.release 2>/dev/null)
	sdk=$(getprop ro.build.version.sdk 2>/dev/null)
	say "机型:      ${model:-未知} (${dev:-?})"
	say "系统:      Android ${rel:-?} / SDK ${sdk:-?}"
	kv=$(cut -d' ' -f3 /proc/version 2>/dev/null)
	[ -n "$kv" ] || kv=$(uname -r 2>/dev/null)
	say "内核:      ${kv:-未知}"
	say "架构:      $(uname -m 2>/dev/null)"
	say "root:      uid=$(id -u 2>/dev/null) $(id -un 2>/dev/null)"

	ev=$(find_ev 2>/dev/null)
	if [ -n "$ev" ]; then
		say "ev:        $ev  $(wc -c < "$ev" 2>/dev/null) 字节"
		if ev_has_whitelist "$ev"; then
			say "ev 能力:   有 whitelist"
		else
			say "ev 能力:   没有 whitelist（老版提权器，放行不了）"
		fi
	else
		say "ev:        一个都没找到"
	fi
	x=$(find_x200 2>/dev/null)
	if [ -n "$x" ]; then
		say "x200_auto: $x  $(wc -c < "$x" 2>/dev/null) 字节"
	else
		say "x200_auto: 没有"
	fi

	if [ -f "$CAPKO" ]; then
		capv=$(ko_field "$CAPKO" vermagic 2>/dev/null | cut -d= -f2-)
		say "捕获模块:  $(wc -c < "$CAPKO") 字节"
		say "  vermagic $capv"
	else
		say "捕获模块:  缺少 $CAPKO"
	fi

	kn=$(wc -l < /proc/kallsyms 2>/dev/null)
	kn=$((kn + 0))
	if [ "$kn" -lt 100 ]; then
		say "符号表:    读不到（$kn 行，内核限制了 kallsyms）"
	else
		miss=
		for s in register_kprobe unregister_kprobe copy_from_kernel_nofault \
		         alt_cb_patch_nops vmalloc vfree proc_create proc_remove \
		         simple_read_from_buffer; do
			grep -qE "[ 	]$s( |$)" /proc/kallsyms 2>/dev/null || miss="$miss $s"
		done
		if [ -n "$miss" ]; then
			say "缺符号:  $miss"
		else
			say "符号表:    捕获模块需要的符号都在"
		fi
	fi

	if [ -d /sys/kernel/bsp_security ]; then
		say "hks 节点:  $(ls /sys/kernel/bsp_security 2>/dev/null | tr '\n' ' ')"
	else
		say "hks 节点:  不存在（这台机器可能没有 bsp_security 白名单）"
	fi
	say "已加载:    $(ls /sys/module 2>/dev/null | grep -E 'kernelsu|hooks_defend|opensesame' | tr '\n' ' ')"

	hr
	est=$(grep -a 'selftest' "$EVLOG" 2>/dev/null | tail -1)
	[ -n "$est" ] && say "ev 自检:   $est"
	say "ev 日志（$EVLOG，后 15 行）:"
	if [ -s "$EVLOG" ]; then
		tail -15 "$EVLOG" 2>/dev/null | sed 's/^/  /'
	else
		say "  （空——ev 没产生任何输出，多半是没跑起来）"
	fi

	hr
	say "内核日志（相关行，后 12 行）:"
	dmesg 2>/dev/null | grep -iE 'kh_in_ret|hks|dfd|opensesame|load_module|unknown symbol|vermagic|module verification|disagrees' \
		| tail -12 | sed 's/^/  /' || true

	ev_verdict
	hr
}

# ev 日志里如果出现"读内核自检全挂"，后面所有步骤都是空转。
# 这种情况换操作、换 APK 都没用，必须换一份适配本机内核的 ev。
ev_verdict() {
	[ -s "$EVLOG" ] || return 0
	grep -qa 'kread unreliable' "$EVLOG" 2>/dev/null || return 0
	st=$(grep -a 'selftest' "$EVLOG" 2>/dev/null | tail -1)
	hr
	warn "结论：这份 ev 在本机干不了活"
	say "  自检行:  ${st:-（无）}"
	say "  它的「读内核」原语全部失败，随后自己放弃了模块遍历，"
	say "  白名单一个字都没写进去——所以后面必然装不上任何模块。"
	say "  原因:    ev 是按另一版内核做的，本机内核指纹变了，它认不出。"
	if find_x200 >/dev/null 2>&1; then
		say "  怎么办:  本机有 x200_auto，装载时会自动改走那条通道，不用管 ev。"
	else
		say "  怎么办:  换一份适配本机内核的提权工具。换 APK、重复点、换 ko 都无效。"
	fi
	hr
}

# ------------------------------------------------------------ 适配信息 --
# 换 ev、重编捕获模块时要对齐的参数，集中成一份。给做适配的人看。
adapt_block() {
	say "================ MADEON 适配信息 ================"
	say "设备:      $(getprop ro.product.model 2>/dev/null) ($(getprop ro.product.device 2>/dev/null))"
	say "系统:      Android $(getprop ro.build.version.release 2>/dev/null) / SDK $(getprop ro.build.version.sdk 2>/dev/null)"
	say "补丁:      $(getprop ro.build.version.security_patch 2>/dev/null)"
	say "指纹:      $(getprop ro.build.fingerprint 2>/dev/null)"

	kv=$(cut -d' ' -f3 /proc/version 2>/dev/null)
	say "内核:      ${kv:-未知}"
	say "内核构建:  $(uname -v 2>/dev/null)"
	say "架构:      $(uname -m 2>/dev/null)"
	say "root:      uid=$(id -u 2>/dev/null)"

	if [ -d /sys/kernel/bsp_security ]; then
		say "hks 节点:"
		for f in /sys/kernel/bsp_security/*; do
			b=${f##*/}
			c=$(head -c 32 "$f" 2>/dev/null | tr -d '\n')
			printf '  %-14s %s\n' "$b" "${c:-?}"
		done
	else
		say "hks 节点:  不存在"
	fi
	mods=$( { ls /sys/module 2>/dev/null; sed -n 's/^\([A-Za-z0-9_]*\) .*/\1/p' /proc/modules 2>/dev/null; } \
		| grep -E '^(kernelsu|hooks_defend|opensesame)$' | sort -u | tr '\n' ' ')
	say "已加载:    $mods"

	kn=$(wc -l < /proc/kallsyms 2>/dev/null)
	kn=$((kn + 0))
	miss=
	if [ "$kn" -gt 100 ]; then
		first=$(grep -m1 ' T ' /proc/kallsyms 2>/dev/null | cut -d' ' -f1)
		case "$first" in
			0000000000000000*) say "kallsyms:  $kn 行，符号名可读、地址被屏蔽（kptr_restrict=$(cat /proc/sys/kernel/kptr_restrict 2>/dev/null)）" ;;
			*) say "kallsyms:  $kn 行，符号名与地址都可读" ;;
		esac
		for s in register_kprobe unregister_kprobe copy_from_kernel_nofault \
		         alt_cb_patch_nops vmalloc vfree proc_create proc_remove \
		         simple_read_from_buffer; do
			grep -qE "[ 	]$s( |$)" /proc/kallsyms 2>/dev/null || miss="$miss $s"
		done
		[ -n "$miss" ] && say "缺符号:  $miss" || say "符号:      捕获模块所需的都在"
	else
		say "kallsyms:  读不到（$kn 行）"
	fi

	if [ -f "$CAPKO" ]; then
		capv=$(ko_field "$CAPKO" vermagic 2>/dev/null | cut -d= -f2-)
		say "捕获模块:  $(wc -c < "$CAPKO") 字节  md5 $(md5of "$CAPKO")"
		say "  vermagic  $capv"
		if [ -n "$kv" ] && [ -n "$capv" ]; then
			say "  应改成    $kv ${capv#* }"
		fi
	fi

	ev=$(find_ev 2>/dev/null)
	if [ -n "$ev" ]; then
		say "ev:        $ev"
		say "  $(wc -c < "$ev") 字节  md5 $(md5of "$ev")"
		ev_has_whitelist "$ev" && say "  带 whitelist" || say "  不带 whitelist（老版）"
	else
		say "ev:        没找到"
	fi
	x=$(find_x200 2>/dev/null)
	[ -n "$x" ] && say "x200_auto: $x  $(wc -c < "$x") 字节"

	if [ -s "$EVLOG" ]; then
		say "ev 自检:   $(grep -a 'selftest' "$EVLOG" 2>/dev/null | tail -1)"
		say "ev 关键行:"
		grep -aE 'g\(7\)|verification failed|slide=|hooks_defend mod|refusing|\[bsp\]|init_module|DIRECT_WHITELIST' \
			"$EVLOG" 2>/dev/null | head -8 | sed 's/^/  /'
	fi

	say "------------------------------------------------"
	if grep -qa 'kread unreliable' "$EVLOG" 2>/dev/null; then
		say "结论:      ev 读内核失效 → 需要适配本机内核的 ev"
	elif [ -e "$CAPPROC" ]; then
		say "结论:      当前可用"
	else
		say "结论:      未就绪，对照上面缺项"
	fi
	say "================================================"
}

# 打出来同时存一份，方便直接发出去
adapt_export() {
	mkdir -p /sdcard/Download 2>/dev/null
	out=/sdcard/Download/madeon_adapt.txt
	if command -v tee >/dev/null 2>&1; then
		adapt_block | tee "$out"
		if [ -s "$out" ]; then
			hr
			ok "已存到 $out"
		fi
	else
		adapt_block
	fi
}

# ------------------------------------------------------------------ 捕获 --
cap_on() {
	need_root
	[ -f "$CAPKO" ] || die "缺少捕获模块 $CAPKO（先 adb push evcap.ko /data/adb/）"
	if [ -e "$CAPPROC" ]; then
		ok "捕获模块已在运行"
		return 0
	fi
	# 捕获模块是按 6.6 内核编的，别的内核结构体对不上，装不上要提前说清
	kv=$(cut -d' ' -f3 /proc/version 2>/dev/null)
	case "$kv" in
		6.6.*) ;;
		*) warn "本机内核是 ${kv:-未知}，捕获模块只针对 6.6 编译过，装载大概率失败" ;;
	esac
	say "正在装载捕获模块…"
	ev_load "$CAPKO"
	if [ -e "$CAPPROC" ]; then
		ok "捕获已就绪"
		say "现在去跑目标程序（那个加密的 .sh），完事回来执行:"
		say "    sh $0 cap save"
	else
		warn "捕获模块没能起来"
		diag_report
		say "换 ev 或重编捕获模块时，跑 sh $0 adapt 出适配信息"
		exit 1
	fi
}

cap_off() {
	need_root
	rmmod "$CAPMOD" 2>/dev/null
	if [ -e "$CAPPROC" ]; then
		warn "卸载失败（可能被占用）"
	else
		ok "捕获模块已卸载"
	fi
}

cap_save() {
	need_root
	[ -e "$CAPPROC" ] || die "捕获通道没开，先执行 cap on"
	n=$(cat "$CAPPROC" | wc -c)
	n=$((n + 0))
	[ "$n" -gt 0 ] || die "缓冲区是空的——目标程序还没跑，或者没走到 init_module"

	out="${1:-}"
	if [ -z "$out" ]; then
		mkdir -p "$OUTDIR"
		sum=$(cat "$CAPPROC" | sha256sum | cut -c1-8)
		out="$OUTDIR/cap_${sum}_${n}.ko"
	fi

	cat "$CAPPROC" > "$out" || die "写出失败: $out"
	LAST_SAVED="$out"
	ok "已保存 $out（$n 字节）"
	say "  sha256:   $(sha256sum "$out" | cut -d' ' -f1)"
	say "  name:     $(ko_field "$out" name)"
	say "  vermagic: $(ko_field "$out" vermagic)"
	hr
	say "下一步可以直接用 ev 装载它:"
	say "    sh $0 load $out"
}

# 给图形界面用：等缓冲 → 存盘 → 导出到 /sdcard/Download，并打印机器可读结果
cap_auto() {
	need_root
	[ -e "$CAPPROC" ] || die "捕获通道没开，先点「开启捕获」"
	say "等待目标程序把驱动交给内核（最多 30 秒）…"
	i=0
	n=0
	while [ "$i" -lt 30 ]; do
		n=$(cat "$CAPPROC" | wc -c)
		n=$((n + 0))
		[ "$n" -gt 0 ] && break
		sleep 1
		i=$((i + 1))
	done
	[ "$n" -gt 0 ] || die "没等到数据——目标程序没跑，或者它没走到装载这一步"

	LAST_SAVED=""
	cap_save >/dev/null
	[ -n "$LAST_SAVED" ] || die "存盘失败"
	[ -f "$LAST_SAVED" ] || die "存盘失败: $LAST_SAVED 不存在"

	mkdir -p /sdcard/Download
	cp -f "$LAST_SAVED" /sdcard/Download/ 2>/dev/null
	dest="/sdcard/Download/$(basename "$LAST_SAVED")"
	[ -f "$dest" ] || die "导出失败（/sdcard/Download 不可写？）"

	ok "已捕获 $(wc -c < "$LAST_SAVED") 字节"
	say "  文件: $dest"
	echo "RESULT_SIZE=$(wc -c < "$LAST_SAVED")"
	echo "RESULT_FILE=$(basename "$LAST_SAVED")"
	echo "RESULT_SHA=$(sha256sum "$LAST_SAVED" | cut -c1-16)"
	echo "RESULT_NAME=$(ko_field "$LAST_SAVED" name | cut -d= -f2)"
}

cap_watch() {
	need_root
	[ -e "$CAPPROC" ] || die "捕获通道没开，先执行 cap on"
	say "等待目标程序触发 load_module（最多 300 秒，Ctrl-C 退出）…"
	i=0
	while [ "$i" -lt 150 ]; do
		n=$(cat "$CAPPROC" | wc -c)
		n=$((n + 0))
		if [ "$n" -gt 0 ]; then
			say "捕获到 $n 字节"
			cap_save
			return 0
		fi
		sleep 2
		i=$((i + 1))
	done
	die "超时，缓冲区仍为空"
}

# ------------------------------------------------------------------ 菜单 --
pick_ko() {
	hr
	say "可装载的 ko："
	k=0
	list=""
	for f in /data/adb/*.ko /data/local/tmp/*.ko /data/adb/ko_capture/*.ko; do
		[ -f "$f" ] || continue
		k=$((k + 1))
		printf '  %2d) %s\n' "$k" "$f"
		list="$list $f"
	done
	[ "$k" -gt 0 ] || { warn "一个都没找到"; return 1; }
	printf '选择编号（或直接输入完整路径）: '
	read -r sel
	case "$sel" in
		*/*) echo "$sel" ;;
		''|*[!0-9]*) warn "输入无效"; return 1 ;;
	esac
	i=0
	for f in $list; do
		i=$((i + 1))
		[ "$i" = "$sel" ] && { echo "$f"; return 0; }
	done
	warn "编号超出范围"
	return 1
}

menu() {
	while :; do
		hr
		say " dastool $VERSION"
		hr
		say "  1) 环境自检"
		say "  2) 用 ev 装载驱动"
		say "  3) 开启捕获"
		say "  4) 等待并保存捕获结果"
		say "  5) 立刻保存当前缓冲区"
		say "  6) 关闭捕获"
		say "  7) 诊断报告（装不上时用）"
		say "  8) 适配信息（换 ev / 重编模块时用）"
		say "  0) 退出"
		printf ' 请选择: '
		read -r c
		case "$c" in
			1) do_check ;;
			2) f=$(pick_ko) && ev_load "$f" ;;
			3) cap_on ;;
			4) cap_watch ;;
			5) cap_save ;;
			6) cap_off ;;
			7) diag_report ;;
			8) adapt_export ;;
			0) exit 0 ;;
			*) warn "无效选择" ;;
		esac
		echo
	done
}

# ------------------------------------------------------------------ 入口 --
[ "$1" = "-v" ] && { VERBOSE=1; shift; }

case "$1" in
	check) do_check ;;
	state) do_state ;;
	diag)  need_root
	       mkdir -p /sdcard/Download 2>/dev/null
	       if command -v tee >/dev/null 2>&1; then
	               diag_report | tee /sdcard/Download/madeon_diag.txt
	               say "报告也已存到 /sdcard/Download/madeon_diag.txt"
	       else
	               diag_report
	       fi
	       ;;
	adapt) need_root; adapt_export ;;
	load)  need_root; [ -n "$2" ] || die "用法: load <ko 路径>"; ev_load "$2" ;;
	cap)
		case "$2" in
			on)    cap_on ;;
			off)   cap_off ;;
			save)  cap_save "$3" ;;
			auto)  cap_auto ;;
			watch) cap_watch ;;
			*)     die "用法: cap on|off|save|auto|watch" ;;
		esac
		;;
	''|menu) menu ;;
	*) die "未知命令: $1（check|load|cap|diag|adapt|menu）" ;;
esac

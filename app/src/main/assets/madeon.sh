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
#
#  必须 root 运行:  su -c "sh /data/adb/dastool.sh"
# ============================================================================

VERSION="1.2"
VERBOSE="${DASTOOL_VERBOSE:-}"

REAL=/data/local/tmp/kernelsu.ko
CAPKO=/data/adb/evcap.ko
CAPPROC=/proc/opensesame_cap
CAPMOD=opensesame
OUTDIR=/data/adb/ko_capture

say()  { echo "$*"; }
warn() { echo "[!] $*"; }
ok()   { echo "[ok] $*"; }
die()  { echo "[x] $*" >&2; exit 1; }
hr()   { echo "------------------------------------------------------------"; }

need_root() {
	[ "$(id -u)" = "0" ] || die "需要 root：su -c \"sh $0 $*\""
}

# 98260 提权工具和 ev 是同一个程序，只是名字不同（exploit-vivo / ev / ev853237 …）。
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

# 老版提权器（OS6 那批 62KB 的）只有 wait/sites，没有 whitelist，得拦下来提示换新版
ev_has_whitelist() {
	grep -aq 'whitelist' "$1" 2>/dev/null
}

# 提权完那个 exploit-vivo 会常驻在后台，占着内核的 tracefs 接口，
# 后面再来的 whitelist 就会一直 [plant] failed after retries。
# KSU 已经在跑的时候可以安全清掉它（root 由 KSU 提供，不靠它了）；
# KSU 没在跑就千万别动——那会儿 root 就是它给的。
reap_stale_daemon() {
	grep -q '^kernelsu ' /proc/modules 2>/dev/null || return 0
	n=0
	for d in /proc/[0-9]*; do
		[ -r "$d/cmdline" ] || continue
		# 只看 argv[0]（程序名）。整条命令行里只是"提到"这几个字的 shell 不能误杀。
		argv0=$(tr '\0' '\n' < "$d/cmdline" 2>/dev/null | head -1)
		[ -n "$argv0" ] || continue
		base=${argv0##*/}
		case "$base" in
			exploit-vivo*|exploit_vivo*|ev|ev[0-9]*|ev_*) ;;
			*) continue ;;
		esac
		pid=${d#/proc/}
		[ "$pid" = "$$" ] && continue
		kill -9 "$pid" 2>/dev/null && n=$((n + 1))
	done
	[ "$n" -gt 0 ] && say "清掉 $n 个残留提权进程（占着内核接口，会卡住装载）"
	return 0
}

md5of() { md5sum "$1" 2>/dev/null | cut -d' ' -f1; }

# 从 ko 里取一个 modinfo 字段（strings 优先，toybox 不一定有就退回 grep -a）
ko_field() {
	if command -v strings >/dev/null 2>&1; then
		strings "$1" 2>/dev/null | grep "^$2=" | head -1
	else
		grep -a -o "$2=[^[:cntrl:]]*" "$1" 2>/dev/null | head -1
	fi
}

# ------------------------------------------------------------------ 装载 --
# 有 ev 就走白名单通道（能过 hks-dfd，vivo 这类机器必须）；
# 没有 ev 就退回直接 insmod（普通 KSU 机器够用，vivo 上会被拒）。
ev_load() {
	target="$1"
	[ -f "$target" ] || die "找不到 $target"
	say "目标:      $target"

	if ev=$(find_ev); then
		say "ev:        $ev"
		if ! ev_has_whitelist "$ev"; then
			warn "这个 ev 没有 whitelist 功能（多半是老版提权器，只带 wait/sites）"
			warn "换一个新版 98260 工具再试，或者把它改名放到 /data/local/tmp/ev"
			load_plain "$target"
			return $?
		fi
		load_via_ev "$target" "$ev"
	else
		say "没找到 ev（/data/local/tmp/exploit-vivo 或 ev*）"
		load_plain "$target"
	fi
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
	evlog=/data/adb/.ev_last.log
	( cd /data/local/tmp && "$ev" whitelist ) >"$evlog" 2>&1
	rc=$?

	# hks-dfd 的放行标志：1=放行, 0=拒绝
	kh=$(dmesg 2>/dev/null | grep -o 'kh_in_ret=[0-9]*' | tail -1)
	[ -n "$kh" ] && say "hks-dfd:  $kh"

	if [ -n "$VERBOSE" ]; then
		cat "$evlog"
	else
		grep -E '^\[al\] (init_module|DIRECT_WHITELIST)' "$evlog" | tail -2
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

	# 给图形界面用的机器可读结果
	echo "RESULT_KH=${kh#*=}"
	echo "RESULT_INIT=$(grep -c 'init_module rc=0' "$evlog" 2>/dev/null)"
	return $rc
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

# ------------------------------------------------------------------ 捕获 --
cap_on() {
	need_root
	[ -f "$CAPKO" ] || die "缺少捕获模块 $CAPKO（先 adb push evcap.ko /data/adb/）"
	if [ -e "$CAPPROC" ]; then
		ok "捕获模块已在运行"
		return 0
	fi
	say "正在装载捕获模块…"
	ev_load "$CAPKO"
	if [ -e "$CAPPROC" ]; then
		ok "捕获已就绪"
		say "现在去跑目标程序（那个加密的 .sh），完事回来执行:"
		say "    sh $0 cap save"
	else
		die "捕获模块没能起来，检查 dmesg | grep opensesame"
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
	*) die "未知命令: $1（check|load|cap|menu）" ;;
esac

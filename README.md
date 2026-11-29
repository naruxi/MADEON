# MADEON

Android 内核模块（.ko）装载与明文提取工具。

界面两个页签：**刷入驱动** / **提取驱动**。纯平台 API，无第三方依赖，APK 37KB。

**下载**：[Releases](https://github.com/naruxi/MADEON/releases) → `MADEON-1.5.apk`

作者：**酷安 @公子樱樱樱** ｜ 项目：[naruxi/MADEON](https://github.com/naruxi/MADEON)

> 仅供在自己拥有并已 root 的设备上做驱动调试 / 逆向学习。

---

## 致谢

**技术灵感来自 mu667。** 内核侧的注入思路、`hks-dfd` 白名单的绕过方式，来自对 mu667 发布的工具（Moon）的学习与对照分析。

本仓库不包含任何提权二进制——`ev` 需要自备，放到 `/data/local/tmp/` 即可（工具会自动找 `ev*`）。

---

## 它解决的两个问题

**一、在被内核防护拦着的机器上装载 .ko。** 某些厂商内核（如 vivo 的 `hks-dfd`）会用哈希白名单挡 `init_module`，用户态 root 写不进白名单节点（`/sys/kernel/bsp_security/{khs_num,write_hash}` 一律 `EINVAL`，不是权限问题，是凭据上下文校验）。工具走的是现成的提权程序 `ev` 的 `whitelist` 子命令——它伪造内核凭据，能从内核上下文写入白名单。

**二、从"不落地"的加密加载器里取出明文 ko。** 有些驱动包是 51MB 的加密 .sh，按页解密进 `secretmem`，窗口只有 200ms，跑起来还会关 USB 调试。用户态手段（冻结进程、读 `/proc/pid/mem`、seccomp TRAP、mmap 巡检、ptrace）全部走死。工具换了个位置：**在内核里等它**——`load_module(struct load_info *info, ...)` 入口处 `info->hdr` 已经是解密完、vermagic 改好的完整镜像，一个 kprobe 抄进预分配缓冲，用户态从 `/proc` 读出来。没有竞态，没有窗口。

---

## 用法

### 前置

**本工具面向 vivo 这类带内核模块白名单（`hks-dfd`）的机型。** 三件事先说清楚：

**1. 必须已 root。** 自己的 KSU / SukiSU / ReZukiSU 都行。

**2. 不需要额外准备 `ev` —— 提权用的那个工具本身就是 `ev`。**

CVE-2026-98260 的提权工具和 `ev` 是**同一个程序的两个名字**，只差运行参数：

```
exploit-vivo            ← 拿 root（你提权时跑的就是这个）
exploit-vivo whitelist  ← 给驱动放行（工具内部就是这么调的）
```

工具会自动在 `/data/local/tmp/` 和 `/data/adb/` 下找：`ev`、`ev853237`、`exploit-vivo` 等常见名字。
找到后会检查它带不带 `whitelist` 功能——老版提权器（OS6 那批 62KB，只有 `wait`/`sites`）会被拦下并提示换新版。

> 本仓库**不分发**这个二进制。找不到它时，vivo 上装载一律 `errno=1 EPERM`，工具会直接告诉你去哪放。

**3. 占位文件不用管。**
`ev` 写死了读 `/data/local/tmp/kernelsu.ko`，但那只是个挂载点：

- 没有就临时建个空文件，装完自动删
- 本来就有（KernelSU 本体）就 `mount --bind` 注入，装完 `umount` 还原并校验 md5，一个字节不动

**提取功能的额外门槛**：内置 `evcap.ko` 是 6.6.127 一代内核编的，别的内核版本装不上，
得改 vermagic 重编（仓库带源码和 CI，改一下重跑 Actions 就行）。

> 没有白名单防护的普通 KSU 机器也能用（会退回直接 `insmod`），但这不是目标场景。

### 刷入驱动

点「选择文件并装载」。

- 选 `.ko` → 直接装
- 选 `.sh` → **自动把包在里面的 ko 拆出来**再装（按 ELF 魔数定位、按节头表算边界，不会带上后面的 shell 尾巴）

装载流程：bind 到 `kernelsu.ko` → 跑 `ev whitelist` → umount 还原 → 校验 md5，原文件一个字节都不动。

### 提取驱动

三步，按顺序点：

1. **开启捕获** — 把捕获模块装进内核
2. **去运行那个 .sh** — 切出去，用你平时的方式跑它。跑完报加载失败也没关系
3. **保存并导出** — 自动等驱动到位，存盘，并导出到 `/sdcard/Download`

拿到的就是它交给内核的明文 ko，可以直接拿去「刷入驱动」页签装。

### 怎么判断装载成功

界面上会直接写「内核已放行 / 被内核拒绝」。底层的判据是 `kh_in_ret`：

- `kh_in_ret=1` → **放行**
- `kh_in_ret=0` → **被拒**（哈希不在白名单）

**不要用 `lsmod` 判断。** 这类驱动（虚拟触控、内存改写类）装完会自我注销，`/proc/modules` 和 `/sys/module` 里都看不见，但驱动实际在跑。也不要信 `ev` 自己打的 `KSU_LOADED`——它只检查 `/proc/modules` 里有没有 `kernelsu`，而 kernelsu 是常驻的，所以永远为真。

---

## 构建

```bash
gradle assembleDebug
```

或直接推到 GitHub，`.github/workflows/apk.yml` 会自动编出 APK（artifact 名 `MADEON-apk`）。

工程里带了一个 `MADEON.jks`（密码 `MADEON123`），纯粹为了让 CI 每次出的包签名一致、能覆盖安装。**这是公开的测试密钥，不要用于任何正式用途**；要自己发布就换一个。

---

## 文件说明

| 文件 | 作用 |
|---|---|
| `app/src/main/java/com/MADEON/MainActivity.java` | 全部界面与逻辑，约 400 行 |
| `app/src/main/assets/madeon.sh` | 设备端 shell 主体：ev 装载、捕获控制、落盘 |
| `app/src/main/assets/evcap.ko` | 捕获模块，kprobe 挂 `load_module` |
| `app/src/main/res/` | 纯 XML 界面（无 androidx） |

`madeon.sh` 也可以完全脱离 App 在终端里用：

```bash
su -c "sh /data/adb/madeon.sh"          # 菜单
su -c "sh /data/adb/madeon.sh check"    # 自检
su -c "sh /data/adb/madeon.sh load x.ko"
su -c "sh /data/adb/madeon.sh cap on|save|off"
```

---

## 踩过的坑

| 现象 | 真实原因 | 处理 |
|---|---|---|
| `errno=1 EPERM` | `kh_in_ret=0`，哈希不在白名单，跟 SELinux 无关 | 走 `ev whitelist`，别看 SELinux 审计 |
| 装完 `lsmod` 看不到 | 驱动自我注销，属正常 | 用 `kh_in_ret` 判断，别重复装 |
| `/data/local/tmp` 突然变空 | 某类驱动 init 里 `mount -t tmpfs` 盖住了 | `umount /data/local/tmp`，**不要重启** |
| 应用 `exec("su")` 报 EACCES | KSU 是 late-load 的，`su` 只挂在 shell 的挂载命名空间，应用进程里没这个路径 | 重启一次 zygote，新起的应用进程即可看到 |
| 捕获保存报"缓冲区是空的" | 点太早，目标程序还没走到 `load_module` | v1.1 起自动等 30 秒 |
| 装不上去，签名冲突 | CI 每次生成新 debug 密钥 | 已固化 `madeon.jks` |

---

## 已验证

在 vivo V2405A（内核 6.6.127）上实测：

- 装载任意 ko：`kh_in_ret=1`
- 从 51MB 加密加载器里捕获明文驱动：122112 字节，两次运行 sha256 完全一致（`ffe8747e9392d031...`）
- 捕获模块对 `info->hdr` 做三重校验（内核地址 / 长度 4096~16M / 前 4 字节 `\x7fELF`），校验不过直接跳过，不会读飞 panic

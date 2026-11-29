package com.madeon;

import android.app.Activity;
import android.content.Intent;
import android.database.Cursor;
import android.net.Uri;
import android.os.Bundle;
import android.provider.OpenableColumns;
import android.text.method.ScrollingMovementMethod;
import android.view.View;
import android.widget.ScrollView;
import android.widget.TextView;

import java.io.BufferedReader;
import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileOutputStream;
import java.io.InputStream;
import java.io.InputStreamReader;
import java.io.OutputStream;
import java.util.ArrayList;
import java.util.List;
import java.util.concurrent.TimeUnit;

/**
 * 两个页签，互不干扰：
 *   刷入 —— 选一个 .ko（或 .sh，自动拆出里面的 ko）装进内核
 *   提取 —— 开捕获 / 跑目标程序 / 保存导出
 */
public class MainActivity extends Activity {

    private static final int REQ_FILE = 1001;

    private static final String PROJECT_URL = "https://github.com/naruxi/MADEON";
    private static final String AUTHOR_ID = "@公子樱樱樱";

    private static final int TAB_FLASH = 0;
    private static final int TAB_CAPTURE = 1;

    private TextView chip;
    private TextView logView;
    private TextView flashResult;
    private TextView capResult;
    private TextView tabFlash;
    private TextView tabCapture;
    private TextView btnLogToggle;
    private ScrollView panelFlash;
    private ScrollView panelCapture;
    private ScrollView scrollLog;

    private boolean logOpen = false;
    private volatile boolean busy = false;
    private final List<View> actionViews = new ArrayList<>();

    // ─────────────────────────────────────────────────────────── 生命周期 ──

    @Override
    protected void onCreate(Bundle b) {
        super.onCreate(b);
        setContentView(R.layout.activity_main);

        chip = findViewById(R.id.chip);
        logView = findViewById(R.id.log);
        flashResult = findViewById(R.id.flashResult);
        capResult = findViewById(R.id.capResult);
        tabFlash = findViewById(R.id.tabFlash);
        tabCapture = findViewById(R.id.tabCapture);
        btnLogToggle = findViewById(R.id.btnLogToggle);
        panelFlash = findViewById(R.id.panelFlash);
        panelCapture = findViewById(R.id.panelCapture);
        scrollLog = findViewById(R.id.scroll);

        logView.setMovementMethod(new ScrollingMovementMethod());

        actionViews.add(findViewById(R.id.btnLoad));
        actionViews.add(findViewById(R.id.btnCapOn));
        actionViews.add(findViewById(R.id.btnCapSave));
        actionViews.add(findViewById(R.id.btnCapOff));

        tabFlash.setOnClickListener(v -> showTab(TAB_FLASH));
        tabCapture.setOnClickListener(v -> showTab(TAB_CAPTURE));

        btnLogToggle.setOnClickListener(v -> toggleLog());
        findViewById(R.id.btnClear).setOnClickListener(v -> logView.setText(""));

        findViewById(R.id.btnLoad).setOnClickListener(v -> pickFile());
        findViewById(R.id.btnCapOn).setOnClickListener(v -> doCapOn());
        findViewById(R.id.btnCapSave).setOnClickListener(v -> doCapSave());
        findViewById(R.id.btnCapOff).setOnClickListener(v -> doCapOff());

        findViewById(R.id.btnGithub).setOnClickListener(v -> openUrl(PROJECT_URL));
        findViewById(R.id.btnAuthor).setOnClickListener(v -> copyAuthor());

        log("MADEON 1.9\n");
        startup();
    }

    private void showTab(int which) {
        boolean flash = which == TAB_FLASH;
        panelFlash.setVisibility(flash ? View.VISIBLE : View.GONE);
        panelCapture.setVisibility(flash ? View.GONE : View.VISIBLE);

        tabFlash.setBackgroundResource(flash ? R.drawable.bg_tab_on : R.drawable.bg_tab_off);
        tabFlash.setTextColor(flash ? 0xFF8ED0F5 : 0xFF71828F);
        tabCapture.setBackgroundResource(flash ? R.drawable.bg_tab_off : R.drawable.bg_tab_on);
        tabCapture.setTextColor(flash ? 0xFF71828F : 0xFF8ED0F5);
    }

    private void toggleLog() {
        logOpen = !logOpen;
        scrollLog.setVisibility(logOpen ? View.VISIBLE : View.GONE);
        btnLogToggle.setText(logOpen ? "运行日志  ▴" : "运行日志  ▾");
    }

    private void openUrl(String url) {
        try {
            startActivity(new Intent(Intent.ACTION_VIEW, Uri.parse(url)));
        } catch (Exception e) {
            log("[x] 打不开链接：" + url + "\n");
        }
    }

    private void copyAuthor() {
        try {
            android.content.ClipboardManager cm = (android.content.ClipboardManager)
                    getSystemService(android.content.Context.CLIPBOARD_SERVICE);
            if (cm != null) {
                cm.setPrimaryClip(android.content.ClipData.newPlainText("酷安", AUTHOR_ID));
                log("[i] 已复制酷安账号 " + AUTHOR_ID + "\n");
            }
        } catch (Exception e) {
            log("[i] 作者酷安 " + AUTHOR_ID + "\n");
        }
    }

    // ──────────────────────────────────────────────────────── 启动自检 ──

    private void startup() {
        if (!beginBusy()) {
            return;
        }
        setChip(0, "检测中…");
        new Thread(() -> {
            try {
                String r = exec("id -u", 30000);
                if (r == null || !"0".equals(firstLine(r))) {
                    setChip(2, r == null ? "拿不到 root" : "root 被拒绝");
                    setResult(flashResult, false,
                            "这个工具必须有 root 才能用。\n"
                                    + "在 KernelSU（或 SukiSU / ReZukiSU）管理器里给 MADEON 授权，然后重新打开应用。");
                    return;
                }
                setChip(1, "root 已就绪");
                log("[ok] root 已授权\n");

                String out = release(false);
                if (out.startsWith("ERR")) {
                    log("[x] 工具文件释放失败: " + out + "\n");
                    setResult(flashResult, false, "工具文件没释放成功，重启应用再试一次。");
                } else {
                    log("[ok] 工具已就绪\n");
                }
            } finally {
                endBusy();
            }
        }).start();
    }

    /** 把内置脚本与捕获模块写到 /data/adb。返回 "OK" 或 "ERR..."。 */
    private String release(boolean verbose) {
        File cache = getCacheDir();
        if (!stage("madeon.sh", new File(cache, "madeon.sh"))
                || !stage("evcap.ko", new File(cache, "evcap.ko"))) {
            return "ERR 内置资源解压失败";
        }
        String cmd = "cp " + cache + "/madeon.sh /data/adb/madeon.sh; "
                + "chmod 755 /data/adb/madeon.sh; "
                + "cp " + cache + "/evcap.ko /data/adb/evcap.ko; "
                + "chmod 644 /data/adb/evcap.ko; "
                + "ls /data/adb/madeon.sh /data/adb/evcap.ko";
        String r = exec(cmd, 40000);
        if (r == null) {
            return "ERR 没有响应";
        }
        if (verbose) {
            log(r + "\n");
        }
        return r.contains("madeon.sh") ? "OK" : ("ERR " + r.trim());
    }

    // ────────────────────────────────────────────────────────── 刷入 ──

    private void pickFile() {
        Intent i = new Intent(Intent.ACTION_OPEN_DOCUMENT);
        i.addCategory(Intent.CATEGORY_OPENABLE);
        i.setType("*/*");
        try {
            startActivityForResult(i, REQ_FILE);
        } catch (Exception e) {
            log("[x] 打不开文件选择器: " + e.getMessage() + "\n");
        }
    }

    @Override
    protected void onActivityResult(int req, int res, Intent data) {
        super.onActivityResult(req, res, data);
        if (req == REQ_FILE && res == RESULT_OK && data != null && data.getData() != null) {
            doFlash(data.getData(), queryName(data.getData()));
        }
    }

    private void doFlash(final Uri uri, final String name) {
        if (!beginBusy()) {
            return;
        }
        log("— 刷入 " + name + " —\n");
        setResult(flashResult, false, "正在处理 " + name + " …\n走内核白名单，大约 10~40 秒。");

        new Thread(() -> {
            try {
                byte[] data = readAll(uri);
                if (data == null || data.length == 0) {
                    setResult(flashResult, false, "读不到这个文件。换一个文件试试。");
                    return;
                }

                int off = elfOffset(data);
                String kind;
                byte[] ko;
                if (off < 0) {
                    log("[x] 文件里找不到 ELF 头\n");
                    setResult(flashResult, false,
                            "这个文件里没有可装载的驱动。\n"
                                    + "要么选错了文件，要么它用了真正的加密（那种得走「提取驱动」页签）。");
                    return;
                } else if (off == 0) {
                    kind = "本身就是 ko";
                    ko = data;
                } else {
                    kind = "从包里的偏移 " + off + " 处拆出 ko";
                    ko = sliceKo(data, off);
                    if (ko == null) {
                        setResult(flashResult, false, "这个包的结构看不懂，拆不出完整的驱动。");
                        return;
                    }
                }
                log("[" + kind + "] " + ko.length + " 字节\n");

                File f = new File(getCacheDir(), "flash.ko");
                try (OutputStream os = new FileOutputStream(f)) {
                    os.write(ko);
                }
                log("已暂存 " + f.length() + " 字节，开始装载…\n");

                String out = exec("sh /data/adb/madeon.sh load " + f.getAbsolutePath(), 240000);
                if (out == null) {
                    setResult(flashResult, false, "没有响应，root 可能没授权。");
                    return;
                }
                log(out + "\n");
                reportFlash(out, kind, ko.length);
            } catch (Exception e) {
                setResult(flashResult, false, "处理失败: " + e.getMessage());
                log("[x] " + e + "\n");
            } finally {
                endBusy();
            }
        }).start();
    }

    private void reportFlash(String out, String kind, int size) {
        String kh = field(out, "RESULT_KH");
        String head = "文件：" + kind + "，" + size + " 字节\n\n";

        if ("1".equals(kh)) {
            setResult(flashResult, true, head
                    + "✓ 内核已放行\n\n"
                    + "驱动已经在跑了。lsmod 里看不到它是正常的——这类驱动装完会自我隐身，"
                    + "不代表没装成功。");
        } else if ("0".equals(kh)) {
            setResult(flashResult, false, head
                    + "✗ 被内核拒绝\n\n"
                    + "白名单没放行。这不是权限问题，也不是 SELinux——是内核里那个哈希白名单没认这个驱动。");
        } else if ("1".equals(field(out, "RESULT_INIT"))) {
            setResult(flashResult, true, head
                    + "✓ 装载已执行\n\n"
                    + "内核没有给出放行标志，但 init_module 返回成功，展开日志可以确认。");
        } else {
            setResult(flashResult, false, head
                    + "没能装进去\n\n"
                    + "展开下面的运行日志看最后几行。常见原因：驱动是别的内核版本编的、符号对不上，"
                    + "或者这台机器有内核白名单防护但没放 ev（vivo 上必须自备 ev 到 /data/local/tmp/）。");
        }
    }

    // ────────────────────────────────────────────────────────── 提取 ──

    private void doCapOn() {
        if (!beginBusy()) {
            return;
        }
        log("— 开启捕获 —\n");
        setResult(capResult, false, "正在把捕获模块装进内核…");
        new Thread(() -> {
            try {
                String out = exec("sh /data/adb/madeon.sh cap on", 180000);
                log(out == null ? "[x] 没有响应\n" : out + "\n");
                if (out != null && (out.contains("捕获已就绪") || out.contains("已在运行"))) {
                    setResult(capResult, true,
                            "✓ 捕获已开启\n\n"
                                    + "现在切出去，用你平时的方式把那个加密的 .sh 跑起来。\n"
                                    + "它报加载失败也没关系，跑完切回来点「保存并导出」。");
                } else {
                    setResult(capResult, false,
                            "捕获模块没起来。\n展开运行日志看看——通常是 ev 找不到，或者 root 没授权。");
                }
            } finally {
                endBusy();
            }
        }).start();
    }

    private void doCapSave() {
        if (!beginBusy()) {
            return;
        }
        log("— 保存并导出 —\n");
        setResult(capResult, false, "等驱动到位，最多 30 秒…");
        new Thread(() -> {
            try {
                String out = exec("sh /data/adb/madeon.sh cap auto", 180000);
                log(out == null ? "[x] 没有响应\n" : out + "\n");
                if (out == null) {
                    setResult(capResult, false, "没有响应，root 可能没授权。");
                    return;
                }
                String size = field(out, "RESULT_SIZE");
                String file = field(out, "RESULT_FILE");
                String sha = field(out, "RESULT_SHA");
                String nm = field(out, "RESULT_NAME");
                if (size == null || size.isEmpty()) {
                    setResult(capResult, false,
                            "没等到东西。\n\n"
                                    + "可能是：① 那个 .sh 还没跑；② 它压根没把驱动交给内核；"
                                    + "③ 捕获是在它跑完之后才开的。\n"
                                    + "重来一遍：先开捕获，再跑 .sh，再回来保存。");
                    return;
                }
                setResult(capResult, true,
                        "✓ 已经拿到驱动\n\n"
                                + "大小：" + size + " 字节\n"
                                + (nm == null || nm.isEmpty() ? "" : "模块名：" + nm + "\n")
                                + "指纹：" + sha + "…\n\n"
                                + "存到了 Download 文件夹：" + file + "\n"
                                + "要装它，就去「刷入驱动」页签选这个文件。");
            } finally {
                endBusy();
            }
        }).start();
    }

    private void doCapOff() {
        if (!beginBusy()) {
            return;
        }
        log("— 重置捕获 —\n");
        new Thread(() -> {
            try {
                String out = exec("sh /data/adb/madeon.sh cap off", 60000);
                log(out == null ? "[x] 没有响应\n" : out + "\n");
                setResult(capResult, false, "已重置。要重新抓就再点一次「开启捕获」。");
            } finally {
                endBusy();
            }
        }).start();
    }

    // ────────────────────────────────────────────────────── 文件处理 ──

    private byte[] readAll(Uri uri) {
        try (InputStream in = getContentResolver().openInputStream(uri)) {
            if (in == null) {
                return null;
            }
            ByteArrayOutputStream bos = new ByteArrayOutputStream();
            byte[] buf = new byte[65536];
            int n;
            while ((n = in.read(buf)) > 0) {
                bos.write(buf, 0, n);
            }
            return bos.toByteArray();
        } catch (Exception e) {
            log("[x] 读取失败: " + e.getMessage() + "\n");
            return null;
        }
    }

    /** 找 ELF 魔数；没有返回 -1。 */
    private static int elfOffset(byte[] d) {
        for (int i = 0; i + 4 <= d.length; i++) {
            if (d[i] == 0x7f && d[i + 1] == 'E' && d[i + 2] == 'L' && d[i + 3] == 'F') {
                return i;
            }
        }
        return -1;
    }

    /**
     * 从 off 处的 ELF 头切出一个完整的 ko：
     * 末端取「节头表结束」的位置，避免把后面跟着的 shell 尾巴也带上。
     */
    private static byte[] sliceKo(byte[] d, int off) {
        int avail = d.length - off;
        if (avail < 64 || d[off + 4] != 2 || d[off + 5] != 1) {
            return null;   // 只认 64 位小端（aarch64）
        }
        long shoff = le64(d, off + 0x28);
        int esz = le16(d, off + 0x3A);
        int shnum = le16(d, off + 0x3C);
        if (shoff <= 0 || esz <= 0 || shnum <= 0 || shnum > 4096) {
            return null;
        }
        long end = shoff + (long) esz * shnum;
        int total = (end > 0 && end <= avail) ? (int) end : avail;
        if (total < 64) {
            return null;
        }
        byte[] ko = new byte[total];
        System.arraycopy(d, off, ko, 0, total);
        return ko;
    }

    private static int le16(byte[] b, int o) {
        return (b[o] & 0xff) | ((b[o + 1] & 0xff) << 8);
    }

    private static long le64(byte[] b, int o) {
        long v = 0;
        for (int i = 7; i >= 0; i--) {
            v = (v << 8) | (b[o + i] & 0xffL);
        }
        return v;
    }

    private boolean stage(String asset, File dest) {
        try (InputStream in = getAssets().open(asset);
             OutputStream out = new FileOutputStream(dest)) {
            byte[] buf = new byte[8192];
            int n;
            while ((n = in.read(buf)) > 0) {
                out.write(buf, 0, n);
            }
            return true;
        } catch (Exception e) {
            log("[x] 解压 " + asset + " 失败: " + e.getMessage() + "\n");
            return false;
        }
    }

    private String queryName(Uri uri) {
        String n = null;
        try (Cursor c = getContentResolver().query(uri, null, null, null, null)) {
            if (c != null && c.moveToFirst()) {
                int idx = c.getColumnIndex(OpenableColumns.DISPLAY_NAME);
                if (idx >= 0) {
                    n = c.getString(idx);
                }
            }
        } catch (Exception ignored) {
        }
        return n == null ? "文件" : n;
    }

    // ──────────────────────────────────────────────────────── 执行封装 ──

    /** 以 root 执行，返回合并后的输出；失败返回 null。 */
    private String exec(String cmd, int timeoutMs) {
        return execRaw("su -c " + shq(cmd), timeoutMs);
    }

    private String execRaw(String cmd, int timeoutMs) {
        Process p = null;
        try {
            p = Runtime.getRuntime().exec(new String[]{"/system/bin/sh", "-c", cmd});
            if (!p.waitFor(timeoutMs, TimeUnit.MILLISECONDS)) {
                p.destroy();
                return "[超时]";
            }
            StringBuilder sb = new StringBuilder();
            BufferedReader br = new BufferedReader(new InputStreamReader(p.getInputStream()));
            String line;
            while ((line = br.readLine()) != null) {
                sb.append(line).append('\n');
            }
            BufferedReader er = new BufferedReader(new InputStreamReader(p.getErrorStream()));
            while ((line = er.readLine()) != null) {
                sb.append(line).append('\n');
            }
            return sb.toString();
        } catch (Exception e) {
            return null;
        } finally {
            if (p != null) {
                try {
                    p.destroy();
                } catch (Exception ignored) {
                }
            }
        }
    }

    /** 单引号包裹，内部单引号转义。 */
    private static String shq(String s) {
        return "'" + s.replace("'", "'\\''") + "'";
    }

    private static String firstLine(String s) {
        int i = s.indexOf('\n');
        return (i < 0 ? s : s.substring(0, i)).trim();
    }

    private static String field(String out, String key) {
        if (out == null) {
            return "";
        }
        for (String line : out.split("\n")) {
            String t = line.trim();
            if (t.startsWith(key + "=")) {
                return t.substring(key.length() + 1).trim();
            }
        }
        return "";
    }

    // ────────────────────────────────────────────────────────── 界面 ──

    private void setChip(final int state, final String text) {
        runOnUiThread(() -> {
            chip.setText(text);
            if (state == 1) {
                chip.setBackgroundResource(R.drawable.bg_chip_ok);
                chip.setTextColor(0xFF7BE495);
            } else if (state == 2) {
                chip.setBackgroundResource(R.drawable.bg_chip_bad);
                chip.setTextColor(0xFFFF8A80);
            } else {
                chip.setBackgroundResource(R.drawable.bg_tab_off);
                chip.setTextColor(0xFF8FA3B3);
            }
        });
    }

    private void setResult(final TextView v, final boolean good, final String text) {
        runOnUiThread(() -> {
            v.setText(text);
            v.setTextColor(good ? 0xFF7BE495 : 0xFFB9CBD6);
        });
    }

    private void log(final String s) {
        runOnUiThread(() -> {
            logView.append(s);
            scrollLog.post(() -> scrollLog.fullScroll(View.FOCUS_DOWN));
        });
    }

    private boolean beginBusy() {
        synchronized (actionViews) {
            if (busy) {
                log("[!] 上一项还在跑，等它结束\n");
                return false;
            }
            busy = true;
        }
        runOnUiThread(() -> {
            for (View v : actionViews) {
                v.setEnabled(false);
                v.setAlpha(0.45f);
            }
        });
        return true;
    }

    private void endBusy() {
        synchronized (actionViews) {
            busy = false;
        }
        runOnUiThread(() -> {
            for (View v : actionViews) {
                v.setEnabled(true);
                v.setAlpha(1f);
            }
        });
    }
}

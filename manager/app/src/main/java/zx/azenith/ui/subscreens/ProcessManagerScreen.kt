/*
 * Process reading approach adapted from fOxygen (Youngupdatesource/fOxygen),
 * a fork of AxManager by fahrez182. Apache License 2.0. Modified for ArcZenith.
 */
@file:OptIn(ExperimentalMaterial3Api::class)

package zx.azenith.ui.subscreens

import android.system.Os
import android.system.OsConstants
import android.widget.Toast
import androidx.compose.foundation.clickable
import androidx.compose.foundation.Image
import androidx.compose.ui.graphics.asImageBitmap
import androidx.core.graphics.drawable.toBitmap
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.input.nestedscroll.nestedScroll
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalLifecycleOwner
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.repeatOnLifecycle
import androidx.navigation.NavController
import com.topjohnwu.superuser.Shell
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import zx.azenith.R
import zx.azenith.ui.component.*
import zx.azenith.ui.navigation.safePopBackStack
import zx.azenith.ui.theme.azShape

private data class Proc(
    val pid: Int, val ppid: Int, val uid: Int, val args: String,
    val ticks: Long, val start: Long, val rss: Long, val cpu: Float = 0f
) {
    val name get() = args.substringBefore(' ').let { if (it.startsWith("/")) it.substringAfterLast('/') else it }
    val isApp get() = uid % 100000 >= 10000
    val protectedProc: Boolean
        get() {
            val a0 = args.substringBefore(' ')
            val all = args.lowercase()
            return pid <= 2 || ppid == 2 ||
                a0 in setOf("init", "/system/bin/init", "zygote", "zygote64", "system_server", "com.android.systemui") ||
                "azenith" in all || "/vixun" in all || "/ramd/" in all
        }
}

private fun readProcs(): List<Proc> {
    val out = Shell.cmd(
        "cat /proc/[0-9]*/stat 2>/dev/null; echo '#PS'; ps -A -w -o PID,UID,ARGS 2>/dev/null"
    ).exec().out
    val split = out.indexOf("#PS")
    if (split < 0) return emptyList()
    val info = out.drop(split + 1).mapNotNull { line ->
        val f = line.trim().split(Regex("\\s+"), limit = 3)
        val pid = f.getOrNull(0)?.toIntOrNull() ?: return@mapNotNull null
        pid to ((f.getOrNull(1)?.toIntOrNull() ?: -1) to f.getOrElse(2) { "" })
    }.toMap()
    return out.take(split).mapNotNull { line ->
        val close = line.lastIndexOf(')')
        val pid = line.substringBefore(' ').toIntOrNull() ?: return@mapNotNull null
        if (close < 0) return@mapNotNull null
        val f = line.substring(close + 1).trim().split(' ')
        val (uid, args) = info[pid] ?: return@mapNotNull null
        if (f.size < 22) return@mapNotNull null
        Proc(
            pid, f[1].toIntOrNull() ?: 0, uid, args,
            (f[11].toLongOrNull() ?: 0) + (f[12].toLongOrNull() ?: 0),
            f[19].toLongOrNull() ?: 0, f[21].toLongOrNull() ?: 0
        )
    }
}

private fun readDetail(pid: Int): String = Shell.cmd(
    "grep -E '^(Pss|Rss|Swap):' /proc/$pid/smaps_rollup 2>/dev/null",
    "echo \"oom_score_adj: $(cat /proc/$pid/oom_score_adj 2>/dev/null)\"",
    "echo \"cpuset: $(cat /proc/$pid/cpuset 2>/dev/null)\""
).exec().out.joinToString("\n")

// Kill hanya bila start time masih sama (PID tidak dipakai ulang).
private fun killProc(p: Proc, signal: String): Boolean = !p.protectedProc && Shell.cmd(
    "( s=$(cat /proc/${p.pid}/stat) || exit 1; set -- \${s##*\\) }; " +
        "[ \"\${20}\" = ${p.start} ] && kill -s $signal ${p.pid} )"
).exec().isSuccess

@Composable
fun ProcessManagerScreen(navController: NavController) {
    val context = LocalContext.current
    val owner = LocalLifecycleOwner.current
    val scope = rememberCoroutineScope()
    val sFailed = stringResource(R.string.tool_failed)
    val sSignalSent = stringResource(R.string.tool_signal_sent)
    val scrollBehavior = TopAppBarDefaults.pinnedScrollBehavior(rememberTopAppBarState())
    var procs by remember { mutableStateOf(emptyList<Proc>()) }
    var query by remember { mutableStateOf("") }
    var filter by remember { mutableStateOf("App") }
    var byRam by remember { mutableStateOf(false) }
    var selected by remember { mutableStateOf<Proc?>(null) }
    var confirm by remember { mutableStateOf<String?>(null) }
    val pageKb = remember { Os.sysconf(OsConstants._SC_PAGESIZE) / 1024 }

    LaunchedEffect(owner) {
        val hz = Os.sysconf(OsConstants._SC_CLK_TCK).coerceAtLeast(1)
        owner.lifecycle.repeatOnLifecycle(Lifecycle.State.RESUMED) {
            var last = emptyMap<Int, Proc>()
            var lastAt = 0L
            while (true) {
                val now = System.nanoTime()
                val raw = withContext(Dispatchers.IO) { readProcs() }
                val sec = (now - lastAt) / 1e9
                procs = raw.map { p ->
                    val old = last[p.pid]
                    if (old == null || old.start != p.start) p
                    else p.copy(cpu = ((p.ticks - old.ticks) / (sec * hz) * 100).toFloat())
                }
                last = raw.associateBy { it.pid }
                lastAt = now
                delay(3000)
            }
        }
    }

    val shown = procs.filter {
        (query.isBlank() || it.args.contains(query, true) || it.pid.toString() == query) &&
            when (filter) {
                "App" -> it.isApp
                "System" -> !it.isApp && it.uid != 0
                "Root" -> it.uid == 0
                else -> true
            }
    }.sortedByDescending { if (byRam) it.rss.toFloat() else it.cpu }

    Scaffold(
        modifier = Modifier.nestedScroll(scrollBehavior.nestedScrollConnection),
        topBar = {
            AboutTopAppBar(
                title = stringResource(R.string.process_manager),
                onBack = { navController.safePopBackStack() },
                scrollBehavior = scrollBehavior
            )
        },
        contentColor = ScaffoldContentColor(),
        containerColor = ScaffoldContainerColor(MaterialTheme.colorScheme.surface)
    ) { padding ->
        Column(Modifier.fillMaxSize().padding(top = padding.calculateTopPadding()).padding(horizontal = 16.dp)) {
            ZxSearchField(query, { query = it }, stringResource(R.string.tool_search_pid))
            ZxChips(
                listOf("All", "App", "System", "Root"), filter,
                labels = listOf(
                    stringResource(R.string.tool_filter_all), stringResource(R.string.tool_filter_app),
                    stringResource(R.string.tool_filter_system), stringResource(R.string.tool_filter_root)
                )
            ) { filter = it }
            TextButton(onClick = { byRam = !byRam }) { Text(stringResource(if (byRam) R.string.tool_sort_ram else R.string.tool_sort_cpu)) }
            val mem = remember(procs) {
                android.app.ActivityManager.MemoryInfo().also {
                    context.getSystemService(android.app.ActivityManager::class.java).getMemoryInfo(it)
                }
            }
            Text(
                stringResource(R.string.tool_ram_used, (mem.totalMem - mem.availMem) / 1048576, mem.totalMem / 1048576, shown.size),
                style = MaterialTheme.typography.labelMedium,
                modifier = Modifier.padding(vertical = 6.dp)
            )
            val listPadding = PaddingValues(
                top = 8.dp,
                bottom = 16.dp + WindowInsets.navigationBars.asPaddingValues().calculateBottomPadding()
            )
            ExpressiveLazyList(
                modifier = Modifier.hazePageSource(),
                contentPadding = listPadding,
                key = { it.pid },
                items = shown,
                itemContent = { p ->
                    val app by produceState<Pair<String, androidx.compose.ui.graphics.ImageBitmap>?>(null, p.pid, p.args) {
                        value = if (!p.isApp) null else withContext(Dispatchers.IO) {
                            runCatching {
                                val pm = context.packageManager
                                val info = pm.getApplicationInfo(p.name.substringBefore(':'), 0)
                                info.loadLabel(pm).toString() to info.loadIcon(pm).toBitmap(96, 96).asImageBitmap()
                            }.getOrNull()
                        }
                    }
                    ExpressiveListItem(
                        onClick = { selected = p },
                        leadingContent = { Box(Modifier.size(40.dp)) { app?.let { Image(it.second, null) } } },
                        headlineContent = { Text(app?.first ?: p.name, maxLines = 1) },
                        supportingContent = { Text("${p.name}\nPID ${p.pid} · UID ${p.uid}") },
                        trailingContent = { Text("%.1f%%\n%d MB".format(p.cpu, p.rss * pageKb / 1024)) }
                    )
                }
            )
        }
    }

    selected?.let { p ->
        val detail by produceState("...", p.pid) { value = withContext(Dispatchers.IO) { readDetail(p.pid) } }
        val signal = confirm
        val close = { selected = null; confirm = null }
        CustomContentDialog(
            visible = true,
            title = if (signal == null) p.name else stringResource(R.string.tool_send_signal, signal, p.name),
            onDismiss = close,
            onConfirm = {
                if (signal != null) {
                    close()
                    scope.launch {
                        val ok = withContext(Dispatchers.IO) { killProc(p, signal) }
                        Toast.makeText(context, if (ok) sSignalSent else sFailed, Toast.LENGTH_SHORT).show()
                    }
                } else if (p.protectedProc) {
                    close()
                } else {
                    confirm = "TERM"
                }
            },
            confirmText = stringResource(if (signal != null) R.string.tool_yes else if (p.protectedProc) R.string.tool_ok else R.string.tool_stop),
            dismissText = stringResource(R.string.tool_close)
        ) {
            ZxDialogBody {
                Text(
                    (if (p.protectedProc) stringResource(R.string.tool_protected) + "\n\n" else "") + "${p.args}\n$detail",
                    color = MaterialTheme.colorScheme.onSurfaceVariant
                )
                if (signal == null && !p.protectedProc) {
                    TextButton(onClick = { confirm = "KILL" }) { Text(stringResource(R.string.tool_force_kill)) }
                }
            }
        }
    }
}

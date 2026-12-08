/*
 * Settings access approach adapted from fOxygen (Youngupdatesource/fOxygen),
 * a fork of AxManager by fahrez182. Apache License 2.0. Modified for ArcZenith.
 */
@file:OptIn(ExperimentalMaterial3Api::class)

package zx.azenith.ui.subscreens

import android.widget.Toast
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.input.nestedscroll.nestedScroll
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import androidx.navigation.NavController
import com.topjohnwu.superuser.Shell
import java.io.File
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import org.json.JSONArray
import org.json.JSONObject
import zx.azenith.R
import zx.azenith.ui.component.*
import zx.azenith.ui.navigation.safePopBackStack
import zx.azenith.ui.theme.azShape

private val SETTING_TABS = listOf("global", "secure", "system", "prop")

private fun quoteArg(s: String) = "'" + s.replace("'", "'\\''") + "'"

private fun listSettings(ns: String): Map<String, String> {
    val map = LinkedHashMap<String, String>()
    if (ns == "prop") {
        val re = Regex("^\\[(.+?)]: \\[(.*)]$")
        Shell.cmd("getprop").exec().out.forEach { line ->
            re.find(line)?.let { map[it.groupValues[1]] = it.groupValues[2] }
        }
    } else {
        // Baris baru hanya diawali "Row: N name="; sisanya lanjutan value multi-baris.
        val row = Regex("^Row: \\d+ name=(.*?), value=(.*)$")
        var last: String? = null
        Shell.cmd("content query --uri content://settings/$ns --projection name:value").exec().out.forEach { line ->
            val m = row.find(line)
            if (m != null) {
                last = m.groupValues[1]
                map[m.groupValues[1]] = m.groupValues[2]
            } else {
                last?.let { map[it] = map[it] + "\n" + line }
            }
        }
    }
    return map.toSortedMap()
}

private fun writeSetting(ns: String, key: String, value: String?): Boolean {
    if (ns == "prop") {
        // Tanpa hapus, tanpa -p. ctl.* dan sys.powerctl bisa mematikan service/HP.
        if (value == null || key.startsWith("ctl.") || key == "sys.powerctl") return false
        val tool = if (key.startsWith("ro.")) "resetprop -n" else "setprop"
        val set = Shell.cmd("$tool ${quoteArg(key)} ${quoteArg(value)}").exec().isSuccess
        return set && Shell.cmd("getprop ${quoteArg(key)}").exec().out.joinToString("\n") == value
    }
    val cmd = if (value == null) "settings delete $ns ${quoteArg(key)}"
    else "settings put $ns ${quoteArg(key)} ${quoteArg(value)}"
    return Shell.cmd(cmd).exec().isSuccess
}

private fun readHistory(file: File): JSONArray =
    if (file.exists()) JSONArray(file.readText()) else JSONArray()

// Nilai lama disimpan dulu; kalau gagal disimpan, tidak jadi menulis.
private fun changeSetting(file: File, ns: String, key: String, value: String?): Boolean = runCatching {
    val old = listSettings(ns)[key]
    val history = readHistory(file)
    history.put(JSONObject().put("ns", ns).put("key", key).put("old", old ?: JSONObject.NULL))
    file.writeText(history.toString())
    writeSetting(ns, key, value)
}.getOrDefault(false)

private fun undoLast(file: File): String = runCatching {
    val history = readHistory(file)
    if (history.length() == 0) return@runCatching "Nothing to undo"
    val item = history.getJSONObject(history.length() - 1)
    val key = item.getString("key")
    val old = if (item.isNull("old")) null else item.getString("old")
    val space = item.getString("ns")
    // Prop baru tidak dihapus: persist dikosongkan, sisanya hilang setelah reboot.
    val newProp = space == "prop" && old == null
    val restore = if (newProp && key.startsWith("persist.")) "" else old
    if (!(newProp && restore == null) && !writeSetting(space, key, restore)) {
        return@runCatching "Undo failed"
    }
    history.remove(history.length() - 1)
    file.writeText(history.toString())
    if (newProp) "New prop kept until reboot or emptied: $key" else "Restored $key"
}.getOrDefault("Undo failed")

@Composable
fun SettingsEditorScreen(navController: NavController) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val clipboard = androidx.compose.ui.platform.LocalClipboardManager.current
    val scrollBehavior = TopAppBarDefaults.pinnedScrollBehavior(rememberTopAppBarState())
    val historyFile = remember { File(context.filesDir, "settings_undo.json") }
    var ns by remember { mutableStateOf("global") }
    var query by remember { mutableStateOf("") }
    var version by remember { mutableStateOf(0) }
    var editing by remember { mutableStateOf(false) }
    var isNew by remember { mutableStateOf(false) }
    var key by remember { mutableStateOf("") }
    var value by remember { mutableStateOf("") }
    // null = belum konfirmasi, "save" atau "delete" = menunggu konfirmasi
    var pending by remember { mutableStateOf<String?>(null) }
    val readOnly = false

    val loaded by produceState("" to emptyMap<String, String>(), ns, version) {
        this.value = ns to withContext(Dispatchers.IO) { listSettings(ns) }
    }
    val entries = if (loaded.first == ns) loaded.second.entries.filter {
        it.key.contains(query, true) || it.value.contains(query, true)
    } else emptyList()

    fun toast(text: String) = Toast.makeText(context, text, Toast.LENGTH_SHORT).show()

    Scaffold(
        modifier = Modifier.nestedScroll(scrollBehavior.nestedScrollConnection),
        topBar = {
            AboutTopAppBar(
                title = stringResource(R.string.settings_editor),
                onBack = { navController.safePopBackStack() },
                scrollBehavior = scrollBehavior
            )
        },
        contentColor = ScaffoldContentColor(),
        containerColor = ScaffoldContainerColor(MaterialTheme.colorScheme.surface)
    ) { padding ->
        Column(Modifier.fillMaxSize().padding(top = padding.calculateTopPadding()).padding(horizontal = 16.dp)) {
            Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                SETTING_TABS.forEach {
                    FilterChip(selected = ns == it, onClick = { ns = it }, label = { Text(it) })
                }
            }
            OutlinedTextField(
                value = query, onValueChange = { query = it }, singleLine = true,
                placeholder = { Text("Search key or value") },
                shape = azShape(26.dp), modifier = Modifier.fillMaxWidth()
            )
            Row {
                TextButton(enabled = !readOnly, onClick = {
                    key = ""; value = ""; isNew = true; editing = true
                }) { Text("Add") }
                TextButton(onClick = {
                    scope.launch {
                        toast(withContext(Dispatchers.IO) { undoLast(historyFile) })
                        version++
                    }
                }) { Text("Undo last change") }
            }
            LazyColumn(
                verticalArrangement = Arrangement.spacedBy(4.dp),
                contentPadding = PaddingValues(
                    bottom = 16.dp + WindowInsets.navigationBars.asPaddingValues().calculateBottomPadding()
                )
            ) {
                items(entries, key = { it.key }) { entry ->
                    ListItem(
                        headlineContent = { Text(entry.key) },
                        supportingContent = { Text(entry.value, maxLines = 3) },
                        colors = ListItemDefaults.colors(containerColor = MaterialTheme.colorScheme.surfaceContainerLow),
                        modifier = Modifier.clip(azShape(18.dp)).clickable {
                            key = entry.key; value = entry.value; isNew = false; editing = true
                        }
                    )
                }
            }
        }
    }

    if (editing) {
        val close = { editing = false; pending = null }
        val validKey = key.isNotEmpty() && key.none { it.isWhitespace() || it == '=' }
        AlertDialog(
            onDismissRequest = close,
            title = {
                Text(
                    when (pending) {
                        "save" -> "Write $ns setting?"
                        "delete" -> "Delete $ns setting?"
                        else -> if (readOnly) "Property (read only)" else "$ns setting"
                    }
                )
            },
            text = {
                Column {
                    if (pending != null) {
                        Text("$key\n\nWrong values can break system features." +
                            if (ns == "prop") "\nro.* resets on reboot, persist.* stays." else "")
                    } else {
                        OutlinedTextField(key, { key = it }, readOnly = !isNew, label = { Text("Key") })
                        OutlinedTextField(value, { value = it }, readOnly = readOnly, label = { Text("Value") })
                    }
                }
            },
            confirmButton = {
                if (!readOnly) Row {
                    if (pending == null) {
                        if (!isNew && ns != "prop") TextButton(onClick = { pending = "delete" }) { Text("Delete") }
                        TextButton(enabled = validKey, onClick = { pending = "save" }) { Text("Save") }
                    } else {
                        TextButton(onClick = {
                            val space = ns
                            val name = key
                            val newValue = if (pending == "delete") null else value
                            close()
                            scope.launch {
                                val ok = withContext(Dispatchers.IO) {
                                    changeSetting(historyFile, space, name, newValue)
                                }
                                toast(if (ok) "Done" else "Failed")
                                version++
                            }
                        }) { Text("Yes") }
                    }
                }
            },
            dismissButton = {
                Row {
                    TextButton(onClick = {
                        clipboard.setText(androidx.compose.ui.text.AnnotatedString(value))
                        toast("Value copied")
                    }) { Text("Copy") }
                    TextButton(onClick = close) { Text("Close") }
                }
            }
        )
    }
}

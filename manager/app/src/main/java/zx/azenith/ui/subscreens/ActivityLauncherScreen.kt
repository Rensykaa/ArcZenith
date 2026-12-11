@file:OptIn(ExperimentalMaterial3Api::class)

package zx.azenith.ui.subscreens

import android.content.pm.PackageManager
import android.widget.Toast
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.Image
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.input.nestedscroll.nestedScroll
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import androidx.core.graphics.drawable.toBitmap
import androidx.navigation.NavController
import com.topjohnwu.superuser.Shell
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import zx.azenith.R
import zx.azenith.ui.component.*
import zx.azenith.ui.navigation.safePopBackStack
import zx.azenith.ui.theme.azShape

private data class LaunchApp(val pkg: String, val label: String, val system: Boolean)
private data class LaunchActivity(val name: String, val exported: Boolean)

private fun shq(s: String) = "'" + s.replace("'", "'\\''") + "'"

@Composable
fun ActivityLauncherScreen(navController: NavController) {
    val context = LocalContext.current
    val pm = context.packageManager
    val scope = rememberCoroutineScope()
    val sCopied = stringResource(R.string.tool_copied)
    val scrollBehavior = TopAppBarDefaults.pinnedScrollBehavior(rememberTopAppBarState())
    var selected by remember { mutableStateOf<LaunchApp?>(null) }
    var query by remember { mutableStateOf("") }
    var type by remember { mutableStateOf("User") }
    val prefs = remember { context.getSharedPreferences("activity_launcher", 0) }
    var favs by remember { mutableStateOf(prefs.getStringSet("fav", emptySet()).orEmpty().toSet()) }
    val clipboard = androidx.compose.ui.platform.LocalClipboardManager.current

    val apps by produceState(emptyList<LaunchApp>()) {
        value = withContext(Dispatchers.IO) {
            pm.getInstalledApplications(0)
                .map { LaunchApp(it.packageName, it.loadLabel(pm).toString(), it.flags and 1 != 0) }
                .sortedBy { it.label.lowercase() }
        }
    }
    val activities by produceState(emptyList<LaunchActivity>(), selected) {
        value = emptyList()
        val pkg = selected?.pkg ?: return@produceState
        value = withContext(Dispatchers.IO) {
            runCatching {
                pm.getPackageInfo(
                    pkg,
                    PackageManager.GET_ACTIVITIES or PackageManager.MATCH_DISABLED_COMPONENTS
                ).activities.orEmpty()
                    .map { LaunchActivity(it.name, it.exported) }
                    .sortedBy { it.name }
            }.getOrDefault(emptyList())
        }
    }

    val back: () -> Unit = {
        if (selected != null) {
            selected = null
            query = ""
        } else {
            navController.safePopBackStack()
        }
    }
    BackHandler(enabled = selected != null) { back() }

    fun start(pkg: String, cls: String) {
        scope.launch {
            val out = withContext(Dispatchers.IO) {
                Shell.cmd("am start -n " + shq("$pkg/$cls") + " 2>&1").exec()
            }
            val error = out.out.firstOrNull { it.startsWith("Error") || it.contains("Exception") }
            if (error != null || !out.isSuccess) {
                Toast.makeText(context, error ?: out.out.joinToString("\n"), Toast.LENGTH_LONG).show()
            }
        }
    }

    Scaffold(
        modifier = Modifier.nestedScroll(scrollBehavior.nestedScrollConnection),
        topBar = {
            AboutTopAppBar(
                title = selected?.label ?: stringResource(R.string.activity_launcher),
                onBack = back,
                scrollBehavior = scrollBehavior
            )
        },
        contentColor = ScaffoldContentColor(),
        containerColor = ScaffoldContainerColor(MaterialTheme.colorScheme.surface)
    ) { padding ->
        Column(
            Modifier
                .fillMaxSize()
                .padding(top = padding.calculateTopPadding())
                .padding(horizontal = 16.dp)
        ) {
            ZxSearchField(query, { query = it }, stringResource(R.string.activity_launcher_search))
            val app = selected
            if (app == null) {
                ZxChips(
                    listOf("User", "System", "All"), type,
                    labels = listOf(
                        stringResource(R.string.tool_filter_user), stringResource(R.string.tool_filter_system),
                        stringResource(R.string.tool_filter_all)
                    )
                ) { type = it }
            }
            val listPadding = PaddingValues(
                top = 8.dp,
                bottom = 16.dp + WindowInsets.navigationBars.asPaddingValues().calculateBottomPadding()
            )
            if (app == null) {
                ExpressiveLazyList(
                    contentPadding = listPadding,
                    key = { it.pkg },
                    items = apps.filter {
                        (type == "All" || it.system == (type == "System")) &&
                            (it.label.contains(query, true) || it.pkg.contains(query, true))
                    }.sortedByDescending { a -> favs.any { it.startsWith(a.pkg + "/") } },
                    itemContent = { item ->
                        val icon by produceState<androidx.compose.ui.graphics.ImageBitmap?>(null, item.pkg) {
                            value = withContext(Dispatchers.IO) {
                                runCatching {
                                    pm.getApplicationIcon(item.pkg).toBitmap(96, 96).asImageBitmap()
                                }.getOrNull()
                            }
                        }
                        LaunchRow(item.label, item.pkg, { selected = item; query = "" }, leading = {
                            Box(Modifier.size(40.dp)) { icon?.let { Image(it, null) } }
                        })
                    }
                )
            } else {
                ExpressiveLazyList(
                    contentPadding = listPadding,
                    key = { it.name },
                    items = activities.filter { it.name.contains(query, true) }
                        .sortedByDescending { "${app.pkg}/${it.name}" in favs },
                    itemContent = { act ->
                        val id = "${app.pkg}/${act.name}"
                        val state = stringResource(
                            if (act.exported) R.string.activity_launcher_exported
                            else R.string.activity_launcher_private
                        )
                        LaunchRow(
                            act.name.substringAfterLast('.'), "$state\n${act.name}", { start(app.pkg, act.name) },
                            trailing = {
                                Column {
                                    TextButton(onClick = {
                                        favs = if (id in favs) favs - id else favs + id
                                        prefs.edit().putStringSet("fav", favs).apply()
                                    }) { Text(if (id in favs) "★" else "☆") }
                                    TextButton(onClick = {
                                        clipboard.setText(androidx.compose.ui.text.AnnotatedString(id))
                                        Toast.makeText(context, sCopied, Toast.LENGTH_SHORT).show()
                                    }) { Text(stringResource(R.string.tool_copy)) }
                                }
                            }
                        )
                    }
                )
            }
        }
    }
}

@Composable
private fun LaunchRow(
    title: String,
    subtitle: String,
    onClick: () -> Unit,
    leading: (@Composable () -> Unit)? = null,
    trailing: (@Composable () -> Unit)? = null
) {
    ExpressiveListItem(
        onClick = onClick,
        headlineContent = { Text(title) },
        supportingContent = { Text(subtitle) },
        leadingContent = leading,
        trailingContent = trailing
    )
}

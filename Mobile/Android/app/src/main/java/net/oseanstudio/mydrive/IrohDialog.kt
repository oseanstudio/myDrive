package net.oseanstudio.mydrive

import android.content.Context
import android.content.Intent
import android.net.Uri
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import kotlinx.coroutines.*
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.net.URI
import java.util.UUID

internal object IrohNative {
    init { System.loadLibrary("mydrive_iroh") }
    external fun request(json: String): String
}

private fun JSONObject.rows(field: String): List<JSONObject> {
    val rows = optJSONArray(field) ?: return emptyList()
    return List(rows.length()) { rows.getJSONObject(it) }
}

private suspend fun Context.iroh(action: String, vararg fields: Pair<String, Any>): JSONObject =
    withContext(Dispatchers.IO) {
        val data = JSONObject().put("action", action)
        if (action == "poll") {
            data.put("profile", File(noBackupFilesDir, "Iroh").path)
            data.put("downloads", File(filesDir, "received/iroh").path)
        }
        fields.forEach { (key, value) -> data.put(key, value) }
        val result = JSONObject(IrohNative.request(data.toString()))
        check(result.getBoolean("ok")) { result.optString("error", "Iroh failed") }
        result
    }

private suspend fun Context.sendIroh(peer: String, files: List<Uri>, message: String) =
    withContext(Dispatchers.IO) {
        val temp = File(cacheDir, "iroh-" + UUID.randomUUID())
        check(temp.mkdir())
        try {
            val paths = JSONArray()
            files.forEach { uri ->
                require(uri.scheme == "content") { "Choose files using the document picker." }
                val name = displayName(this@sendIroh, uri)
                require(name.isNotBlank() && name !in listOf(".", "..") && '/' !in name && '\\' !in name)
                val file = File(temp, name)
                check(file.createNewFile()) { "Choose files with different names." }
                checkNotNull(contentResolver.openInputStream(uri)).use { source ->
                    file.outputStream().use { output -> source.copyTo(output) }
                }
                paths.put(file.path)
            }
            if (message.isNotEmpty()) {
                val uri = runCatching { URI(message) }.getOrNull()
                val web = uri?.scheme?.lowercase() in listOf("http","https") && uri?.host != null
                val file = File(temp, if (web) "Link.url" else "Text.txt")
                check(file.createNewFile()) { "Choose a different filename." }
                file.writeText(if (web) "[InternetShortcut]\r\nURL=$message\r\n" else message)
                paths.put(file.path)
            }
            iroh("send", "peer" to peer, "paths" to paths)
        } finally { temp.deleteRecursively() }
    }

@Composable
fun IrohDialog(model: DriveModel, dismiss: () -> Unit) {
    val context = LocalContext.current
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    val phase by lifecycle.currentStateFlow.collectAsState()
    val scope = rememberCoroutineScope()
    val prefs = remember { context.getSharedPreferences("iroh", Context.MODE_PRIVATE) }
    var snapshot by remember { mutableStateOf(JSONObject()) }
    var message by remember { mutableStateOf(model.sharedText.orEmpty()) }
    var name by remember { mutableStateOf("") }
    var code by remember { mutableStateOf("") }
    var problem by remember { mutableStateOf("") }
    var busy by remember { mutableStateOf(false) }
    var setup by remember { mutableStateOf(false) }
    var showUsernames by remember { mutableStateOf(false) }
    var manageUsername by remember { mutableStateOf(false) }
    var handle by remember { mutableStateOf("") }
    var publishLabel by remember { mutableStateOf(android.os.Build.MODEL) }
    var matches by remember { mutableStateOf(emptyList<JSONObject>()) }
    var usernameStatus by remember { mutableStateOf("") }
    var baseline by remember { mutableStateOf(false) }
    val picker = rememberLauncherForActivityResult(ActivityResultContracts.OpenMultipleDocuments()) {
        if (it.isNotEmpty()) model.selected = it
    }
    fun runAction(operation: suspend () -> Unit) {
        if (busy) return
        busy = true
        scope.launch {
            try { operation(); problem = "" }
            catch (e: Exception) { problem = e.message ?: "Iroh operation failed" }
            finally { busy = false }
        }
    }
    LaunchedEffect(phase) {
        if (phase != Lifecycle.State.RESUMED) return@LaunchedEffect
        while (isActive) {
            try {
                val polled = context.iroh("poll")
                if (snapshot.length() == 0 && !polled.isNull("username")) handle = "@" + polled.getString("username")
                snapshot = polled
                for (item in snapshot.rows("transfers")) {
                    if (item.optString("direction") != "Incoming") continue
                    val id = item.getString("transfer_id")
                    val trusted = prefs.getBoolean("links-" + item.getString("peer"), false) &&
                        model.store.autoOpenLinks && item.optBoolean("link_only")
                    if (trusted && item.optString("status") == "Invited") context.iroh("accept", "id" to id)
                    if (!item.optBoolean("completed") || item.optString("status") != "Completed" ||
                        item.optBoolean("has_error") || prefs.contains(id)) continue
                    prefs.edit().putBoolean(id, true).apply()
                    if (baseline && trusted) {
                        val links = item.getJSONArray("link_files")
                        for (index in 0 until links.length()) {
                            val url = withContext(Dispatchers.IO) { BlipSharing.webLink(File(links.getString(index))) }
                            if (url != null && lifecycle.currentState == Lifecycle.State.RESUMED)
                                context.startActivity(Intent(Intent.ACTION_VIEW, url))
                        }
                    }
                }
                baseline = true
            } catch (e: Exception) { problem = e.message ?: "Iroh could not connect" }
            delay(if (snapshot.rows("transfers").any { it.optString("status") == "Active" }) 400L else 1800L)
        }
    }
    val devices = snapshot.rows("devices")
    fun username(action: String, device: JSONObject? = null) {
        val query = handle
        runAction {
            if (action == "lookup") matches = emptyList()
            val verb = if (action == "pair") action else "username.$action"
            val reply = context.iroh(verb, "handle" to query,
                "name" to (device?.getString("name") ?: publishLabel),
                "id" to (device?.getString("iroh_id") ?: ""))
            usernameStatus = when (action) {
                "lookup" -> {
                    if (query != handle) return@runAction
                    matches = reply.rows("devices")
                    if (matches.isEmpty()) "No other devices listed under this username." else "Choose a device you recognize."
                }
                "pair" -> "Paired. Ask them to pair your device too."
                "publish" -> {
                    handle = "@" + reply.getString("handle")
                    "This device is visible under $handle."
                }
                "hide" -> "This device is hidden from username lookup."
                "allow" -> "Allowed. Publish from that device to make it visible."
                else -> "Removed from this username."
            }
        }
    }
    Dialog(onDismissRequest = dismiss, properties = DialogProperties(usePlatformDefaultWidth = false)) {
        Surface(Modifier.fillMaxSize()) {
            LazyColumn(Modifier.safeDrawingPadding().imePadding(), contentPadding = PaddingValues(18.dp),
                verticalArrangement = Arrangement.spacedBy(10.dp)) {
                item {
                    Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
                        Text("Iroh", style = MaterialTheme.typography.headlineMedium)
                        TextButton(onClick = dismiss) { Text("Done") }
                    }
                    Text("Keep myDrive active while transferring.", style = MaterialTheme.typography.bodySmall)
                    if (problem.isNotEmpty()) Text(problem, color = MaterialTheme.colorScheme.error)
                    if (snapshot.optInt("recovery_count") > 0) {
                        Text("Some Iroh records could not be read. Restore them from backup and restart myDrive.",
                            color = MaterialTheme.colorScheme.error)
                    }
                    TextButton(onClick = { showUsernames = !showUsernames }) { Text("Iroh usernames") }
                    TextButton(onClick = { setup = !setup }) { Text(if (setup) "Hide device IDs" else "Pair by device ID") }
                }
                if (showUsernames) item {
                    OutlinedTextField(handle, {
                        handle = it
                        matches = emptyList()
                        usernameStatus = ""
                    }, label = { Text("@username") }, singleLine = true)
                    Button(enabled = !busy && handle.isNotBlank(), onClick = { username("lookup") }) { Text("Find devices") }
                    if (usernameStatus.isNotEmpty()) Text(usernameStatus)
                    matches.forEach { device ->
                        TextButton(enabled = !busy, onClick = { username("pair", device) }) {
                            Text("Pair " + device.getString("name") + " ? " + device.getString("iroh_id").takeLast(6))
                        }
                    }
                    TextButton(onClick = { manageUsername = !manageUsername }) { Text("Publish or manage your username") }
                    if (manageUsername) {
                        Text("People who know your username can see published device names.")
                        OutlinedTextField(publishLabel, { publishLabel = it }, label = { Text("Device name") }, singleLine = true)
                        Row {
                            TextButton(enabled = !busy, onClick = { username("publish") }) { Text("Publish this device") }
                            TextButton(enabled = !busy, onClick = { username("hide") }) { Text("Hide") }
                        }
                        for (device in devices) {
                            Text(device.getString("name"))
                            Row {
                                TextButton(enabled = !busy, onClick = { username("allow", device) }) { Text("Allow") }
                                TextButton(enabled = !busy, onClick = { username("revoke", device) }) { Text("Remove") }
                            }
                        }
                    }
                }
                if (setup) item {
                    Text("Exchange and verify IDs on both devices.")
                    SelectionContainer { Text(snapshot.optJSONObject("status")?.optString("iroh_id").orEmpty()) }
                    OutlinedTextField(name, { name = it }, label = { Text("Device name") })
                    OutlinedTextField(code, { code = it }, label = { Text("Other device ID") })
                    Button(enabled = !busy && name.isNotBlank() && code.isNotBlank(), onClick = { runAction {
                        context.iroh("pair", "name" to name, "id" to code)
                        code = ""; name = ""; setup = false
                    } }) { Text("Pair") }
                    Row {
                        Checkbox(snapshot.optBoolean("host"), { on -> runAction { context.iroh("host", "enabled" to on) } })
                        Text("Store offline transfers for paired devices")
                    }
                    Text("Trusted relays can read stored files. Pair all three devices and trust the same relay at both ends.")
                }
                item {
                    OutlinedTextField(message, { message = it }, label = { Text("Paste a link or text") }, modifier = Modifier.fillMaxWidth())
                    Row {
                        TextButton(onClick = { picker.launch(arrayOf("*/*")) }) {
                            Text(if (model.selected.isEmpty()) "Choose files" else "Change ${model.selected.size} files")
                        }
                        if (model.selected.isNotEmpty()) TextButton(onClick = { model.selected = emptyList() }) { Text("Clear") }
                    }
                }
                items(devices, key = { it.getString("peer") }) { device ->
                    val id = device.getString("iroh_id")
                    val peer = device.getString("peer")
                    val relays = snapshot.optJSONArray("relays") ?: JSONArray()
                    val trusted = (0 until relays.length()).any { relays.getString(it) == peer }
                    var options by remember { mutableStateOf(false) }
                    var links by remember { mutableStateOf(prefs.getBoolean("links-$peer", false)) }
                    Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
                        TextButton(onClick = { options = !options }) { Text(device.getString("name") + "  ...") }
                        Button(enabled = !busy && (model.selected.isNotEmpty() || message.isNotBlank()), onClick = {
                            val files = model.selected
                            val text = message
                            runAction {
                                context.sendIroh(peer, files, text)
                                if (model.selected == files) model.selected = emptyList()
                                if (message == text) { message = ""; model.sharedText = null }
                            }
                        }) { Text("Send") }
                    }
                    if (options) {
                        Text(if (device.optBoolean("online")) "Online" else "Offline or connecting")
                        TextButton(onClick = { runAction { context.iroh("relay", "id" to id, "enabled" to !trusted) } }) {
                            Text(if (trusted) "Stop using as relay" else "Trust as relay")
                        }
                        Row {
                            Checkbox(links, { links = it; prefs.edit().putBoolean("links-$peer", it).apply() })
                            Text("Receive and open web links")
                        }
                        TextButton(onClick = { runAction {
                            context.iroh("forget", "id" to id)
                            prefs.edit().remove("links-$peer").apply()
                        } }) { Text("Forget") }
                    }
                }
                items(snapshot.rows("transfers"), key = { it.getString("transfer_id") }) { item ->
                    val id = item.getString("transfer_id")
                    val status = item.getString("status")
                    val peer = devices.firstOrNull { it.getString("peer") == item.getString("peer") }
                    HorizontalDivider()
                    Text(item.getJSONArray("item_names").optString(0))
                    Text(listOf(item.getString("direction"), peer?.getString("name").orEmpty(),
                        if (status == "Paused") "Stored on relay" else status).joinToString(" - "))
                    if (status == "Active" || status == "Pending") {
                        val total = item.optLong("total_bytes")
                        if (total > 0) {
                            val done = item.optLong("progress").coerceIn(0L, total).toDouble()
                            LinearProgressIndicator(progress = { (done / total).toFloat() }, modifier = Modifier.fillMaxWidth())
                            Text("${(done * 100 / total).toInt()}%", style = MaterialTheme.typography.bodySmall)
                        } else {
                            LinearProgressIndicator(modifier = Modifier.fillMaxWidth())
                        }
                    }
                    if (status == "Invited" && item.getString("direction") == "Incoming")
                        Button(onClick = { runAction { context.iroh("accept-manual", "id" to id) } }) { Text("Receive") }
                    if (status in listOf("Active", "Pending", "Invited"))
                        TextButton(onClick = { runAction { context.iroh("cancel", "id" to id) } }) { Text("Cancel") }
                    if (status == "Completed" && item.optBoolean("completed") && !item.optBoolean("has_error")) {
                        item.rows("received_items").forEach { file ->
                            val path = File(file.getString("path"))
                            if (path.isFile) TextButton(onClick = { runAction {
                                val uri = BlipSharing.fileUri(context, path)
                                context.startActivity(Intent.createChooser(Intent(Intent.ACTION_SEND).apply {
                                    type = "*/*"; putExtra(Intent.EXTRA_STREAM, uri); addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                                }, "Share file"))
                            } }) { Text("Share " + path.name) }
                        }
                    }
                }
            }
        }
    }
}

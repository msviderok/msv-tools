package dev.t3voice.app.ui

import android.Manifest
import android.app.NotificationManager
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import android.os.PowerManager
import android.provider.Settings
import android.view.accessibility.AccessibilityManager
import android.accessibilityservice.AccessibilityServiceInfo
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.GraphicEq
import androidx.compose.material.icons.outlined.Close
import androidx.compose.material.icons.outlined.ExpandLess
import androidx.compose.material.icons.outlined.ExpandMore
import androidx.compose.material.icons.outlined.Mic
import androidx.compose.material.icons.outlined.Settings as SettingsIcon
import androidx.compose.material.icons.outlined.StopCircle
import androidx.compose.material.icons.outlined.Visibility
import androidx.compose.material.icons.outlined.VisibilityOff
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.text.input.VisualTransformation
import androidx.compose.ui.unit.dp
import androidx.core.net.toUri
import androidx.navigation.NavGraph.Companion.findStartDestination
import androidx.navigation.compose.NavHost
import androidx.navigation.compose.composable
import androidx.navigation.compose.currentBackStackEntryAsState
import androidx.navigation.compose.rememberNavController
import dev.t3voice.app.BuildConfig
import dev.t3voice.app.audio.MediaNotificationListenerService
import dev.t3voice.app.network.MessageMode
import dev.t3voice.app.service.VoiceForegroundService
import dev.t3voice.app.state.ListeningState
import dev.t3voice.app.state.SpokenCommand
import dev.t3voice.app.state.VoiceCommands
import dev.t3voice.app.state.VoiceSettings
import dev.t3voice.app.state.VoiceState
import dev.t3voice.app.trigger.VolumeChordAccessibilityService
import kotlin.math.roundToInt

private val palette = darkColorScheme(
    primary = Color(0xFFA6DFCA), onPrimary = Color(0xFF10382D),
    primaryContainer = Color(0xFF244F42), onPrimaryContainer = Color(0xFFC2F4DF),
    secondary = Color(0xFFC0CCC5), tertiary = Color(0xFFF5CF8F),
    background = Color(0xFF101816), onBackground = Color(0xFFE1EBE6),
    surface = Color(0xFF141D1A), surfaceContainerLow = Color(0xFF1A2521),
    surfaceContainer = Color(0xFF202D27), surfaceContainerHigh = Color(0xFF293932),
    onSurface = Color(0xFFE1EBE6), onSurfaceVariant = Color(0xFFB7C9C0),
    outline = Color(0xFF859A91), outlineVariant = Color(0xFF3D5148),
)

@Composable
fun VoiceScreen(
    state: VoiceState,
    settings: VoiceSettings,
    service: VoiceForegroundService?,
    permissionRevision: Int,
    listen: () -> Unit,
    learnTrigger: (String) -> Unit,
    requestMicrophone: () -> Unit,
    requestNotifications: () -> Unit,
    requestBluetooth: ((Boolean) -> Unit) -> Unit,
) {
    MaterialTheme(colorScheme = palette) {
        val nav = rememberNavController()
        val backStack by nav.currentBackStackEntryAsState()
        val destination = backStack?.destination?.route ?: "dashboard"
        Scaffold(
            bottomBar = {
                NavigationBar {
                    listOf(
                        Triple("dashboard", "Dashboard", Icons.Outlined.GraphicEq),
                        Triple("settings", "Settings", Icons.Outlined.SettingsIcon),
                    ).forEach { (route, label, icon) ->
                        NavigationBarItem(
                            selected = destination == route,
                            onClick = {
                                nav.navigate(route) {
                                    popUpTo(nav.graph.findStartDestination().id) { saveState = true }
                                    launchSingleTop = true
                                    restoreState = true
                                }
                            },
                            icon = { Icon(icon, contentDescription = null) },
                            label = { Text(label) },
                        )
                    }
                }
            },
        ) { padding ->
            Column(Modifier.fillMaxSize().padding(padding)) {
                state.error?.let { error ->
                    Surface(color = MaterialTheme.colorScheme.errorContainer, modifier = Modifier.fillMaxWidth()) {
                        Row(
                            Modifier.padding(start = 18.dp, end = 6.dp, top = 4.dp, bottom = 4.dp),
                            verticalAlignment = Alignment.CenterVertically,
                        ) {
                            Text(error, Modifier.weight(1f), color = MaterialTheme.colorScheme.onErrorContainer)
                            TextButton(onClick = { service?.dismissError() }) { Text("Dismiss") }
                        }
                    }
                }
                NavHost(nav, startDestination = "dashboard", Modifier.weight(1f)) {
                    composable("dashboard") { Dashboard(state, settings, service, listen) }
                    composable("settings") {
                        SettingsScreen(
                            state, settings, service, permissionRevision,
                            learnTrigger, requestMicrophone, requestNotifications, requestBluetooth,
                        )
                    }
                }
            }
        }
    }
}

@Composable
private fun ScreenColumn(content: @Composable ColumnScope.() -> Unit) {
    Box(Modifier.fillMaxSize(), contentAlignment = Alignment.TopCenter) {
        Column(
            Modifier.widthIn(max = 680.dp).fillMaxWidth().verticalScroll(rememberScrollState())
                .padding(horizontal = 20.dp, vertical = 20.dp),
            verticalArrangement = Arrangement.spacedBy(16.dp),
            content = content,
        )
    }
}

@Composable
private fun Section(title: String, content: @Composable ColumnScope.() -> Unit) {
    Card(
        colors = CardDefaults.cardColors(containerColor = MaterialTheme.colorScheme.surfaceContainerLow),
        modifier = Modifier.fillMaxWidth(),
    ) {
        Column(
            Modifier.fillMaxWidth().padding(16.dp),
            verticalArrangement = Arrangement.spacedBy(10.dp),
        ) {
            Text(title, style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.SemiBold)
            content()
        }
    }
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun Dashboard(
    state: VoiceState, settings: VoiceSettings, service: VoiceForegroundService?, listen: () -> Unit,
) {
    val active = state.listening != ListeningState.STOPPED
    val muted = state.listening == ListeningState.MUTED
    ScreenColumn {
        Text("T3 Voice", style = MaterialTheme.typography.displaySmall, fontWeight = FontWeight.SemiBold)
        Card(
            colors = CardDefaults.cardColors(containerColor = MaterialTheme.colorScheme.surfaceContainer),
            modifier = Modifier.fillMaxWidth(),
        ) {
            Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                    Text("Microphone", Modifier.weight(1f), style = MaterialTheme.typography.titleMedium)
                    StatusBadge(
                        state.listening.label,
                        when (state.listening) {
                            ListeningState.LISTENING -> MaterialTheme.colorScheme.primary
                            ListeningState.MUTED -> MaterialTheme.colorScheme.tertiary
                            ListeningState.STOPPED -> MaterialTheme.colorScheme.onSurfaceVariant
                        },
                    )
                }
                val level = state.inputLevel.coerceIn(0f, 1f)
                LinearProgressIndicator(progress = { level }, modifier = Modifier.fillMaxWidth().height(6.dp))
                Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
                    Text("Input level", style = MaterialTheme.typography.labelMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
                    Text("${(level * 100).roundToInt()}%", style = MaterialTheme.typography.labelMedium, fontFamily = FontFamily.Monospace)
                }
                Text(state.statusMessage, style = MaterialTheme.typography.bodyMedium)
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    Button(
                        onClick = { if (active) service?.stopListening() else listen() },
                        enabled = service != null && (active || !state.recordingLearning),
                    ) {
                        Icon(if (active) Icons.Outlined.StopCircle else Icons.Outlined.Mic, null, Modifier.size(18.dp))
                        Spacer(Modifier.width(7.dp))
                        Text(if (active) "Stop" else "Listen")
                    }
                    FilledTonalButton(
                        onClick = { service?.toggleMute() },
                        enabled = active && service != null && !state.recordingLearning,
                    ) {
                        Text(if (muted) "Unmute" else "Mute")
                    }
                }
                TextButton(onClick = { service?.stopSpeaking() }, enabled = state.speechPending || state.isSpeaking) {
                    Text("Stop speaking")
                }
            }
        }
        val canSend = service != null && !state.sending && state.transcriptBuffer.isNotBlank() && state.t3Available
        Section("Quick commands") {
            FlowRow(
                horizontalArrangement = Arrangement.spacedBy(8.dp),
                verticalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                FilledTonalButton(
                    onClick = { service?.sendBuffer(MessageMode.AUTO) },
                    enabled = canSend,
                ) { Text("Send") }
                FilledTonalButton(
                    onClick = { service?.sendBuffer(MessageMode.STEER) },
                    enabled = canSend,
                ) { Text("Steer") }
                FilledTonalButton(
                    onClick = { service?.clear() },
                    enabled = service != null && state.transcriptBuffer.isNotEmpty(),
                ) { Text("Clear") }
                FilledTonalButton(
                    onClick = { service?.readLatestSummary() },
                    enabled = service != null && (state.lastSpokenSummary != null || state.t3Available),
                ) { Text("Read aloud") }
                FilledTonalButton(
                    onClick = { service?.stopSpeaking() },
                    enabled = service != null && (state.speechPending || state.isSpeaking),
                ) { Text("Stop speaking") }
                FilledTonalButton(
                    onClick = { service?.toggleMute() },
                    enabled = active && service != null && !state.recordingLearning,
                ) { Text(if (muted) "Unmute" else "Mute") }
                FilledTonalButton(
                    onClick = { service?.stopListening() },
                    enabled = active && service != null,
                ) { Text("Stop listening") }
            }
        }
        Section("Transcript") {
            OutlinedTextField(
                value = state.transcriptBuffer,
                onValueChange = { service?.editTranscript(it) },
                enabled = service != null,
                modifier = Modifier.fillMaxWidth(),
                placeholder = { Text("Dictate or type a message") },
                minLines = 4,
                maxLines = 8,
            )
            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                Button(onClick = { service?.sendBuffer(MessageMode.AUTO) }, enabled = canSend) {
                    Text(if (state.sending) "Sending…" else "Send")
                }
                OutlinedButton(onClick = { service?.sendBuffer(MessageMode.STEER) }, enabled = canSend) {
                    Text("Steer")
                }
                TextButton(onClick = { service?.clear() }, enabled = service != null && state.transcriptBuffer.isNotEmpty()) {
                    Text("Clear")
                }
            }
        }
        TargetThread(state, settings.lockedThreadId) { id ->
            service?.saveSettings { saved -> saved.copy(lockedThreadId = id) }
        }
        Section("Service health") {
            HealthRow("Mac Gateway", state.gatewayReachable)
            HealthRow("Whisper", state.whisperReachable)
            HealthRow("Qwen3-TTS", state.neuralTtsReachable)
            TextButton(
                onClick = { service?.refresh(userInitiated = true) }, enabled = settings.hasGateway && service != null,
            ) { Text("Refresh") }
        }
        state.lastSpokenSummary?.let { summary ->
            Section("Latest T3 reply") {
                Text(summary, style = MaterialTheme.typography.bodyMedium)
                TextButton(onClick = { service?.readLatestSummary() }, enabled = service != null) { Text("Read summary") }
            }
        }
        Section("Recent activity") {
            if (state.eventLog.isEmpty()) Text("No activity yet", style = MaterialTheme.typography.bodyMedium)
            state.eventLog.take(8).forEachIndexed { index, entry ->
                if (index > 0) HorizontalDivider(color = MaterialTheme.colorScheme.outlineVariant)
                Text(entry, style = MaterialTheme.typography.bodyMedium)
            }
        }
    }
}

@Composable
private fun TargetThread(state: VoiceState, threadId: String?, select: (String?) -> Unit) {
    var expanded by rememberSaveable { mutableStateOf(false) }
    val selection = state.threads.find { it.id == threadId }?.title
        ?: if (threadId == null) "Auto" else "Locked"
    Card(
        colors = CardDefaults.cardColors(containerColor = MaterialTheme.colorScheme.surfaceContainerLow),
        modifier = Modifier.fillMaxWidth(),
    ) {
        Row(
            Modifier.fillMaxWidth().clickable(
                role = Role.Button,
                onClickLabel = if (expanded) "Collapse thread picker" else "Expand thread picker",
            ) { expanded = !expanded }.padding(16.dp),
            horizontalArrangement = Arrangement.spacedBy(12.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Column(Modifier.weight(1f)) {
                Text("Target Thread", style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.SemiBold)
                if (!state.t3Available) {
                    Text("T3 Code offline", style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                }
            }
            Text(selection, Modifier.weight(1f, fill = false), maxLines = 1, overflow = TextOverflow.Ellipsis)
            Icon(if (expanded) Icons.Outlined.ExpandLess else Icons.Outlined.ExpandMore, contentDescription = null)
        }
        if (expanded) {
            val options = listOf(null to "Auto") + state.threads.map { it.id to it.title }
            Column(Modifier.selectableGroup()) {
                for ((id, title) in options) {
                    Row(
                        Modifier.fillMaxWidth().selectable(
                            selected = id == threadId,
                            role = Role.RadioButton,
                            onClick = {
                                select(id)
                                expanded = false
                            },
                        ).padding(horizontal = 16.dp),
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        RadioButton(selected = id == threadId, onClick = null, modifier = Modifier.size(48.dp))
                        Text(title, Modifier.weight(1f), style = MaterialTheme.typography.bodyMedium)
                    }
                }
            }
        }
    }
}

@Composable
private fun StatusBadge(label: String, color: Color) {
    Surface(color = color.copy(alpha = .13f), shape = MaterialTheme.shapes.large) {
        Text("●  $label", Modifier.padding(horizontal = 10.dp, vertical = 5.dp),
            color = color, style = MaterialTheme.typography.labelMedium)
    }
}

@Composable
private fun HealthRow(label: String, reachable: Boolean) {
    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
        Text(label, Modifier.weight(1f), style = MaterialTheme.typography.bodyMedium)
        StatusBadge(
            if (reachable) "Online" else "Unavailable",
            if (reachable) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.onSurfaceVariant,
        )
    }
}

@Composable
private fun SettingsScreen(
    state: VoiceState,
    settings: VoiceSettings,
    service: VoiceForegroundService?,
    permissionRevision: Int,
    learnTrigger: (String) -> Unit,
    requestMicrophone: () -> Unit,
    requestNotifications: () -> Unit,
    requestBluetooth: ((Boolean) -> Unit) -> Unit,
) {
    val context = LocalContext.current
    var url by rememberSaveable(settings.gatewayUrl) { mutableStateOf(settings.gatewayUrl) }
    var token by remember(settings.bearerToken) { mutableStateOf(settings.bearerToken) }
    var showToken by rememberSaveable { mutableStateOf(false) }
    val snapshot = settings.copy(gatewayUrl = url.trim(), bearerToken = token.trim())
    fun save(change: (VoiceSettings) -> VoiceSettings) { service?.saveSettings(change) }

    ScreenColumn {
        Text("Settings", style = MaterialTheme.typography.displaySmall, fontWeight = FontWeight.SemiBold)
        Text("v${BuildConfig.VERSION_NAME}", style = MaterialTheme.typography.bodySmall)
        Section("Mac connection") {
            OutlinedTextField(
                url, { url = it }, Modifier.fillMaxWidth(),
                label = { Text("Tailscale Serve URL") }, placeholder = { Text("https://mac.example.ts.net") },
                singleLine = true, keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Uri),
            )
            OutlinedTextField(
                token, { token = it }, Modifier.fillMaxWidth(), label = { Text("Bearer token") },
                singleLine = true, keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Password),
                visualTransformation = if (showToken) VisualTransformation.None else PasswordVisualTransformation(),
                trailingIcon = {
                    IconButton(onClick = { showToken = !showToken }) {
                        Icon(
                            if (showToken) Icons.Outlined.VisibilityOff else Icons.Outlined.Visibility,
                            if (showToken) "Hide token" else "Show token",
                        )
                    }
                },
            )
            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                Button(
                    onClick = { service?.testConnection(snapshot) },
                    enabled = snapshot.hasGateway && service != null,
                ) { Text("Test connection") }
                TextButton(
                    onClick = { save { it.copy(gatewayUrl = snapshot.gatewayUrl, bearerToken = snapshot.bearerToken) } },
                    enabled = service != null &&
                        (snapshot.gatewayUrl != settings.gatewayUrl || snapshot.bearerToken != settings.bearerToken),
                ) { Text("Save") }
            }
            TextButton(onClick = { service?.syncCommands(snapshot) }, enabled = snapshot.hasGateway && service != null) {
                Text("Sync commands from Mac")
            }
        }
        Section("General & audio") {
            ToggleSetting(
                "Bluetooth microphone", settings.useBluetoothMic,
                "Use the headset mic while listening. Standby releases the headset route.",
            ) { enabled ->
                if (!enabled || context.granted(Manifest.permission.BLUETOOTH_CONNECT)) {
                    save { it.copy(useBluetoothMic = enabled) }
                } else {
                    requestBluetooth { granted ->
                        if (granted) save { it.copy(useBluetoothMic = true) }
                    }
                }
            }
            ToggleSetting("Sound chimes", settings.soundCuesEnabled) { on -> save { it.copy(soundCuesEnabled = on) } }
            ToggleSetting("Floating teleprompter", settings.showTeleprompterHud) { on ->
                save { it.copy(showTeleprompterHud = on) }
                if (on && !Settings.canDrawOverlays(context)) context.openOverlaySettings()
            }
            TextButton(onClick = {
                save { it.copy(hudOffsetX = VoiceSettings().hudOffsetX, hudOffsetY = VoiceSettings().hudOffsetY) }
            }) { Text("Reset HUD position") }
            ToggleSetting("Auto-mute after send", settings.autoMuteAfterSend) { on -> save { it.copy(autoMuteAfterSend = on) } }
        }
        Section("Read aloud") {
            ToggleSetting("Read aloud on completion", settings.readAloudOnComplete) { on -> save { it.copy(readAloudOnComplete = on) } }
            ToggleSetting("Pause media during read-aloud", settings.pauseMediaDuringReadAloud) { on -> save { it.copy(pauseMediaDuringReadAloud = on) } }
            ToggleSetting("Pause media during dictation", settings.pauseMediaDuringDictation) { on -> save { it.copy(pauseMediaDuringDictation = on) } }

            val accents = listOf("en-us" to "American", "en-gb" to "British", "en-au" to "Australian")
            ChoiceSetting("Accent", settings.speechAccent, accents) { choice -> save { it.copy(speechAccent = choice) } }
            val voices = listOf("aiden" to "Aiden", "ryan" to "Ryan", "serena" to "Serena", "vivian" to "Vivian")
            ChoiceSetting("Voice", settings.speechVoice, voices) { choice -> save { it.copy(speechVoice = choice) } }
            val engines = listOf("qwen3" to "Qwen3-TTS", "csm" to "Sesame CSM-1B")
            ChoiceSetting("Engine", settings.speechEngine, engines) { choice -> save { it.copy(speechEngine = choice) } }
            val styles = listOf("conversational", "calm", "crisp", "warm").map { it to it.replaceFirstChar(Char::uppercase) }
            ChoiceSetting("Style", settings.speechStyle, styles) { choice -> save { it.copy(speechStyle = choice) } }

            var speed by remember(settings.speechSpeed) { mutableFloatStateOf(settings.speechSpeed) }
            Text("Speed · ${(speed * 100).roundToInt()}%", style = MaterialTheme.typography.bodyMedium)
            Slider(
                value = speed, onValueChange = { speed = it }, valueRange = .75f..1.5f,
                onValueChangeFinished = { save { it.copy(speechSpeed = speed) } },
            )
            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                OutlinedButton(
                    onClick = { service?.testVoice() },
                    enabled = service != null && !state.recordingLearning,
                ) { Text("Test voice") }
                TextButton(onClick = { service?.stopSpeaking() }, enabled = service != null) {
                    Text(if (state.isSpeaking) "Stop speaking" else "Stop")
                }
            }
        }
        SpokenCommands(settings.commands, settings.hasGateway, state, service, learnTrigger)
        PermissionSection(permissionRevision, requestMicrophone, requestNotifications)
    }
}

@Composable
private fun ToggleSetting(label: String, checked: Boolean, hint: String? = null, toggle: (Boolean) -> Unit) {
    Row(
        Modifier.fillMaxWidth().heightIn(min = 48.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        Column(Modifier.weight(1f)) {
            Text(label, style = MaterialTheme.typography.bodyLarge)
            hint?.let { Text(it, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant) }
        }
        Switch(checked = checked, onCheckedChange = toggle, modifier = Modifier.widthIn(min = 52.dp))
    }
}

@Composable
private fun ChoiceSetting(label: String, selection: String, items: List<Pair<String, String>>, onSelect: (String) -> Unit) {
    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
        Text(label, Modifier.weight(1f), style = MaterialTheme.typography.bodyLarge)
        OptionPicker(items.firstOrNull { it.first == selection }?.second ?: selection, items, onSelect)
    }
}

@Composable
private fun OptionPicker(label: String, items: List<Pair<String, String>>, onSelect: (String) -> Unit) {
    var expanded by remember { mutableStateOf(false) }
    Box {
        OutlinedButton(onClick = { expanded = true }) { Text("$label  ▾", maxLines = 1) }
        DropdownMenu(expanded = expanded, onDismissRequest = { expanded = false }) {
            items.forEach { (id, title) ->
                DropdownMenuItem(text = { Text(title) }, onClick = { expanded = false; onSelect(id) })
            }
        }
    }
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun SpokenCommands(
    commands: VoiceCommands,
    connected: Boolean,
    state: VoiceState,
    service: VoiceForegroundService?,
    learnTrigger: (String) -> Unit,
) {
    val savedPhrases = VoiceCommands().withPhrasesFrom(commands)
    var draft by remember(savedPhrases) { mutableStateOf(savedPhrases) }
    val canEditAliases = service != null && state.learningCommand == null
    Section("Spoken commands") {
        for (command in SpokenCommand.entries) {
            val id = command.name.lowercase()
            val aliases = commands.aliases(command)
            Column {
                CommandField(
                    command.label,
                    draft.phrase(command),
                    hint = if (command == SpokenCommand.READ_ALOUD) "Read the latest reply on demand." else null,
                ) { draft = draft.withPhrase(command, it) }
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    TextButton(onClick = { learnTrigger(id) }, enabled = connected && canEditAliases) {
                        Text(if (state.learningCommand == id && state.recordingLearning) "Listening…" else "Learn")
                    }
                    if (aliases.isNotEmpty()) {
                        TextButton(onClick = { service?.clearAliases(id) }, enabled = canEditAliases) { Text("Clear") }
                    }
                }
                val feedback = when {
                    state.learningCommand == id && state.recordingLearning -> null
                    state.lastLearnedCommand == id && state.lastLearnedFeedback != null -> state.lastLearnedFeedback
                    state.learningCommand == id -> "Transcribing…"
                    else -> null
                }
                if (feedback != null) Text(feedback, style = MaterialTheme.typography.bodySmall)
                if (aliases.isNotEmpty()) {
                    FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        for (alias in aliases) {
                            InputChip(
                                selected = false,
                                onClick = { service?.removeAlias(id, alias) },
                                label = { Text(alias) },
                                trailingIcon = { Icon(Icons.Outlined.Close, contentDescription = "Remove $alias") },
                                enabled = canEditAliases,
                            )
                        }
                    }
                }
            }
        }
        Text("Trailing silence · ${draft.silenceMs} ms", style = MaterialTheme.typography.bodyMedium)
        Slider(
            value = draft.silenceMs.toFloat(),
            onValueChange = { draft = draft.copy(silenceMs = (it / 50).roundToInt() * 50) },
            valueRange = 300f..2500f, steps = 43,
        )
        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            Button(
                onClick = { service?.saveCommands(draft, updateMac = false) },
                enabled = draft != savedPhrases && service != null,
            ) { Text("Save") }
            TextButton(
                onClick = {
                    draft = VoiceCommands()
                    service?.saveCommands(draft, updateMac = false)
                },
                enabled = service != null && (draft != VoiceCommands() || savedPhrases != VoiceCommands()),
            ) { Text("Reset defaults") }
        }
        if (connected) {
            TextButton(onClick = { service?.saveCommands(draft, updateMac = true) }, enabled = service != null) {
                Text("Save on Pixel and Mac")
            }
        }
    }
}

@Composable
private fun CommandField(label: String, value: String, hint: String?, onChange: (String) -> Unit) {
    OutlinedTextField(
        value, onChange, Modifier.fillMaxWidth(), label = { Text(label) }, singleLine = true,
        supportingText = if (hint != null) { { Text(hint) } } else null,
    )
}

private data class Permissions(
    val mic: Boolean, val notifications: Boolean, val overlay: Boolean,
    val battery: Boolean, val media: Boolean, val accessibility: Boolean,
)

@Composable
private fun PermissionSection(revision: Int, micRequest: () -> Unit, notificationRequest: () -> Unit) {
    val context = LocalContext.current
    var requestedMic by rememberSaveable { mutableStateOf(false) }
    var requestedNotifications by rememberSaveable { mutableStateOf(false) }
    val permissions = remember(revision, context) {
        val notificationManager = context.getSystemService(NotificationManager::class.java)
        val enabledAccessibility = context.getSystemService(AccessibilityManager::class.java)
            .getEnabledAccessibilityServiceList(AccessibilityServiceInfo.FEEDBACK_ALL_MASK)
        Permissions(
            mic = context.granted(Manifest.permission.RECORD_AUDIO),
            notifications = notificationManager.areNotificationsEnabled(),
            overlay = Settings.canDrawOverlays(context),
            battery = context.getSystemService(PowerManager::class.java).isIgnoringBatteryOptimizations(context.packageName),
            media = notificationManager.isNotificationListenerAccessGranted(
                ComponentName(context, MediaNotificationListenerService::class.java),
            ),
            accessibility = enabledAccessibility.any {
                val info = it.resolveInfo.serviceInfo
                info.packageName == context.packageName && info.name == VolumeChordAccessibilityService::class.java.name
            },
        )
    }
    Section("Permissions") {
        PermissionRow("Microphone", permissions.mic) {
            if (permissions.mic || requestedMic) context.openAppSettings()
            else { requestedMic = true; micRequest() }
        }
        PermissionRow("Notifications", permissions.notifications) {
            if (!permissions.notifications && !requestedNotifications && Build.VERSION.SDK_INT >= 33) {
                requestedNotifications = true
                notificationRequest()
            } else context.openSettings(Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS)
                .putExtra(Settings.EXTRA_APP_PACKAGE, context.packageName))
        }
        PermissionRow("Draw over other apps", permissions.overlay, context::openOverlaySettings)
        PermissionRow("Battery optimization exemption", permissions.battery) {
            context.openSettings(Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS))
        }
        PermissionRow("Notification / media access", permissions.media) {
            context.openSettings(Intent(Settings.ACTION_NOTIFICATION_LISTENER_SETTINGS))
        }
        PermissionRow("Accessibility volume shortcut", permissions.accessibility) {
            context.openSettings(Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS))
        }
    }
}

@Composable
private fun PermissionRow(label: String, granted: Boolean, action: () -> Unit) {
    Row(
        Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        Column(Modifier.weight(1f)) {
            Text(label, style = MaterialTheme.typography.bodyMedium)
            Text(
                if (granted) "Granted" else "Not granted",
                style = MaterialTheme.typography.labelMedium,
                color = if (granted) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.onSurfaceVariant,
            )
        }
        TextButton(onClick = action) { Text("Manage") }
    }
}

private fun Context.granted(permission: String) = checkSelfPermission(permission) == PackageManager.PERMISSION_GRANTED

private fun Context.openSettings(intent: Intent) {
    runCatching { startActivity(intent) }
}

private fun Context.openOverlaySettings() = openSettings(
    Intent(Settings.ACTION_MANAGE_OVERLAY_PERMISSION, "package:$packageName".toUri()),
)

private fun Context.openAppSettings() = openSettings(
    Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, "package:$packageName".toUri()),
)

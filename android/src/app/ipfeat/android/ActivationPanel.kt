package app.ipfeat.android

import android.content.ClipData
import android.content.ClipboardManager
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material3.Button
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

@Composable
internal fun ActivationPanel(copy: Copy, activation: AndroidActivation, settings: Settings, onClose: () -> Unit) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    var challenge by remember { mutableStateOf<AndroidActivation.Challenge?>(null) }
    var answer by remember { mutableStateOf("") }
    var error by remember { mutableStateOf<String?>(null) }
    var busy by remember { mutableStateOf(false) }

    LaunchedEffect(activation) {
        val result = withContext(Dispatchers.IO) { runCatching { activation.challenge() } }
        challenge = result.getOrNull()
        if (result.isFailure) error = copy("Could not create a device ID", "Не удалось создать ID устройства")
    }

    PanelHeader(copy("Activation", "Активация"), copy, back = if (busy) null else onClose)
    LazyColumn(verticalArrangement = Arrangement.spacedBy(8.dp)) {
        val issued = challenge
        if (issued != null) {
            item {
                Text(copy("Device ID", "ID устройства"), style = MaterialTheme.typography.titleSmall)
                SelectionContainer { Text(issued.id) }
                TextButton(onClick = {
                    context.getSystemService(ClipboardManager::class.java)
                        .setPrimaryClip(ClipData.newPlainText("ipFeat activation request", issued.request))
                }) { Text(copy("Copy activation request", "Скопировать запрос активации")) }
            }
            item {
                OutlinedTextField(answer, { answer = it.take(2049) }, Modifier.fillMaxWidth(),
                    enabled = !busy, label = { Text(copy("Signed response code", "Подписанный ответный код")) })
            }
            item {
                Button(onClick = {
                    busy = true
                    error = null
                    val token = answer
                    scope.launch {
                        val failure = submitConfiguration { apply ->
                            check(activation.accept(token)) {
                                copy("Invalid, expired or mismatched response", "Код недействителен, просрочен или выдан для другого запроса")
                            }
                            apply(settings.configuration())
                        }
                        busy = false
                        if (failure == null) onClose() else error = failure.message
                    }
                }, enabled = !busy && answer.isNotBlank()) {
                    Text(copy("Activate", "Активировать"))
                }
            }
        }
        error?.let { detail -> item { Text(detail, color = MaterialTheme.colorScheme.error) } }
    }
}

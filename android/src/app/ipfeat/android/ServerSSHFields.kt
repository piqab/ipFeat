package app.ipfeat.android

import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

@Composable
internal fun ServerSSHFields(
    copy: Copy, settings: Settings, activation: AndroidActivation, host: String, port: Int?,
    fingerprint: String?, password: String, busy: Boolean, onTrust: (String) -> Unit,
    onPassword: (String) -> Unit,
) {
    if (fingerprint != null) {
        OutlinedTextField(password, onPassword, Modifier.fillMaxWidth(), enabled = !busy, singleLine = true,
            label = { Text(copy("Root password", "Пароль root")) }, visualTransformation = PasswordVisualTransformation(),
            keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Password))
    } else if (host.isNotBlank() && port != null && port in 1..65535) {
        key(host, port) { ConfirmSSHHost(copy, settings, activation, host, port, busy, onTrust) }
    }
}

@Composable
private fun ConfirmSSHHost(
    copy: Copy, settings: Settings, activation: AndroidActivation, host: String, port: Int,
    busy: Boolean, onTrust: (String) -> Unit,
) {
    val scope = rememberCoroutineScope()
    var pending by remember { mutableStateOf(false) }
    var candidate by remember { mutableStateOf<String?>(null) }
    var error by remember { mutableStateOf<String?>(null) }
    OutlinedButton(enabled = !pending && !busy, onClick = {
        pending = true
        error = null
        scope.launch {
            val result = withContext(Dispatchers.IO) {
                runCatching {
                    val proof = activation.proof()?.toString() ?: error(copy("Activation required", "Требуется активация"))
                    val response = Native.probeServerSSH(IpFeatVpn.provisioningGeneration(), host, port, proof)
                    check(response.startsWith("SHA256:")) { response }
                    response
                }
            }
            pending = false
            result.onSuccess { candidate = it }.onFailure { error = it.message }
        }
    }) {
        Text(if (pending) copy("Reading SSH key…", "Получение ключа SSH…")
            else copy("Check SSH key", "Проверить ключ SSH"))
    }
    error?.let { Text(it, color = MaterialTheme.colorScheme.error) }
    candidate?.let { value ->
        AlertDialog(onDismissRequest = { candidate = null },
            title = { Text(copy("Trust this SSH key?", "Доверять этому ключу SSH?")) },
            text = {
                Column {
                    Text("$host:$port")
                    SelectionContainer { Text(value) }
                    Text(copy("Compare the fingerprint with the one shown in your VPS console before confirming.",
                        "Перед подтверждением сверьте отпечаток с указанным в консоли VPS."))
                }
            },
            confirmButton = {
                TextButton(enabled = !pending, onClick = {
                    pending = true
                    scope.launch {
                        val result = withContext(Dispatchers.IO) { runCatching { settings.trustSSH(host, port, value) } }
                        pending = false
                        candidate = null
                        result.onSuccess { onTrust(value) }.onFailure { error = it.message }
                    }
                }) { Text(copy("Trust", "Доверять")) }
            },
            dismissButton = { TextButton(onClick = { candidate = null }) { Text(copy("Cancel", "Отмена")) } })
    }
}

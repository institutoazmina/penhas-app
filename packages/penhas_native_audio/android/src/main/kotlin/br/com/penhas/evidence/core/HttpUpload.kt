package br.com.penhas.evidence.core

import java.net.HttpURLConnection
import java.net.URI

data class UploadResponse(val status: Int, val body: String, val retryAfterSeconds: Long? = null)

object HttpUpload {
    fun send(endpoint: String, token: String, body: UploadBody): UploadResponse {
        val connection = URI(endpoint).toURL().openConnection() as HttpURLConnection
        try {
            connection.requestMethod = "POST"
            connection.instanceFollowRedirects = false
            connection.connectTimeout = 30000; connection.readTimeout = 120000
            connection.doOutput = true
            connection.setFixedLengthStreamingMode(body.file.length())
            connection.setRequestProperty("Content-Type", body.contentType)
            connection.setRequestProperty("X-Api-Key", token)
            connection.setRequestProperty("User-Agent", "PenhasNativeAudio/0.1 Android")
            connection.outputStream.use { output -> body.file.inputStream().use { it.copyTo(output) } }
            val status = connection.responseCode
            val stream = if (status in 200..299) connection.inputStream else connection.errorStream
            val response = stream?.use { input ->
                val output = java.io.ByteArrayOutputStream()
                val buffer = ByteArray(4096)
                while (output.size() < 65536) {
                    val n = input.read(buffer, 0, minOf(buffer.size, 65536 - output.size()))
                    if (n < 0) break
                    output.write(buffer, 0, n)
                }
                output.toString("UTF-8")
            } ?: ""
            return UploadResponse(status, response, connection.getHeaderField("Retry-After")?.toLongOrNull())
        } finally { connection.disconnect() }
    }
}

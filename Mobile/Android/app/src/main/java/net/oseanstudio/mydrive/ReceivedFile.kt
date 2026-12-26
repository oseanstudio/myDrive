package net.oseanstudio.mydrive

import java.io.File
import java.io.OutputStream
import java.nio.file.Files
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive

internal suspend fun receiveFile(dir: File, name: String, write: suspend (OutputStream) -> Unit): File {
    val filename = RemotePath.name(name)
    val root = Files.createDirectories(dir.toPath())
    // Stage outside the final directory so even a file called ".partial" cannot alias it.
    val temporary = Files.createTempFile(root, ".mydrive-", ".partial")
    try {
        Files.newOutputStream(temporary).use { write(it) }
        currentCoroutineContext().ensureActive()
        val folder = Files.createTempDirectory(root, "transfer-")
        return Files.move(temporary, folder.resolve(filename)).toFile()
    } catch (failure: Throwable) {
        temporary.toFile().delete()
        throw failure
    }
}

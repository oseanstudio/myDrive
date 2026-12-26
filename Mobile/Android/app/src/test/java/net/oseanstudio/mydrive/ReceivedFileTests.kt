package net.oseanstudio.mydrive

import java.io.IOException
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class ReceivedFileTests {
    @get:Rule val folder = TemporaryFolder()

    @Test fun partialIsAValidDownloadNameAndRepeatedDownloadsStaySeparate() = runBlocking {
        val unrelated = folder.newFile(".partial").apply { writeText("keep") }
        val first = receiveFile(folder.root, ".partial") { it.write("first".toByteArray()) }
        val second = receiveFile(folder.root, ".partial") { it.write("second".toByteArray()) }
        assertEquals(".partial", first.name)
        assertNotEquals(first, second)
        assertEquals("first", first.readText())
        assertEquals("second", second.readText())
        assertEquals("keep", unrelated.readText())
    }

    @Test fun failedOrCancelledWritesRemoveOnlyTheirStagingFiles() = runBlocking {
        val unrelated = folder.newFile(".partial").apply { writeText("keep") }
        for (failure in listOf(IOException("interrupted"), CancellationException("cancelled"))) {
            val result = runCatching {
                receiveFile(folder.root, "report.txt") {
                    it.write(42)
                    throw failure
                }
            }
            assertSame(failure, result.exceptionOrNull())
            assertEquals(listOf(unrelated), folder.root.walk().filter { it.isFile }.toList())
            assertEquals("keep", unrelated.readText())
        }
    }
}

package com.henrydashwood.magpie.data

import android.util.AtomicFile
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.io.FileNotFoundException

/** Atomic, owner-scoped journal. The two media types retain distinct row formats. */
abstract class FileProgressStore<Entry>(private val directory: File) {
    protected abstract fun decode(row: JSONObject): Entry
    protected abstract fun encode(entry: Entry): JSONObject

    private fun file(owner: String): AtomicFile {
        require(owner.matches(Regex("[a-f0-9]{64}")))
        return AtomicFile(File(directory, "$owner.json"))
    }
    suspend fun read(owner: String): List<Entry> = withContext(Dispatchers.IO) { synchronized(lock) {
        val file = file(owner)
        val raw = try { file.openRead().bufferedReader().use { it.readText() } } catch (_: FileNotFoundException) { return@synchronized emptyList() }
        // A malformed journal must fail closed. Silently forgetting its filing
        // barriers could authorize old clocks; preserve the file for recovery.
        val root = JSONObject(raw)
        require(root.getInt("schema") == 1 && root.getString("owner") == owner)
        val rows = root.getJSONArray("entries")
        val seen = mutableSetOf<Int>()
        (0 until rows.length()).map { index ->
            val row = rows.getJSONObject(index)
            require(seen.add(row.getInt("episode")))
            decode(row)
        }
    } }

    suspend fun write(owner: String, entries: List<Entry>) = withContext(Dispatchers.IO) { synchronized(lock) {
        val file = file(owner)
        if (entries.isEmpty()) { file.delete(); return@synchronized }
        check(directory.isDirectory || directory.mkdirs())
        val rows = JSONArray().apply { entries.forEach { put(encode(it)) } }
        val stream = file.startWrite()
        try {
            stream.write(JSONObject().put("schema", 1).put("owner", owner).put("entries", rows).toString().toByteArray(Charsets.UTF_8))
            file.finishWrite(stream)
        } catch (failure: Exception) { file.failWrite(stream); throw failure }
    } }
    private companion object { val lock = Any() }
}

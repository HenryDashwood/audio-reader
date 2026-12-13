package com.henrydashwood.magpie.data

import android.content.Context
import org.json.JSONArray
import org.json.JSONObject
import java.io.File

class FileArticleProgressStore(directory: File) : FileProgressStore<QueuedArticleProgress>(directory), ArticleProgressStore {
    constructor(context: Context) : this(File(context.noBackupFilesDir, "article-progress"))

    override fun decode(row: JSONObject): QueuedArticleProgress {
        val pending = row.optJSONObject("pending")?.let { ArticleProgressReport(it.getString("revision"),
            it.getString("text_version"), it.nullableContent(), it.getInt("offset"), it.getBoolean("completed"), it.getString("id")) }
        return QueuedArticleProgress(row.getInt("episode"), row.getString("playback"), row.getString("revision"),
            ArticleProgressSample(row.getString("text_version"), row.nullableContent(), row.getInt("offset"), row.getBoolean("completed")), pending,
            if (row.isNull("pending_playback")) null else row.getString("pending_playback"),
            row.getBoolean("sampled"), row.getBoolean("blocked"), row.getBoolean("dismissed"),
            row.getJSONArray("guards").let { guards -> (0 until guards.length()).map(guards::getString).toSet() })
    }

    override fun encode(entry: QueuedArticleProgress): JSONObject =
        JSONObject().put("episode", entry.episodeId).put("playback", entry.playbackId)
            .put("revision", entry.baselineRevision).put("text_version", entry.latest.textVersion).put("content", entry.latest.contentId).put("offset", entry.latest.offsetUtf16).put("completed", entry.latest.completed)
            .put("guards", JSONArray(entry.guards.toList())).put("sampled", entry.sampled).put("blocked", entry.blocked).put("dismissed", entry.dismissed)
            .put("pending_playback", entry.pendingPlaybackId).put("pending", entry.pending?.let {
                JSONObject().put("revision", it.expectedRevision).put("text_version", it.textVersion).put("content", it.contentId).put("offset", it.offsetUtf16).put("completed", it.completed).put("id", it.requestId)
            })
    private fun JSONObject.nullableContent() = if (isNull("content")) null else getInt("content")
}
